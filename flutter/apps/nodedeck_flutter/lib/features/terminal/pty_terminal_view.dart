import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:nodedeck_client/nodedeck_client.dart';
import 'package:nodedeck_ui/nodedeck_ui.dart';

const Color _termBg = Color(0xFF0F1419);
const Color _termBarBg = Color(0xFF161B22);
const Color _termSubBarBg = Color(0xFF12171E);
const Color _termBorder = Color(0xFF28303B);
const Color _termFg = Color(0xFFE6EDF3);
const Color _termMuted = Color(0xFF8B949E);
const Color _termAccent = Color(0xFF14B8A6);
const Color _termCursorBg = Color(0xFF14B8A6);
const Color _termCursorFg = Color(0xFF0B1015);

/// Styled cell attributes for the VT100/xterm SGR parser.
@immutable
class _AnsiStyle {
  const _AnsiStyle({
    this.fg,
    this.bg,
    this.bold = false,
    this.dim = false,
    this.italic = false,
    this.underline = false,
    this.inverse = false,
  });

  final Color? fg;
  final Color? bg;
  final bool bold;
  final bool dim;
  final bool italic;
  final bool underline;
  final bool inverse;

  static const _AnsiStyle normal = _AnsiStyle();

  bool get hasVisibleBlankEffect => bg != null || inverse || underline;

  _AnsiStyle copyWith({
    Color? fg,
    bool clearFg = false,
    Color? bg,
    bool clearBg = false,
    bool? bold,
    bool? dim,
    bool? italic,
    bool? underline,
    bool? inverse,
  }) {
    return _AnsiStyle(
      fg: clearFg ? null : (fg ?? this.fg),
      bg: clearBg ? null : (bg ?? this.bg),
      bold: bold ?? this.bold,
      dim: dim ?? this.dim,
      italic: italic ?? this.italic,
      underline: underline ?? this.underline,
      inverse: inverse ?? this.inverse,
    );
  }

  TextStyle toTextStyle(double fontSize, {bool isCursor = false}) {
    Color resolvedFg = fg ?? _termFg;
    Color? resolvedBg = bg;
    if (inverse) {
      final tmp = resolvedFg;
      resolvedFg = resolvedBg ?? _termBg;
      resolvedBg = tmp;
    }
    if (isCursor) {
      resolvedFg = _termCursorFg;
      resolvedBg = _termCursorBg;
    } else if (dim) {
      resolvedFg = resolvedFg.withValues(alpha: 0.62);
    }
    return NdTextStyles.mono(
      fontSize: fontSize,
      fontWeight: bold ? FontWeight.w700 : FontWeight.w400,
      color: resolvedFg,
      height: 1.42,
    ).copyWith(
      backgroundColor: resolvedBg,
      fontStyle: italic ? FontStyle.italic : FontStyle.normal,
      decoration: underline ? TextDecoration.underline : TextDecoration.none,
      decorationColor: resolvedFg,
    );
  }

  @override
  bool operator ==(Object other) {
    return other is _AnsiStyle &&
        other.fg == fg &&
        other.bg == bg &&
        other.bold == bold &&
        other.dim == dim &&
        other.italic == italic &&
        other.underline == underline &&
        other.inverse == inverse;
  }

  @override
  int get hashCode => Object.hash(fg, bg, bold, dim, italic, underline, inverse);
}

class _TermCell {
  _TermCell([this.char = ' ', this.style = _AnsiStyle.normal]);

  String char;
  _AnsiStyle style;

  bool get isPlainBlank => char == ' ' && !style.hasVisibleBlankEffect;

  _TermCell clone() => _TermCell(char, style);
}

class _SavedCursorState {
  _SavedCursorState({
    required this.row,
    required this.col,
    required this.style,
    required this.pendingWrap,
    required this.originMode,
    required this.autoWrap,
  });

  final int row;
  final int col;
  final _AnsiStyle style;
  final bool pendingWrap;
  final bool originMode;
  final bool autoWrap;
}

/// Full 2D VT100 / xterm screen grid terminal emulator.
///
/// Supports configurable `cols x rows` grids, primary scrollback history ring
/// (up to [maxScrollback] lines), Alternate Screen Buffer (`CSI ?1049h`/`l`,
/// `?47h`/`l`, `?1047h`/`l`), DECSTBM scroll margins (`CSI r`), cursor movement
/// and editing (`CSI H/f/A/B/C/D/E/F/G/d/J/K/L/M/@/P/X/S/T`), reverse index
/// (`ESC M`), save/restore cursor (`ESC 7/8`, `CSI s/u`), cursor visibility
/// (`CSI ?25h/l`), DECCKM application cursor keys (`CSI ?1h/l`), full
/// 8/16/256/24-bit SGR, clean stripping of OSC/DCS/PM/APC, and chunk-boundary
/// UTF-8 and escape sequence reassembly.
class PtyTerminalBuffer {
  PtyTerminalBuffer({
    int cols = 80,
    int rows = 24,
    int maxScrollback = 2000,
    int? maxLines,
  })  : _cols = cols.clamp(20, 500),
        _rows = rows.clamp(5, 200),
        maxScrollback = (maxLines ?? maxScrollback).clamp(100, 10000) {
    _primaryGrid = _createGrid(_rows, _cols);
    _altGrid = _createGrid(_rows, _cols);
    _primarySpanCache = List<TextSpan?>.filled(_rows, null, growable: true);
    _altSpanCache = List<TextSpan?>.filled(_rows, null, growable: true);
    _scrollBottom = _rows - 1;
  }

  final int maxScrollback;

  int _cols;
  int _rows;

  late List<List<_TermCell>> _primaryGrid;
  late List<List<_TermCell>> _altGrid;
  final List<List<_TermCell>> _scrollback = <List<_TermCell>>[];

  late List<TextSpan?> _primarySpanCache;
  late List<TextSpan?> _altSpanCache;
  final List<TextSpan?> _scrollbackSpanCache = <TextSpan?>[];
  double _cachedFontSize = 13.0;

  bool _inAltScreen = false;
  int _cursorRow = 0;
  int _cursorCol = 0;
  bool _pendingWrap = false;

  int _scrollTop = 0;
  int _scrollBottom = 23;

  bool _cursorVisible = true;
  bool _appCursorKeys = false;
  bool _autoWrap = true;
  bool _originMode = false;

  _AnsiStyle _style = _AnsiStyle.normal;
  _SavedCursorState? _primarySavedCursor;
  _SavedCursorState? _altSavedCursor;
  _SavedCursorState? _altSwitchSavedPrimary;

  String _pendingEsc = '';
  final List<int> _pendingUtf8 = <int>[];
  String _windowTitle = '';

  static const List<Color> _ansiStandard = <Color>[
    Color(0xFF484F58), // 0 black (readable on dark bg)
    Color(0xFFFF7B72), // 1 red
    Color(0xFF3FB950), // 2 green
    Color(0xFFD29922), // 3 yellow
    Color(0xFF58A6FF), // 4 blue
    Color(0xFFBC8CFF), // 5 magenta
    Color(0xFF39C5CF), // 6 cyan
    Color(0xFFD0D7DE), // 7 white
  ];

  static const List<Color> _ansiBright = <Color>[
    Color(0xFF6E7681), // 8 bright black
    Color(0xFFFFA198), // 9 bright red
    Color(0xFF56D364), // 10 bright green
    Color(0xFFE3B341), // 11 bright yellow
    Color(0xFF79C0FF), // 12 bright blue
    Color(0xFFD2A8FF), // 13 bright magenta
    Color(0xFF56D4DD), // 14 bright cyan
    Color(0xFFF0F6FC), // 15 bright white
  ];

  int get cols => _cols;
  int get rows => _rows;
  int get cursorRow => _cursorRow;
  int get cursorCol => _cursorCol;
  bool get cursorVisible => _cursorVisible;
  bool get inAltScreen => _inAltScreen;
  bool get applicationCursorKeys => _appCursorKeys;
  int get scrollTop => _scrollTop;
  int get scrollBottom => _scrollBottom;
  int get scrollbackLength => _inAltScreen ? 0 : _scrollback.length;
  String get windowTitle => _windowTitle;

  List<List<_TermCell>> get _grid => _inAltScreen ? _altGrid : _primaryGrid;
  List<TextSpan?> get _activeSpanCache =>
      _inAltScreen ? _altSpanCache : _primarySpanCache;

  /// Number of lines currently rendered in the terminal canvas.
  ///
  /// In Alternate Screen mode this is always the exact viewport height ([rows]).
  /// On the primary screen this includes scrollback plus active screen rows up
  /// to the lowest cursor or non-blank row so the shell stays top-aligned when
  /// mostly empty yet supports arbitrary 2D cursor placement.
  int get lineCount {
    if (_inAltScreen) return _rows;
    final lastNonBlank = _lastNonBlankRow(_primaryGrid);
    final activeRows = math.min(_rows, math.max(_cursorRow + 1, lastNonBlank + 1));
    return _scrollback.length + math.max(1, activeRows);
  }

  /// Rendered line index corresponding to the active cursor row.
  int get activeCursorLineIndex =>
      _inAltScreen ? _cursorRow : _scrollback.length + _cursorRow;

  static List<_TermCell> _blankRow(int cols, [_AnsiStyle style = _AnsiStyle.normal]) {
    return List<_TermCell>.generate(cols, (_) => _TermCell(' ', style), growable: true);
  }

  static List<List<_TermCell>> _createGrid(int rows, int cols) {
    return List<List<_TermCell>>.generate(rows, (_) => _blankRow(cols), growable: true);
  }

  _AnsiStyle get _eraseStyle =>
      _style.bg == null ? _AnsiStyle.normal : _AnsiStyle(bg: _style.bg);

  int _lastNonBlankRow(List<List<_TermCell>> grid) {
    for (var r = grid.length - 1; r >= 0; r--) {
      final row = grid[r];
      for (var c = row.length - 1; c >= 0; c--) {
        if (!row[c].isPlainBlank) return r;
      }
    }
    return 0;
  }

  int _trimmedRowLength(List<_TermCell> row) {
    var end = row.length;
    while (end > 0 && row[end - 1].isPlainBlank) {
      end--;
    }
    return end;
  }

  void _invalidateRow(int row) {
    if (row >= 0 && row < _activeSpanCache.length) {
      _activeSpanCache[row] = null;
    }
  }

  void _invalidateAllSpans() {
    for (var i = 0; i < _primarySpanCache.length; i++) {
      _primarySpanCache[i] = null;
    }
    for (var i = 0; i < _altSpanCache.length; i++) {
      _altSpanCache[i] = null;
    }
    for (var i = 0; i < _scrollbackSpanCache.length; i++) {
      _scrollbackSpanCache[i] = null;
    }
  }

  void clear() {
    for (var r = 0; r < _rows; r++) {
      _grid[r] = _blankRow(_cols);
      _activeSpanCache[r] = null;
    }
    if (!_inAltScreen) {
      _scrollback.clear();
      _scrollbackSpanCache.clear();
    }
    _cursorRow = 0;
    _cursorCol = 0;
    _pendingWrap = false;
    _pendingEsc = '';
    _pendingUtf8.clear();
  }

  void resetAll() {
    _inAltScreen = false;
    _primaryGrid = _createGrid(_rows, _cols);
    _altGrid = _createGrid(_rows, _cols);
    _primarySpanCache = List<TextSpan?>.filled(_rows, null, growable: true);
    _altSpanCache = List<TextSpan?>.filled(_rows, null, growable: true);
    _scrollback.clear();
    _scrollbackSpanCache.clear();
    _cursorRow = 0;
    _cursorCol = 0;
    _pendingWrap = false;
    _scrollTop = 0;
    _scrollBottom = _rows - 1;
    _cursorVisible = true;
    _appCursorKeys = false;
    _autoWrap = true;
    _originMode = false;
    _style = _AnsiStyle.normal;
    _primarySavedCursor = null;
    _altSavedCursor = null;
    _altSwitchSavedPrimary = null;
    _pendingEsc = '';
    _pendingUtf8.clear();
    _windowTitle = '';
  }

  void resize(int newCols, int newRows) {
    final targetCols = newCols.clamp(20, 500);
    final targetRows = newRows.clamp(5, 200);
    if (targetCols == _cols && targetRows == _rows) return;

    // Resize primary grid
    for (final row in _primaryGrid) {
      if (row.length < targetCols) {
        row.addAll(_blankRow(targetCols - row.length));
      } else if (row.length > targetCols) {
        row.removeRange(targetCols, row.length);
      }
    }
    if (targetRows > _rows) {
      final add = targetRows - _rows;
      for (var i = 0; i < add; i++) {
        _primaryGrid.add(_blankRow(targetCols));
      }
    } else if (targetRows < _rows) {
      final drop = _rows - targetRows;
      // Push top rows into scrollback if needed so the primary cursor stays visible.
      final primaryCursor = _inAltScreen
          ? (_altSwitchSavedPrimary?.row ?? 0)
          : _cursorRow;
      final pushTop = math.max(0, primaryCursor - (targetRows - 1));
      final actualPush = math.min(pushTop, drop);
      for (var i = 0; i < actualPush; i++) {
        _pushScrollback(_primaryGrid.removeAt(0));
      }
      if (!_inAltScreen) {
        _cursorRow = math.max(0, _cursorRow - actualPush);
      }
      if (_primaryGrid.length > targetRows) {
        _primaryGrid.removeRange(targetRows, _primaryGrid.length);
      }
    }

    // Resize alternate grid
    for (final row in _altGrid) {
      if (row.length < targetCols) {
        row.addAll(_blankRow(targetCols - row.length));
      } else if (row.length > targetCols) {
        row.removeRange(targetCols, row.length);
      }
    }
    if (targetRows > _rows) {
      final add = targetRows - _rows;
      for (var i = 0; i < add; i++) {
        _altGrid.add(_blankRow(targetCols));
      }
    } else if (targetRows < _rows) {
      _altGrid.removeRange(targetRows, _altGrid.length);
    }

    _cols = targetCols;
    _rows = targetRows;
    _scrollTop = 0;
    _scrollBottom = _rows - 1;
    _cursorRow = _cursorRow.clamp(0, _rows - 1);
    _cursorCol = _cursorCol.clamp(0, _cols - 1);
    _pendingWrap = false;
    _primarySpanCache = List<TextSpan?>.filled(_rows, null, growable: true);
    _altSpanCache = List<TextSpan?>.filled(_rows, null, growable: true);
  }

  /// Trimmed plain text of a specific row on the currently active screen grid (`0 <= row < rows`).
  String screenRowText(int row) {
    if (row < 0 || row >= _rows) return '';
    return _rowToPlainText(_grid[row]);
  }

  /// Trimmed plain text of a rendered line index (`0 <= index < lineCount`).
  String lineTextAt(int index) {
    final row = _rowCellsForRenderedIndex(index);
    if (row == null) return '';
    return _rowToPlainText(row);
  }

  String _rowToPlainText(List<_TermCell> row) {
    final end = _trimmedRowLength(row);
    if (end == 0) return '';
    final sb = StringBuffer();
    for (var i = 0; i < end; i++) {
      sb.write(row[i].char);
    }
    return sb.toString();
  }

  List<_TermCell>? _rowCellsForRenderedIndex(int index) {
    if (index < 0) return null;
    if (_inAltScreen) {
      return index < _altGrid.length ? _altGrid[index] : null;
    }
    if (index < _scrollback.length) {
      return _scrollback[index];
    }
    final gridIdx = index - _scrollback.length;
    if (gridIdx >= 0 && gridIdx < _primaryGrid.length) {
      return _primaryGrid[gridIdx];
    }
    return null;
  }

  /// Plain-text representation for `[Copy All]` and testing.
  String get plainText {
    final lines = <String>[];
    if (!_inAltScreen) {
      for (final row in _scrollback) {
        lines.add(_rowToPlainText(row));
      }
    }
    for (final row in _grid) {
      lines.add(_rowToPlainText(row));
    }
    while (lines.isNotEmpty && lines.last.isEmpty) {
      lines.removeLast();
    }
    return lines.join('\n');
  }

  /// Builds a styled [TextSpan] for rendered line [index].
  ///
  /// When [showCursor] is true and [index] is the active cursor row (with
  /// [cursorVisible] enabled), renders a crisp inline block cursor at
  /// [cursorCol].
  TextSpan lineSpanAt(
    int index, {
    double fontSize = 13.0,
    bool showCursor = false,
  }) {
    if (fontSize != _cachedFontSize) {
      _cachedFontSize = fontSize;
      _invalidateAllSpans();
    }
    final cells = _rowCellsForRenderedIndex(index);
    if (cells == null) {
      return const TextSpan(text: '');
    }

    final renderCursorHere =
        showCursor && _cursorVisible && index == activeCursorLineIndex;

    if (!renderCursorHere) {
      if (_inAltScreen) {
        final cached = _altSpanCache[index];
        if (cached != null) return cached;
      } else if (index < _scrollback.length) {
        final cached = _scrollbackSpanCache[index];
        if (cached != null) return cached;
      } else {
        final gridIdx = index - _scrollback.length;
        final cached = _primarySpanCache[gridIdx];
        if (cached != null) return cached;
      }
    }

    final trimmedEnd = _trimmedRowLength(cells);
    final renderLen = renderCursorHere
        ? math.max(trimmedEnd, math.min(_cols, _cursorCol + 1))
        : trimmedEnd;

    if (renderLen == 0) {
      final empty = TextSpan(
        text: ' ',
        style: _AnsiStyle.normal.toTextStyle(fontSize),
      );
      if (!renderCursorHere) {
        _storeSpanCache(index, empty);
      }
      return empty;
    }

    final spans = <TextSpan>[];
    _AnsiStyle? runStyle;
    bool runCursor = false;
    final run = StringBuffer();

    void flushRun() {
      final style = runStyle;
      if (run.isEmpty || style == null) return;
      spans.add(
        TextSpan(
          text: run.toString(),
          style: style.toTextStyle(fontSize, isCursor: runCursor),
        ),
      );
      run.clear();
    }

    for (var col = 0; col < renderLen; col++) {
      final cell = col < cells.length ? cells[col] : _TermCell();
      final isCursorCell = renderCursorHere && col == _cursorCol;
      if (runStyle == null || cell.style != runStyle || isCursorCell != runCursor) {
        flushRun();
        runStyle = cell.style;
        runCursor = isCursorCell;
      }
      run.write(cell.char);
    }
    flushRun();

    final built = spans.length == 1 ? spans.first : TextSpan(children: spans);
    if (!renderCursorHere) {
      _storeSpanCache(index, built);
    }
    return built;
  }

  void _storeSpanCache(int index, TextSpan span) {
    if (_inAltScreen) {
      if (index >= 0 && index < _altSpanCache.length) {
        _altSpanCache[index] = span;
      }
    } else if (index < _scrollback.length) {
      _scrollbackSpanCache[index] = span;
    } else {
      final gridIdx = index - _scrollback.length;
      if (gridIdx >= 0 && gridIdx < _primarySpanCache.length) {
        _primarySpanCache[gridIdx] = span;
      }
    }
  }

  /// Writes raw UTF-8 bytes into the emulator, safely buffering any incomplete
  /// trailing multi-byte UTF-8 sequence across network chunk boundaries.
  void writeBytes(List<int> bytes) {
    if (bytes.isEmpty) return;
    final List<int> combined;
    if (_pendingUtf8.isEmpty) {
      combined = bytes;
    } else {
      combined = <int>[..._pendingUtf8, ...bytes];
      _pendingUtf8.clear();
    }

    var splitAt = combined.length;
    final maxLookback = math.min(3, combined.length);
    for (var back = 1; back <= maxLookback; back++) {
      final idx = combined.length - back;
      final b = combined[idx];
      if ((b & 0xC0) == 0x80) {
        continue;
      }
      var expectedLen = 1;
      if ((b & 0xE0) == 0xC0) {
        expectedLen = 2;
      } else if ((b & 0xF0) == 0xE0) {
        expectedLen = 3;
      } else if ((b & 0xF8) == 0xF0) {
        expectedLen = 4;
      }
      if (back < expectedLen) {
        splitAt = idx;
      }
      break;
    }

    if (splitAt < combined.length) {
      _pendingUtf8.addAll(combined.sublist(splitAt));
    }
    if (splitAt > 0) {
      final slice =
          splitAt == combined.length ? combined : combined.sublist(0, splitAt);
      write(utf8.decode(slice, allowMalformed: true));
    }
  }

  void write(String chunk) {
    if (chunk.isEmpty) return;
    final input = _pendingEsc.isEmpty ? chunk : '$_pendingEsc$chunk';
    _pendingEsc = '';

    final len = input.length;
    var i = 0;
    while (i < len) {
      final code = input.codeUnitAt(i);
      if (code == 0x1B) {
        if (i + 1 >= len) {
          _pendingEsc = input.substring(i);
          break;
        }
        final next = input.codeUnitAt(i + 1);
        if (next == 0x5B) {
          // CSI: ESC [ params finalByte(0x40..0x7E)
          var j = i + 2;
          while (j < len) {
            final c = input.codeUnitAt(j);
            if (c >= 0x40 && c <= 0x7E) break;
            j++;
          }
          if (j >= len) {
            if (len - i < 128) {
              _pendingEsc = input.substring(i);
            }
            break;
          }
          final params = input.substring(i + 2, j);
          final finalByte = input.codeUnitAt(j);
          _handleCsi(params, finalByte);
          i = j + 1;
          continue;
        } else if (next == 0x5D) {
          // OSC: ESC ] ... (BEL 0x07 or ST ESC \)
          final endIdx = _findStringTerminator(input, i + 2, allowBel: true);
          if (endIdx < 0) {
            if (len - i < 4096) {
              _pendingEsc = input.substring(i);
            }
            break;
          }
          final payloadEnd = input.codeUnitAt(endIdx - 1) == 0x07
              ? endIdx - 1
              : endIdx - 2;
          _handleOsc(input.substring(i + 2, payloadEnd));
          i = endIdx;
          continue;
        } else if (next == 0x50 || next == 0x5E || next == 0x5F) {
          // DCS (ESC P), PM (ESC ^), APC (ESC _) -> terminated by ST (ESC \) or BEL
          final endIdx = _findStringTerminator(input, i + 2, allowBel: true);
          if (endIdx < 0) {
            if (len - i < 4096) {
              _pendingEsc = input.substring(i);
            }
            break;
          }
          i = endIdx;
          continue;
        } else if (next == 0x28 ||
            next == 0x29 ||
            next == 0x2A ||
            next == 0x2B ||
            next == 0x23) {
          // 3-byte ESC sequences: charset designation ESC ( B, DECALN ESC # 8, etc.
          if (i + 2 >= len) {
            _pendingEsc = input.substring(i);
            break;
          }
          i += 3;
          continue;
        } else {
          _handleEscTwoByte(next);
          i += 2;
          continue;
        }
      }

      if (code == 0x0D) {
        // CR
        _cursorCol = 0;
        _pendingWrap = false;
        i++;
        continue;
      }
      if (code == 0x0A || code == 0x0B || code == 0x0C) {
        // LF / VT / FF
        _index();
        i++;
        continue;
      }
      if (code == 0x08) {
        // BS
        _pendingWrap = false;
        if (_cursorCol > 0) _cursorCol--;
        i++;
        continue;
      }
      if (code == 0x09) {
        // TAB -> 8-column stops
        _pendingWrap = false;
        final nextStop = ((_cursorCol ~/ 8) + 1) * 8;
        _cursorCol = math.min(_cols - 1, nextStop);
        i++;
        continue;
      }
      if (code < 0x20 || code == 0x7F) {
        // Ignore BEL, NUL, SO/SI, DEL, and other non-printable controls
        i++;
        continue;
      }

      // Handle UTF-16 surrogate pairs cleanly across chunks
      if (code >= 0xD800 && code <= 0xDBFF) {
        if (i + 1 >= len) {
          _pendingEsc = input.substring(i);
          break;
        }
        _putChar(input.substring(i, i + 2));
        i += 2;
      } else {
        _putChar(input[i]);
        i++;
      }
    }
  }

  /// Finds the index immediately AFTER a string terminator (BEL or ST `ESC \`).
  /// Returns -1 if incomplete.
  int _findStringTerminator(String input, int start, {required bool allowBel}) {
    final len = input.length;
    var j = start;
    while (j < len) {
      final c = input.codeUnitAt(j);
      if (allowBel && c == 0x07) {
        return j + 1;
      }
      if (c == 0x1B) {
        if (j + 1 >= len) return -1;
        if (input.codeUnitAt(j + 1) == 0x5C) {
          return j + 2;
        }
      }
      j++;
    }
    return -1;
  }

  void _handleOsc(String payload) {
    final semi = payload.indexOf(';');
    if (semi <= 0) return;
    final cmd = payload.substring(0, semi);
    if (cmd == '0' || cmd == '2') {
      _windowTitle = payload.substring(semi + 1);
    }
  }

  void _handleEscTwoByte(int code) {
    switch (code) {
      case 0x37: // '7' DECSC Save Cursor
        _saveCursor();
      case 0x38: // '8' DECRC Restore Cursor
        _restoreCursor();
      case 0x44: // 'D' IND Index
        _index();
      case 0x45: // 'E' NEL Next Line
        _cursorCol = 0;
        _index();
      case 0x4D: // 'M' RI Reverse Index
        _reverseIndex();
      case 0x63: // 'c' RIS Full Reset
        resetAll();
      default:
        break;
    }
  }

  void _saveCursor() {
    final snap = _SavedCursorState(
      row: _cursorRow,
      col: _cursorCol,
      style: _style,
      pendingWrap: _pendingWrap,
      originMode: _originMode,
      autoWrap: _autoWrap,
    );
    if (_inAltScreen) {
      _altSavedCursor = snap;
    } else {
      _primarySavedCursor = snap;
    }
  }

  void _restoreCursor() {
    final snap = _inAltScreen ? _altSavedCursor : _primarySavedCursor;
    if (snap == null) return;
    _cursorRow = snap.row.clamp(0, _rows - 1);
    _cursorCol = snap.col.clamp(0, _cols - 1);
    _style = snap.style;
    _pendingWrap = snap.pendingWrap;
    _originMode = snap.originMode;
    _autoWrap = snap.autoWrap;
  }

  void _enterAltScreen({required bool saveCursor, required bool clearAlt}) {
    if (!_inAltScreen) {
      if (saveCursor) {
        _altSwitchSavedPrimary = _SavedCursorState(
          row: _cursorRow,
          col: _cursorCol,
          style: _style,
          pendingWrap: _pendingWrap,
          originMode: _originMode,
          autoWrap: _autoWrap,
        );
      }
      _inAltScreen = true;
    }
    if (clearAlt) {
      for (var r = 0; r < _rows; r++) {
        _altGrid[r] = _blankRow(_cols);
        _altSpanCache[r] = null;
      }
      _cursorRow = 0;
      _cursorCol = 0;
      _pendingWrap = false;
    }
    _scrollTop = 0;
    _scrollBottom = _rows - 1;
  }

  void _leaveAltScreen({required bool restoreCursor}) {
    if (!_inAltScreen) return;
    _inAltScreen = false;
    _scrollTop = 0;
    _scrollBottom = _rows - 1;
    if (restoreCursor && _altSwitchSavedPrimary != null) {
      final snap = _altSwitchSavedPrimary!;
      _cursorRow = snap.row.clamp(0, _rows - 1);
      _cursorCol = snap.col.clamp(0, _cols - 1);
      _style = snap.style;
      _pendingWrap = snap.pendingWrap;
      _originMode = snap.originMode;
      _autoWrap = snap.autoWrap;
      _altSwitchSavedPrimary = null;
    } else {
      _cursorRow = _cursorRow.clamp(0, _rows - 1);
      _cursorCol = _cursorCol.clamp(0, _cols - 1);
      _pendingWrap = false;
    }
  }

  void _pushScrollback(List<_TermCell> row) {
    final end = _trimmedRowLength(row);
    final saved = List<_TermCell>.generate(
      end,
      (i) => row[i].clone(),
      growable: false,
    );
    _scrollback.add(saved);
    _scrollbackSpanCache.add(null);
    if (_scrollback.length > maxScrollback) {
      final drop = _scrollback.length - maxScrollback;
      _scrollback.removeRange(0, drop);
      _scrollbackSpanCache.removeRange(0, drop);
    }
  }

  void _index() {
    _pendingWrap = false;
    if (_cursorRow == _scrollBottom) {
      _scrollUp(1, top: _scrollTop, bottom: _scrollBottom);
    } else if (_cursorRow < _rows - 1) {
      _cursorRow++;
    }
  }

  void _reverseIndex() {
    _pendingWrap = false;
    if (_cursorRow == _scrollTop) {
      _scrollDown(1, top: _scrollTop, bottom: _scrollBottom);
    } else if (_cursorRow > 0) {
      _cursorRow--;
    }
  }

  void _scrollUp(int count, {required int top, required int bottom}) {
    final regionHeight = bottom - top + 1;
    if (regionHeight <= 0) return;
    final n = count.clamp(1, regionHeight);
    final grid = _grid;
    final cache = _activeSpanCache;
    final recordScrollback = !_inAltScreen && top == 0;

    for (var i = 0; i < n; i++) {
      final removed = grid.removeAt(top);
      cache.removeAt(top);
      if (recordScrollback) {
        _pushScrollback(removed);
      }
      grid.insert(bottom, _blankRow(_cols, _eraseStyle));
      cache.insert(bottom, null);
    }
  }

  void _scrollDown(int count, {required int top, required int bottom}) {
    final regionHeight = bottom - top + 1;
    if (regionHeight <= 0) return;
    final n = count.clamp(1, regionHeight);
    final grid = _grid;
    final cache = _activeSpanCache;

    for (var i = 0; i < n; i++) {
      grid.removeAt(bottom);
      cache.removeAt(bottom);
      grid.insert(top, _blankRow(_cols, _eraseStyle));
      cache.insert(top, null);
    }
  }

  void _putChar(String ch) {
    if (_pendingWrap) {
      if (_autoWrap) {
        _cursorCol = 0;
        _index();
      }
      _pendingWrap = false;
    }

    final row = _grid[_cursorRow];
    if (_cursorCol >= 0 && _cursorCol < _cols) {
      row[_cursorCol] = _TermCell(ch, _style);
      _invalidateRow(_cursorRow);
    }

    if (_cursorCol >= _cols - 1) {
      if (_autoWrap) {
        _pendingWrap = true;
      }
    } else {
      _cursorCol++;
    }
  }

  void _handleCsi(String rawParams, int finalByte) {
    String prefix = '';
    String body = rawParams;
    if (body.isNotEmpty) {
      final first = body.codeUnitAt(0);
      if (first == 0x3F || first == 0x3E || first == 0x21 || first == 0x3D) {
        // '?', '>', '!', '='
        prefix = body[0];
        body = body.substring(1);
      }
    }

    // Handle private DEC modes: CSI ? ... h / l
    if (prefix == '?') {
      if (finalByte == 0x68 || finalByte == 0x6C) {
        final enable = finalByte == 0x68;
        final modes = _parseIntParams(body);
        for (final mode in modes) {
          _applyDecPrivateMode(mode, enable);
        }
      }
      return;
    }

    // Ignore secondary DA / private '>' / '=' / '!' sequences cleanly
    if (prefix.isNotEmpty) {
      return;
    }

    // Strip any intermediate bytes (0x20..0x2F) such as CSI 0 q (DECSCUSR)
    var paramStr = body;
    while (paramStr.isNotEmpty) {
      final last = paramStr.codeUnitAt(paramStr.length - 1);
      if (last >= 0x20 && last <= 0x2F) {
        // Intermediate byte sequence (e.g. cursor shape DECSCUSR); ignore cleanly
        return;
      }
      break;
    }

    if (finalByte == 0x6D) {
      // 'm' SGR (supports both ';' and ISO 8613-6 ':' subparameters)
      _applySgrRaw(paramStr);
      return;
    }

    final parts = _parseIntParams(paramStr);
    int p1([int def = 1]) =>
        (parts.isEmpty || parts[0] <= 0) ? def : parts[0];
    int p0At(int idx, [int def = 0]) =>
        (idx < parts.length) ? parts[idx] : def;

    switch (finalByte) {
      case 0x41: // 'A' CUU Cursor Up
        final n = p1(1);
        final minRow = _cursorRow >= _scrollTop ? _scrollTop : 0;
        _cursorRow = math.max(minRow, _cursorRow - n);
        _pendingWrap = false;
      case 0x42: // 'B' CUD Cursor Down
        final n = p1(1);
        final maxRow = _cursorRow <= _scrollBottom ? _scrollBottom : _rows - 1;
        _cursorRow = math.min(maxRow, _cursorRow + n);
        _pendingWrap = false;
      case 0x43: // 'C' CUF Cursor Forward
        final n = p1(1);
        _cursorCol = math.min(_cols - 1, _cursorCol + n);
        _pendingWrap = false;
      case 0x44: // 'D' CUB Cursor Back
        final n = p1(1);
        _cursorCol = math.max(0, _cursorCol - n);
        _pendingWrap = false;
      case 0x45: // 'E' CNL Cursor Next Line
        final n = p1(1);
        _cursorRow = math.min(_rows - 1, _cursorRow + n);
        _cursorCol = 0;
        _pendingWrap = false;
      case 0x46: // 'F' CPL Cursor Previous Line
        final n = p1(1);
        _cursorRow = math.max(0, _cursorRow - n);
        _cursorCol = 0;
        _pendingWrap = false;
      case 0x47: // 'G' CHA Cursor Horizontal Absolute
      case 0x60: // '`' HPA
        final col = p1(1) - 1;
        _cursorCol = col.clamp(0, _cols - 1);
        _pendingWrap = false;
      case 0x64: // 'd' VPA Line Position Absolute
        final row = p1(1) - 1;
        final target = _originMode ? (_scrollTop + row) : row;
        final maxRow = _originMode ? _scrollBottom : _rows - 1;
        final minRow = _originMode ? _scrollTop : 0;
        _cursorRow = target.clamp(minRow, maxRow);
        _pendingWrap = false;
      case 0x48: // 'H' CUP
      case 0x66: // 'f' HVP
        final reqRow = (parts.isNotEmpty && parts[0] > 0) ? parts[0] - 1 : 0;
        final reqCol = (parts.length >= 2 && parts[1] > 0) ? parts[1] - 1 : 0;
        if (_originMode) {
          _cursorRow = (_scrollTop + reqRow).clamp(_scrollTop, _scrollBottom);
        } else {
          _cursorRow = reqRow.clamp(0, _rows - 1);
        }
        _cursorCol = reqCol.clamp(0, _cols - 1);
        _pendingWrap = false;
      case 0x4A: // 'J' ED Erase in Display
        _eraseInDisplay(p0At(0, 0));
      case 0x4B: // 'K' EL Erase in Line
        _eraseInLine(p0At(0, 0));
      case 0x4C: // 'L' IL Insert Lines
        if (_cursorRow >= _scrollTop && _cursorRow <= _scrollBottom) {
          _scrollDown(p1(1), top: _cursorRow, bottom: _scrollBottom);
          _cursorCol = 0;
          _pendingWrap = false;
        }
      case 0x4D: // 'M' DL Delete Lines
        if (_cursorRow >= _scrollTop && _cursorRow <= _scrollBottom) {
          _scrollUp(p1(1), top: _cursorRow, bottom: _scrollBottom);
          _cursorCol = 0;
          _pendingWrap = false;
        }
      case 0x40: // '@' ICH Insert Characters
        _insertChars(p1(1));
      case 0x50: // 'P' DCH Delete Characters
        _deleteChars(p1(1));
      case 0x58: // 'X' ECH Erase Characters
        _eraseChars(p1(1));
      case 0x53: // 'S' SU Scroll Up
        _scrollUp(p1(1), top: _scrollTop, bottom: _scrollBottom);
      case 0x54: // 'T' SD Scroll Down
        _scrollDown(p1(1), top: _scrollTop, bottom: _scrollBottom);
      case 0x72: // 'r' DECSTBM Set Scroll Region
        final top = (parts.isNotEmpty && parts[0] > 0) ? parts[0] - 1 : 0;
        final bottom = (parts.length >= 2 && parts[1] > 0)
            ? parts[1] - 1
            : _rows - 1;
        if (top >= 0 && bottom < _rows && top < bottom) {
          _scrollTop = top;
          _scrollBottom = bottom;
        } else {
          _scrollTop = 0;
          _scrollBottom = _rows - 1;
        }
        _cursorRow = _originMode ? _scrollTop : 0;
        _cursorCol = 0;
        _pendingWrap = false;
      case 0x73: // 's' SCOSC Save Cursor
        if (parts.isEmpty) {
          _saveCursor();
        }
      case 0x75: // 'u' SCORC Restore Cursor
        if (parts.isEmpty) {
          _restoreCursor();
        }
      default:
        break;
    }
  }

  List<int> _parseIntParams(String body) {
    if (body.isEmpty) return const <int>[];
    return body
        .split(';')
        .map((s) => int.tryParse(s) ?? 0)
        .toList(growable: false);
  }

  void _applyDecPrivateMode(int mode, bool enable) {
    switch (mode) {
      case 1: // DECCKM Application Cursor Keys
        _appCursorKeys = enable;
      case 6: // DECOM Origin Mode
        _originMode = enable;
        _cursorRow = _originMode ? _scrollTop : 0;
        _cursorCol = 0;
        _pendingWrap = false;
      case 7: // DECAWM Auto-Wrap Mode
        _autoWrap = enable;
      case 25: // DECTCEM Cursor Visibility
        _cursorVisible = enable;
      case 47: // Alternate Screen Buffer (xterm)
        if (enable) {
          _enterAltScreen(saveCursor: false, clearAlt: false);
        } else {
          _leaveAltScreen(restoreCursor: false);
        }
      case 1047: // Alternate Screen Buffer with clear
        if (enable) {
          _enterAltScreen(saveCursor: false, clearAlt: true);
        } else {
          _leaveAltScreen(restoreCursor: false);
        }
      case 1048: // Save/Restore Cursor
        if (enable) {
          _saveCursor();
        } else {
          _restoreCursor();
        }
      case 1049: // Save Cursor + Alt Screen + Clear / Leave + Restore
        if (enable) {
          _enterAltScreen(saveCursor: true, clearAlt: true);
        } else {
          _leaveAltScreen(restoreCursor: true);
        }
      default:
        break;
    }
  }

  void _eraseInDisplay(int mode) {
    final blankStyle = _eraseStyle;
    if (mode == 0) {
      // Cursor to end of screen
      _eraseInLine(0);
      for (var r = _cursorRow + 1; r < _rows; r++) {
        _grid[r] = _blankRow(_cols, blankStyle);
        _invalidateRow(r);
      }
    } else if (mode == 1) {
      // Start of screen to cursor (inclusive)
      for (var r = 0; r < _cursorRow; r++) {
        _grid[r] = _blankRow(_cols, blankStyle);
        _invalidateRow(r);
      }
      _eraseInLine(1);
    } else if (mode == 2 || mode == 3) {
      for (var r = 0; r < _rows; r++) {
        _grid[r] = _blankRow(_cols, blankStyle);
        _invalidateRow(r);
      }
      if (mode == 3 && !_inAltScreen) {
        _scrollback.clear();
        _scrollbackSpanCache.clear();
      }
      if (!_inAltScreen) {
        _cursorRow = 0;
        _cursorCol = 0;
        _pendingWrap = false;
      }
    }
  }

  void _eraseInLine(int mode) {
    final row = _grid[_cursorRow];
    final blankStyle = _eraseStyle;
    if (mode == 0) {
      for (var c = _cursorCol; c < _cols; c++) {
        row[c] = _TermCell(' ', blankStyle);
      }
      _invalidateRow(_cursorRow);
    } else if (mode == 1) {
      final end = math.min(_cursorCol, _cols - 1);
      for (var c = 0; c <= end; c++) {
        row[c] = _TermCell(' ', blankStyle);
      }
      _invalidateRow(_cursorRow);
    } else if (mode == 2) {
      _grid[_cursorRow] = _blankRow(_cols, blankStyle);
      _invalidateRow(_cursorRow);
    }
  }

  void _insertChars(int n) {
    final count = n.clamp(1, _cols - _cursorCol);
    final row = _grid[_cursorRow];
    final blankStyle = _eraseStyle;
    for (var i = 0; i < count; i++) {
      row.removeLast();
      row.insert(_cursorCol, _TermCell(' ', blankStyle));
    }
    _pendingWrap = false;
    _invalidateRow(_cursorRow);
  }

  void _deleteChars(int n) {
    final count = n.clamp(1, _cols - _cursorCol);
    final row = _grid[_cursorRow];
    final blankStyle = _eraseStyle;
    row.removeRange(_cursorCol, _cursorCol + count);
    for (var i = 0; i < count; i++) {
      row.add(_TermCell(' ', blankStyle));
    }
    _pendingWrap = false;
    _invalidateRow(_cursorRow);
  }

  void _eraseChars(int n) {
    final end = math.min(_cols, _cursorCol + n);
    final row = _grid[_cursorRow];
    final blankStyle = _eraseStyle;
    for (var c = _cursorCol; c < end; c++) {
      row[c] = _TermCell(' ', blankStyle);
    }
    _pendingWrap = false;
    _invalidateRow(_cursorRow);
  }

  void _applySgrRaw(String paramStr) {
    if (paramStr.isEmpty) {
      _style = _AnsiStyle.normal;
      return;
    }
    final tokens = paramStr.split(';');
    final codes = <int>[];
    for (final tok in tokens) {
      if (tok.contains(':')) {
        // Support ISO 8613-6 colon-separated extended colors (e.g. 38:2::r:g:b or 38:5:n)
        final sub = tok.split(':');
        final lead = int.tryParse(sub.first) ?? 0;
        if ((lead == 38 || lead == 48) && sub.length >= 3) {
          final mode = int.tryParse(sub[1]) ?? 0;
          if (mode == 5) {
            codes.addAll(<int>[lead, 5, int.tryParse(sub[2]) ?? 0]);
            continue;
          } else if (mode == 2) {
            // 38:2:colorspace:r:g:b or 38:2:r:g:b
            final offset = sub.length >= 6 ? 3 : 2;
            if (sub.length >= offset + 3) {
              codes.addAll(<int>[
                lead,
                2,
                int.tryParse(sub[offset]) ?? 0,
                int.tryParse(sub[offset + 1]) ?? 0,
                int.tryParse(sub[offset + 2]) ?? 0,
              ]);
              continue;
            }
          }
        }
        codes.add(lead);
      } else {
        codes.add(int.tryParse(tok) ?? 0);
      }
    }
    _applySgr(codes);
  }

  void _applySgr(List<int> codes) {
    if (codes.isEmpty) {
      _style = _AnsiStyle.normal;
      return;
    }
    var i = 0;
    while (i < codes.length) {
      final c = codes[i];
      if (c == 0) {
        _style = _AnsiStyle.normal;
      } else if (c == 1) {
        _style = _style.copyWith(bold: true);
      } else if (c == 2) {
        _style = _style.copyWith(dim: true);
      } else if (c == 3) {
        _style = _style.copyWith(italic: true);
      } else if (c == 4 || c == 21) {
        _style = _style.copyWith(underline: true);
      } else if (c == 7) {
        _style = _style.copyWith(inverse: true);
      } else if (c == 22) {
        _style = _style.copyWith(bold: false, dim: false);
      } else if (c == 23) {
        _style = _style.copyWith(italic: false);
      } else if (c == 24) {
        _style = _style.copyWith(underline: false);
      } else if (c == 27) {
        _style = _style.copyWith(inverse: false);
      } else if (c >= 30 && c <= 37) {
        _style = _style.copyWith(fg: _ansiStandard[c - 30]);
      } else if (c == 39) {
        _style = _style.copyWith(clearFg: true);
      } else if (c >= 40 && c <= 47) {
        _style = _style.copyWith(bg: _ansiStandard[c - 40]);
      } else if (c == 49) {
        _style = _style.copyWith(clearBg: true);
      } else if (c >= 90 && c <= 97) {
        _style = _style.copyWith(fg: _ansiBright[c - 90]);
      } else if (c >= 100 && c <= 107) {
        _style = _style.copyWith(bg: _ansiBright[c - 100]);
      } else if ((c == 38 || c == 48) && i + 1 < codes.length) {
        final isFg = c == 38;
        final mode = codes[i + 1];
        if (mode == 5 && i + 2 < codes.length) {
          final color = _colorFrom256(codes[i + 2]);
          _style = isFg ? _style.copyWith(fg: color) : _style.copyWith(bg: color);
          i += 2;
        } else if (mode == 2 && i + 4 < codes.length) {
          final r = codes[i + 2].clamp(0, 255);
          final g = codes[i + 3].clamp(0, 255);
          final b = codes[i + 4].clamp(0, 255);
          final color = Color.fromARGB(255, r, g, b);
          _style = isFg ? _style.copyWith(fg: color) : _style.copyWith(bg: color);
          i += 4;
        }
      }
      i++;
    }
  }

  static Color _colorFrom256(int n) {
    final idx = n.clamp(0, 255);
    if (idx < 8) return _ansiStandard[idx];
    if (idx < 16) return _ansiBright[idx - 8];
    if (idx < 232) {
      final v = idx - 16;
      final r = (v ~/ 36) * 51;
      final g = ((v % 36) ~/ 6) * 51;
      final b = (v % 6) * 51;
      return Color.fromARGB(255, r, g, b);
    }
    final gray = 8 + (idx - 232) * 10;
    return Color.fromARGB(255, gray, gray, gray);
  }
}

/// Encodes a Flutter logical keyboard key + modifiers into its VT100/xterm
/// escape sequence (or `null` if the key should not emit terminal input).
String? encodeVtKey({
  required LogicalKeyboardKey key,
  String? character,
  bool ctrl = false,
  bool alt = false,
  bool shift = false,
  bool appCursorKeys = false,
}) {
  if (ctrl && !alt) {
    final label = key.keyLabel.toLowerCase();
    if (label.length == 1) {
      final code = label.codeUnitAt(0);
      if (code >= 0x61 && code <= 0x7A) {
        return String.fromCharCode(code - 0x60);
      }
    }
    if (key == LogicalKeyboardKey.space) return '\x00';
    if (key == LogicalKeyboardKey.bracketLeft) return '\x1b';
    if (key == LogicalKeyboardKey.backslash) return '\x1c';
    if (key == LogicalKeyboardKey.bracketRight) return '\x1d';
    if (key == LogicalKeyboardKey.digit6) return '\x1e';
    if (key == LogicalKeyboardKey.minus) return '\x1f';
  }

  final cursorPrefix = appCursorKeys ? '\x1bO' : '\x1b[';
  if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
    return '\r';
  }
  if (key == LogicalKeyboardKey.backspace) {
    return alt ? '\x1b\x7f' : '\x7f';
  }
  if (key == LogicalKeyboardKey.tab) {
    return shift ? '\x1b[Z' : '\t';
  }
  if (key == LogicalKeyboardKey.escape) {
    return '\x1b';
  }
  if (key == LogicalKeyboardKey.arrowUp) {
    return '${cursorPrefix}A';
  }
  if (key == LogicalKeyboardKey.arrowDown) {
    return '${cursorPrefix}B';
  }
  if (key == LogicalKeyboardKey.arrowRight) {
    return '${cursorPrefix}C';
  }
  if (key == LogicalKeyboardKey.arrowLeft) {
    return '${cursorPrefix}D';
  }
  if (key == LogicalKeyboardKey.home) {
    return '${cursorPrefix}H';
  }
  if (key == LogicalKeyboardKey.end) {
    return '${cursorPrefix}F';
  }
  if (key == LogicalKeyboardKey.pageUp) {
    return '\x1b[5~';
  }
  if (key == LogicalKeyboardKey.pageDown) {
    return '\x1b[6~';
  }
  if (key == LogicalKeyboardKey.insert) {
    return '\x1b[2~';
  }
  if (key == LogicalKeyboardKey.delete) {
    return '\x1b[3~';
  }
  if (key == LogicalKeyboardKey.f1) return '\x1bOP';
  if (key == LogicalKeyboardKey.f2) return '\x1bOQ';
  if (key == LogicalKeyboardKey.f3) return '\x1bOR';
  if (key == LogicalKeyboardKey.f4) return '\x1bOS';
  if (key == LogicalKeyboardKey.f5) return '\x1b[15~';
  if (key == LogicalKeyboardKey.f6) return '\x1b[17~';
  if (key == LogicalKeyboardKey.f7) return '\x1b[18~';
  if (key == LogicalKeyboardKey.f8) return '\x1b[19~';
  if (key == LogicalKeyboardKey.f9) return '\x1b[20~';
  if (key == LogicalKeyboardKey.f10) return '\x1b[21~';
  if (key == LogicalKeyboardKey.f11) return '\x1b[23~';
  if (key == LogicalKeyboardKey.f12) return '\x1b[24~';

  if (character != null && character.isNotEmpty) {
    final first = character.codeUnitAt(0);
    if (first >= 0x20 && first != 0x7F) {
      return alt ? '\x1b$character' : character;
    }
  }
  return null;
}

/// Built-in Zero-SSH Persistent OS PTY Terminal overlay/pane.
///
/// Communicates exclusively via `NdAppStore` (`/api/pty/{list,open,input,poll,resize,close}`)
/// over PeerFS `:48025` (or local OS PTY when targeting `self`).
class PtyTerminalView extends StatefulWidget {
  const PtyTerminalView({
    super.key,
    required this.store,
    required this.toasts,
    required this.host,
    required this.onClose,
    this.enableResizeDebounce = true,
  });

  final NdAppStore store;
  final NdToastController toasts;
  final HostConfig host;
  final VoidCallback onClose;
  final bool enableResizeDebounce;

  @override
  State<PtyTerminalView> createState() => _PtyTerminalViewState();
}

class _PtyTerminalViewState extends State<PtyTerminalView> {
  final PtyTerminalBuffer _buffer = PtyTerminalBuffer(cols: 100, rows: 30);
  final ScrollController _scrollCtrl = ScrollController();
  final FocusNode _canvasFocus = FocusNode();
  final TextEditingController _inputCtrl = TextEditingController();
  final FocusNode _inputFocus = FocusNode();

  List<PtySessionInfo> _sessions = const <PtySessionInfo>[];
  String? _activeSessionId;
  bool _alive = true;
  int? _exitCode;
  int _cursor = 0;
  int _cols = 100;
  int _rows = 30;
  bool _loading = true;
  String? _error;

  int _pollGeneration = 0;
  Timer? _resizeDebounce;
  bool _autoScroll = true;
  bool _canvasFocused = false;
  bool _showInputBar = true;

  HostCapabilities get _caps => widget.store.capabilitiesFor(widget.host);
  String get _targetHostId => _caps.isSelf ? 'self' : widget.host.id;

  @override
  void initState() {
    super.initState();
    _scrollCtrl.addListener(_onScrollChanged);
    _canvasFocus.addListener(_onCanvasFocusChanged);
    unawaited(_bootstrap());
  }

  @override
  void didUpdateWidget(covariant PtyTerminalView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.host.id != widget.host.id) {
      _pollGeneration++;
      _resizeDebounce?.cancel();
      _buffer.resetAll();
      _buffer.resize(_cols, _rows);
      _sessions = const <PtySessionInfo>[];
      _activeSessionId = null;
      _error = null;
      _loading = true;
      unawaited(_bootstrap());
    }
  }

  @override
  void dispose() {
    _pollGeneration++;
    _resizeDebounce?.cancel();
    _scrollCtrl.removeListener(_onScrollChanged);
    _canvasFocus.removeListener(_onCanvasFocusChanged);
    _scrollCtrl.dispose();
    _canvasFocus.dispose();
    _inputCtrl.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  void _onCanvasFocusChanged() {
    if (!mounted) return;
    if (_canvasFocused != _canvasFocus.hasFocus) {
      setState(() => _canvasFocused = _canvasFocus.hasFocus);
    }
  }

  void _onScrollChanged() {
    if (!_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    final nearBottom = (pos.maxScrollExtent - pos.pixels) <= 36;
    _autoScroll = nearBottom;
  }

  void _scrollToBottom() {
    if (!_autoScroll || _buffer.inAltScreen) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollCtrl.hasClients || _buffer.inAltScreen) return;
      _scrollCtrl.jumpTo(_scrollCtrl.position.maxScrollExtent);
    });
  }

  Future<void> _bootstrap() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await widget.store.listPtySessions(_targetHostId);
      if (!mounted) return;
      setState(() => _sessions = list);
      final preferred = list.where((s) => s.alive).firstOrNull ?? list.firstOrNull;
      await _openOrAttach(sessionId: preferred?.sessionId);
    } catch (e) {
      if (!mounted) return;
      final msg = e is EngineApiException ? e.message : e.toString();
      setState(() {
        _loading = false;
        _error = msg;
      });
    }
  }

  Future<void> _openOrAttach({String? sessionId}) async {
    final gen = ++_pollGeneration;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final opened = await widget.store.openPtySession(
        hostId: _targetHostId,
        sessionId: sessionId,
        cols: _cols,
        rows: _rows,
      );
      if (!mounted || gen != _pollGeneration) return;

      _buffer.resetAll();
      _buffer.resize(_cols, _rows);
      final replayBytes = opened.decodeBytes();
      if (replayBytes.isNotEmpty) {
        _buffer.writeBytes(replayBytes);
      }

      List<PtySessionInfo> refreshedList = _sessions;
      try {
        refreshedList = await widget.store.listPtySessions(_targetHostId);
      } catch (_) {}
      if (!mounted || gen != _pollGeneration) return;

      // Ensure active session appears in tabs even if list call failed or lagged.
      if (!refreshedList.any((s) => s.sessionId == opened.sessionId)) {
        refreshedList = <PtySessionInfo>[
          ...refreshedList,
          PtySessionInfo(
            sessionId: opened.sessionId,
            title: opened.title,
            cols: opened.cols,
            rows: opened.rows,
            alive: opened.alive,
            cursor: opened.cursor,
          ),
        ];
      }

      setState(() {
        _sessions = refreshedList;
        _activeSessionId = opened.sessionId;
        _alive = opened.alive;
        _exitCode = null;
        _cursor = opened.cursor;
        _loading = false;
        _error = null;
        _autoScroll = true;
      });
      _scrollToBottom();

      if (opened.alive) {
        unawaited(_runPollLoop(gen, opened.sessionId));
      }
    } catch (e) {
      if (!mounted || gen != _pollGeneration) return;
      final msg = e is EngineApiException ? e.message : e.toString();
      setState(() {
        _loading = false;
        _error = msg;
      });
    }
  }

  Future<void> _runPollLoop(int generation, String sessionId) async {
    while (mounted && generation == _pollGeneration && _alive) {
      try {
        final poll = await widget.store.pollPtySession(
          hostId: _targetHostId,
          sessionId: sessionId,
          cursor: _cursor,
        );
        if (!mounted || generation != _pollGeneration) return;

        final wasAltScreen = _buffer.inAltScreen;
        final rawBytes = poll.decodeBytes();
        final changed = rawBytes.isNotEmpty ||
            poll.cursor != _cursor ||
            poll.alive != _alive ||
            poll.exitCode != _exitCode;

        if (rawBytes.isNotEmpty) {
          _buffer.writeBytes(rawBytes);
        }
        _cursor = poll.cursor;
        _alive = poll.alive;
        _exitCode = poll.exitCode;

        if (changed) {
          setState(() {
            if (!_alive) {
              _sessions = _sessions
                  .map(
                    (s) => s.sessionId == sessionId
                        ? PtySessionInfo(
                            sessionId: s.sessionId,
                            title: s.title,
                            cols: s.cols,
                            rows: s.rows,
                            alive: false,
                            exitCode: _exitCode,
                            cursor: _cursor,
                            createdAt: s.createdAt,
                          )
                        : s,
                  )
                  .toList(growable: false);
            }
          });
          if (!wasAltScreen && _buffer.inAltScreen) {
            _canvasFocus.requestFocus();
          } else {
            _scrollToBottom();
          }
        }

        if (!_alive) {
          break;
        }
        // Yield briefly to keep UI responsive if poll returns immediately (e.g. mock transport).
        await Future<void>.delayed(const Duration(milliseconds: 20));
      } catch (_) {
        if (!mounted || generation != _pollGeneration) return;
        await Future<void>.delayed(const Duration(milliseconds: 600));
      }
    }
  }

  Future<void> _sendRaw(String text) async {
    final sid = _activeSessionId;
    if (sid == null || sid.isEmpty || text.isEmpty) return;
    _autoScroll = true;
    try {
      await widget.store.sendPtyText(
        hostId: _targetHostId,
        sessionId: sid,
        text: text,
      );
    } catch (e) {
      if (!mounted) return;
      final msg = e is EngineApiException ? e.message : e.toString();
      widget.toasts.err(msg);
    }
  }

  Future<void> _pasteClipboard() async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = clip?.text;
    if (raw == null || raw.isEmpty) return;
    final normalized = raw.replaceAll('\r\n', '\r').replaceAll('\n', '\r');
    await _sendRaw(normalized);
  }

  Future<void> _submitInputBar() async {
    final text = _inputCtrl.text;
    _inputCtrl.clear();
    await _sendRaw('$text\r');
  }

  Future<void> _closeSession(String sessionId) async {
    final l10n = widget.store.l10n;
    try {
      await widget.store.closePtySession(
        hostId: _targetHostId,
        sessionId: sessionId,
      );
      if (!mounted) return;
      final remaining = _sessions.where((s) => s.sessionId != sessionId).toList(growable: false);
      setState(() => _sessions = remaining);

      if (_activeSessionId == sessionId) {
        _pollGeneration++;
        if (remaining.isNotEmpty) {
          await _openOrAttach(sessionId: remaining.first.sessionId);
        } else {
          setState(() {
            _activeSessionId = null;
            _alive = false;
            _buffer.resetAll();
          });
        }
      }
    } catch (e) {
      if (!mounted) return;
      widget.toasts.err(e is EngineApiException ? e.message : '${l10n.close}: $e');
    }
  }

  void _scheduleResize(int cols, int rows) {
    if (cols == _cols && rows == _rows) return;
    setState(() {
      _cols = cols;
      _rows = rows;
      _buffer.resize(cols, rows);
    });
    final sid = _activeSessionId;
    if (sid == null || sid.isEmpty || !_alive) return;

    if (!widget.enableResizeDebounce) {
      unawaited(
        widget.store
            .resizePtySession(
              hostId: _targetHostId,
              sessionId: sid,
              cols: cols,
              rows: rows,
            )
            .catchError((_) {}),
      );
      return;
    }

    _resizeDebounce?.cancel();
    _resizeDebounce = Timer(const Duration(milliseconds: 250), () {
      if (!mounted || _activeSessionId != sid || !_alive) return;
      unawaited(
        widget.store
            .resizePtySession(
              hostId: _targetHostId,
              sessionId: sid,
              cols: _cols,
              rows: _rows,
            )
            .catchError((_) {}),
      );
    });
  }

  KeyEventResult _handleCanvasKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (_activeSessionId == null || !_alive) {
      return KeyEventResult.ignored;
    }

    final ctrl = HardwareKeyboard.instance.isControlPressed;
    final alt = HardwareKeyboard.instance.isAltPressed;
    final shift = HardwareKeyboard.instance.isShiftPressed;
    final meta = HardwareKeyboard.instance.isMetaPressed;
    final key = event.logicalKey;

    // Direct PTY paste on Cmd+V (macOS) or Ctrl+Shift+V (Linux/Windows).
    if ((meta && key == LogicalKeyboardKey.keyV) ||
        (ctrl && shift && key == LogicalKeyboardKey.keyV)) {
      unawaited(_pasteClipboard());
      return KeyEventResult.handled;
    }

    // Allow Cmd+C and other OS Meta shortcuts to pass through cleanly.
    if (meta) {
      return KeyEventResult.ignored;
    }

    final mapped = encodeVtKey(
      key: key,
      character: event.character,
      ctrl: ctrl,
      alt: alt,
      shift: shift,
      appCursorKeys: _buffer.applicationCursorKeys,
    );

    if (mapped != null) {
      unawaited(_sendRaw(mapped));
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  Future<void> _copyAll() async {
    final l10n = widget.store.l10n;
    final text = _buffer.plainText;
    await Clipboard.setData(ClipboardData(text: text));
    widget.toasts.ok(l10n.copied);
  }

  Future<void> _openSystemSsh() async {
    try {
      await widget.store.openTerminal(widget.host.id);
    } catch (e) {
      widget.toasts.err(e is EngineApiException ? e.message : e.toString());
    }
  }

  void _toggleInputBar() {
    setState(() => _showInputBar = !_showInputBar);
    if (!_showInputBar) {
      _canvasFocus.requestFocus();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = widget.store.l10n;
    final caps = _caps;
    final arrowPrefix = _buffer.applicationCursorKeys ? '\x1bO' : '\x1b[';

    return ColoredBox(
      color: _termBg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Top Toolbar
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: const BoxDecoration(
              color: _termBarBg,
              border: Border(bottom: BorderSide(color: _termBorder, width: 1)),
            ),
            child: Row(
              children: [
                Tooltip(
                  message: l10n.ptyKeepAliveHint,
                  child: _DarkToolbarButton(
                    icon: NdIconData.arrowLeft,
                    label: l10n.ptyBack,
                    onPressed: widget.onClose,
                  ),
                ),
                const SizedBox(width: 10),
                const NdIcon(NdIconData.terminal, size: 15, color: _termAccent),
                const SizedBox(width: 7),
                Flexible(
                  child: Text(
                    widget.host.alias,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: NdTextStyles.ui(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: _termFg,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                _DarkPill(
                  label: caps.isSelf
                      ? l10n.ptyLocalBadge
                      : ((_activeSessionId?.startsWith('ssh-') ?? false)
                          ? 'SSH PTY'
                          : l10n.ptyZeroSshBadge),
                  accent: true,
                ),
                const SizedBox(width: 6),
                _DarkPill(
                  label: '${_cols}x$_rows',
                  mono: true,
                ),
                if (_activeSessionId != null) ...[
                  const SizedBox(width: 6),
                  _DarkPill(
                    label: _alive ? l10n.ptySessionAlive : l10n.ptySessionExited(_exitCode),
                    dotColor: _alive ? const Color(0xFF3FB950) : _termMuted,
                  ),
                ],
                const Spacer(),
                _DarkToolbarButton(
                  icon: NdIconData.copy,
                  label: l10n.ptyCopyAll,
                  onPressed: () => unawaited(_copyAll()),
                ),
                const SizedBox(width: 6),
                _DarkToolbarButton(
                  icon: NdIconData.trash,
                  label: l10n.ptyClearScreen,
                  onPressed: () => setState(() => _buffer.clear()),
                ),
                if (caps.supportsSsh) ...[
                  const SizedBox(width: 6),
                  _DarkToolbarButton(
                    icon: NdIconData.externalLink,
                    label: l10n.ptySystemSsh,
                    onPressed: () => unawaited(_openSystemSsh()),
                  ),
                ],
              ],
            ),
          ),

          // Persistent Session Tabs Strip
          Container(
            height: 36,
            padding: const EdgeInsets.symmetric(horizontal: 10),
            decoration: const BoxDecoration(
              color: _termSubBarBg,
              border: Border(bottom: BorderSide(color: _termBorder, width: 1)),
            ),
            child: Row(
              children: [
                Expanded(
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    itemCount: _sessions.length,
                    separatorBuilder: (_, __) => const SizedBox(width: 6),
                    itemBuilder: (context, idx) {
                      final s = _sessions[idx];
                      final selected = s.sessionId == _activeSessionId;
                      return _SessionTabChip(
                        session: s,
                        selected: selected,
                        closeTooltip: l10n.ptyCloseSession,
                        onSelect: () {
                          if (!selected) {
                            unawaited(_openOrAttach(sessionId: s.sessionId));
                          }
                        },
                        onClose: () => unawaited(_closeSession(s.sessionId)),
                      );
                    },
                  ),
                ),
                const SizedBox(width: 8),
                _DarkToolbarButton(
                  icon: NdIconData.plus,
                  label: l10n.ptyNewSession,
                  accent: true,
                  onPressed: () => unawaited(_openOrAttach(sessionId: null)),
                ),
              ],
            ),
          ),

          // Dark 2D VT100/xterm Terminal Output Canvas
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final availW = math.max(120.0, constraints.maxWidth - 28.0);
                final availH = math.max(80.0, constraints.maxHeight - 20.0);
                final nextCols = (availW / 7.85).floor().clamp(40, 240);
                final nextRows = (availH / 18.5).floor().clamp(12, 80);
                if (nextCols != _cols || nextRows != _rows) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) _scheduleResize(nextCols, nextRows);
                  });
                }

                if (_loading && _activeSessionId == null) {
                  return Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            valueColor: AlwaysStoppedAnimation<Color>(_termAccent),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Text(
                          l10n.ptyConnecting,
                          style: NdTextStyles.ui(fontSize: 12.5, color: _termMuted),
                        ),
                      ],
                    ),
                  );
                }

                if (_error != null && _activeSessionId == null) {
                  return Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 440),
                      child: Padding(
                        padding: const EdgeInsets.all(20),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const NdIcon(NdIconData.warning, size: 26, color: Color(0xFFFF7B72)),
                            const SizedBox(height: 10),
                            Text(
                              _error!,
                              textAlign: TextAlign.center,
                              style: NdTextStyles.ui(
                                fontSize: 13,
                                color: _termFg,
                                height: 1.45,
                              ),
                            ),
                            const SizedBox(height: 14),
                            Wrap(
                              spacing: 8,
                              children: [
                                _DarkToolbarButton(
                                  icon: NdIconData.refresh,
                                  label: l10n.refresh,
                                  accent: true,
                                  onPressed: () => unawaited(_bootstrap()),
                                ),
                                if (caps.supportsSsh)
                                  _DarkToolbarButton(
                                    icon: NdIconData.externalLink,
                                    label: l10n.ptySystemSsh,
                                    onPressed: () => unawaited(_openSystemSsh()),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                }

                return Focus(
                  focusNode: _canvasFocus,
                  onKeyEvent: _handleCanvasKey,
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTap: () => _canvasFocus.requestFocus(),
                    child: SelectionArea(
                      child: ListView.builder(
                        controller: _scrollCtrl,
                        padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
                        itemCount: _buffer.lineCount,
                        itemBuilder: (context, index) {
                          return Text.rich(
                            _buffer.lineSpanAt(
                              index,
                              fontSize: 13.0,
                              showCursor: _canvasFocused && _alive,
                            ),
                            softWrap: false,
                            overflow: TextOverflow.clip,
                          );
                        },
                      ),
                    ),
                  ),
                );
              },
            ),
          ),

          // Bottom Shortcut Keys & Collapsible IME-Friendly Command Input Bar
          Container(
            padding: EdgeInsets.fromLTRB(10, 6, 10, _showInputBar ? 8 : 6),
            decoration: const BoxDecoration(
              color: _termBarBg,
              border: Border(top: BorderSide(color: _termBorder, width: 1)),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            _QuickKeyChip(
                              label: 'Esc',
                              onPressed: () => unawaited(_sendRaw('\x1b')),
                            ),
                            const SizedBox(width: 5),
                            _QuickKeyChip(
                              label: 'Ctrl+C',
                              onPressed: () => unawaited(_sendRaw('\x03')),
                            ),
                            const SizedBox(width: 5),
                            _QuickKeyChip(
                              label: 'Ctrl+D',
                              onPressed: () => unawaited(_sendRaw('\x04')),
                            ),
                            const SizedBox(width: 5),
                            _QuickKeyChip(
                              label: 'Tab',
                              onPressed: () => unawaited(_sendRaw('\t')),
                            ),
                            const SizedBox(width: 5),
                            _QuickKeyChip(
                              label: '↑',
                              onPressed: () => unawaited(_sendRaw('${arrowPrefix}A')),
                            ),
                            const SizedBox(width: 5),
                            _QuickKeyChip(
                              label: '↓',
                              onPressed: () => unawaited(_sendRaw('${arrowPrefix}B')),
                            ),
                            const SizedBox(width: 5),
                            _QuickKeyChip(
                              label: '←',
                              onPressed: () => unawaited(_sendRaw('${arrowPrefix}D')),
                            ),
                            const SizedBox(width: 5),
                            _QuickKeyChip(
                              label: '→',
                              onPressed: () => unawaited(_sendRaw('${arrowPrefix}C')),
                            ),
                            const SizedBox(width: 5),
                            _QuickKeyChip(
                              label: 'Enter',
                              onPressed: () => unawaited(_sendRaw('\r')),
                            ),
                            const SizedBox(width: 10),
                            Text(
                              l10n.ptyKeepAliveHint,
                              style: NdTextStyles.ui(fontSize: 11, color: _termMuted),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    _QuickKeyChip(
                      label: _showInputBar ? 'Hide IME' : 'IME Bar',
                      onPressed: _toggleInputBar,
                    ),
                  ],
                ),
                if (_showInputBar) ...[
                  const SizedBox(height: 7),
                  Row(
                    children: [
                      Expanded(
                        child: SizedBox(
                          height: 32,
                          child: TextField(
                            controller: _inputCtrl,
                            focusNode: _inputFocus,
                            enabled: _activeSessionId != null && _alive,
                            style: NdTextStyles.mono(fontSize: 12.5, color: _termFg),
                            cursorColor: _termAccent,
                            decoration: InputDecoration(
                              filled: true,
                              fillColor: _termBg,
                              hintText: l10n.ptyInputHint,
                              hintStyle: NdTextStyles.ui(fontSize: 12, color: _termMuted),
                              contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: NdRadii.controlBorder,
                                borderSide: const BorderSide(color: _termBorder, width: 1),
                              ),
                              focusedBorder: OutlineInputBorder(
                                borderRadius: NdRadii.controlBorder,
                                borderSide: const BorderSide(color: _termAccent, width: 1.2),
                              ),
                              disabledBorder: OutlineInputBorder(
                                borderRadius: NdRadii.controlBorder,
                                borderSide: const BorderSide(color: _termBorder, width: 1),
                              ),
                            ),
                            onSubmitted: (_) => unawaited(_submitInputBar()),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      _DarkToolbarButton(
                        icon: NdIconData.sendRight,
                        label: l10n.ptySend,
                        accent: true,
                        enabled: _activeSessionId != null && _alive,
                        onPressed: () => unawaited(_submitInputBar()),
                      ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _DarkPill extends StatelessWidget {
  const _DarkPill({
    required this.label,
    this.accent = false,
    this.mono = false,
    this.dotColor,
  });

  final String label;
  final bool accent;
  final bool mono;
  final Color? dotColor;

  @override
  Widget build(BuildContext context) {
    final bg = accent ? _termAccent.withValues(alpha: 0.16) : const Color(0xFF1F2630);
    final bd = accent ? _termAccent.withValues(alpha: 0.42) : _termBorder;
    final fg = accent ? const Color(0xFF5EEAD4) : _termMuted;

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: NdRadii.pillBorder,
        border: Border.all(color: bd, width: 1),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (dotColor != null) ...[
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(color: dotColor, shape: BoxShape.circle),
            ),
            const SizedBox(width: 5),
          ],
          Text(
            label,
            style: mono
                ? NdTextStyles.mono(fontSize: 10.5, fontWeight: FontWeight.w600, color: fg)
                : NdTextStyles.ui(fontSize: 10.5, fontWeight: FontWeight.w600, color: fg),
          ),
        ],
      ),
    );
  }
}

class _DarkToolbarButton extends StatefulWidget {
  const _DarkToolbarButton({
    this.icon,
    required this.label,
    required this.onPressed,
    this.accent = false,
    this.enabled = true,
  });

  final NdIconData? icon;
  final String label;
  final VoidCallback onPressed;
  final bool accent;
  final bool enabled;

  @override
  State<_DarkToolbarButton> createState() => _DarkToolbarButtonState();
}

class _DarkToolbarButtonState extends State<_DarkToolbarButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final bg = widget.accent
        ? (_hovered && widget.enabled ? const Color(0xFF0F766E) : const Color(0xFF0D9488))
        : (_hovered && widget.enabled ? const Color(0xFF26303D) : const Color(0xFF1E252F));
    final bd = widget.accent ? Colors.transparent : _termBorder;
    final fg = widget.accent ? Colors.white : _termFg;

    return Opacity(
      opacity: widget.enabled ? 1.0 : 0.45,
      child: MouseRegion(
        cursor: widget.enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.enabled ? widget.onPressed : null,
          child: Container(
            height: 26,
            padding: const EdgeInsets.symmetric(horizontal: 9),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: NdRadii.buttonBorder,
              border: Border.all(color: bd, width: 1),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.icon != null) ...[
                  NdIcon(widget.icon!, size: 12.5, color: fg),
                  const SizedBox(width: 5),
                ],
                Text(
                  widget.label,
                  style: NdTextStyles.ui(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w500,
                    color: fg,
                    height: 1.1,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SessionTabChip extends StatefulWidget {
  const _SessionTabChip({
    required this.session,
    required this.selected,
    required this.closeTooltip,
    required this.onSelect,
    required this.onClose,
  });

  final PtySessionInfo session;
  final bool selected;
  final String closeTooltip;
  final VoidCallback onSelect;
  final VoidCallback onClose;

  @override
  State<_SessionTabChip> createState() => _SessionTabChipState();
}

class _SessionTabChipState extends State<_SessionTabChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final bg = widget.selected
        ? _termAccent.withValues(alpha: 0.18)
        : (_hovered ? const Color(0xFF1F2630) : const Color(0xFF171D26));
    final bd = widget.selected ? _termAccent.withValues(alpha: 0.50) : _termBorder;
    final fg = widget.selected ? _termFg : _termMuted;

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onSelect,
        child: Container(
          padding: const EdgeInsets.only(left: 9, right: 5),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: NdRadii.controlBorder,
            border: Border.all(color: bd, width: 1),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(
                  color: widget.session.alive ? const Color(0xFF3FB950) : _termMuted,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 160),
                child: Text(
                  widget.session.displayTitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: NdTextStyles.mono(
                    fontSize: 11.5,
                    fontWeight: widget.selected ? FontWeight.w600 : FontWeight.w500,
                    color: fg,
                  ),
                ),
              ),
              const SizedBox(width: 5),
              Tooltip(
                message: widget.closeTooltip,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: widget.onClose,
                  child: const Padding(
                    padding: EdgeInsets.all(3),
                    child: NdIcon(NdIconData.close, size: 11, color: _termMuted),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _QuickKeyChip extends StatefulWidget {
  const _QuickKeyChip({
    required this.label,
    required this.onPressed,
  });

  final String label;
  final VoidCallback onPressed;

  @override
  State<_QuickKeyChip> createState() => _QuickKeyChipState();
}

class _QuickKeyChipState extends State<_QuickKeyChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onPressed,
        child: Container(
          height: 22,
          padding: const EdgeInsets.symmetric(horizontal: 7),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: _hovered ? const Color(0xFF28313E) : const Color(0xFF1C232D),
            borderRadius: BorderRadius.circular(5),
            border: Border.all(color: _termBorder, width: 1),
          ),
          child: Text(
            widget.label,
            style: NdTextStyles.mono(
              fontSize: 10.5,
              fontWeight: FontWeight.w600,
              color: _termFg,
            ),
          ),
        ),
      ),
    );
  }
}
