import 'dart:async';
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

/// Styled cell style for the incremental ANSI SGR parser.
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

  TextStyle toTextStyle(double fontSize) {
    Color resolvedFg = fg ?? _termFg;
    Color? resolvedBg = bg;
    if (inverse) {
      final tmp = resolvedFg;
      resolvedFg = resolvedBg ?? _termBg;
      resolvedBg = tmp;
    }
    if (dim) {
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
  _TermCell(this.char, this.style);
  String char;
  _AnsiStyle style;
}

/// Incremental ANSI SGR + CSI erase + carriage-return terminal buffer.
///
/// Strips OSC window-title noise (`\x1b]...\x07`, `\x1b]...\x1b\\`), preserves
/// full 8/16/256/24-bit SGR color styling, and handles `\r`, `\b`, `\t`,
/// CSI erase (`2J`, `3J`, `K`, `2K`), and chunk-boundary escape splits cleanly.
class PtyTerminalBuffer {
  PtyTerminalBuffer({this.maxLines = 4000});

  final int maxLines;

  final List<List<_TermCell>> _lines = <List<_TermCell>>[<_TermCell>[]];
  final List<TextSpan?> _spanCache = <TextSpan?>[null];
  int _row = 0;
  int _col = 0;
  _AnsiStyle _style = _AnsiStyle.normal;
  String _pendingEsc = '';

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

  int get lineCount => _lines.length;

  void clear() {
    _lines
      ..clear()
      ..add(<_TermCell>[]);
    _spanCache
      ..clear()
      ..add(null);
    _row = 0;
    _col = 0;
    _pendingEsc = '';
  }

  void resetAll() {
    clear();
    _style = _AnsiStyle.normal;
  }

  /// Plain-text representation for `[Copy All]`.
  String get plainText {
    final sb = StringBuffer();
    for (var i = 0; i < _lines.length; i++) {
      if (i > 0) sb.writeln();
      for (final cell in _lines[i]) {
        sb.write(cell.char);
      }
    }
    return sb.toString();
  }

  TextSpan lineSpanAt(int index, {double fontSize = 13.0}) {
    if (index < 0 || index >= _lines.length) {
      return const TextSpan(text: '');
    }
    final cached = _spanCache[index];
    if (cached != null) return cached;

    final cells = _lines[index];
    if (cells.isEmpty) {
      final empty = TextSpan(
        text: ' ',
        style: _AnsiStyle.normal.toTextStyle(fontSize),
      );
      _spanCache[index] = empty;
      return empty;
    }

    final spans = <TextSpan>[];
    var curStyle = cells.first.style;
    final run = StringBuffer();

    for (final cell in cells) {
      if (cell.style != curStyle) {
        spans.add(TextSpan(text: run.toString(), style: curStyle.toTextStyle(fontSize)));
        run.clear();
        curStyle = cell.style;
      }
      run.write(cell.char);
    }
    if (run.isNotEmpty) {
      spans.add(TextSpan(text: run.toString(), style: curStyle.toTextStyle(fontSize)));
    }

    final built = spans.length == 1 ? spans.first : TextSpan(children: spans);
    _spanCache[index] = built;
    return built;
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
        // Escape sequence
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
            if (len - i < 64) {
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
          var j = i + 2;
          var foundEnd = false;
          while (j < len) {
            final c = input.codeUnitAt(j);
            if (c == 0x07) {
              j += 1;
              foundEnd = true;
              break;
            }
            if (c == 0x1B && j + 1 < len && input.codeUnitAt(j + 1) == 0x5C) {
              j += 2;
              foundEnd = true;
              break;
            }
            j++;
          }
          if (!foundEnd) {
            if (len - i < 512) {
              _pendingEsc = input.substring(i);
            }
            break;
          }
          i = j;
          continue;
        } else if (next == 0x28 || next == 0x29 || next == 0x2A || next == 0x2B) {
          // Character set designation: ESC ( B etc. (3 bytes)
          if (i + 2 >= len) {
            _pendingEsc = input.substring(i);
            break;
          }
          i += 3;
          continue;
        } else {
          // Other 2-byte ESC sequence (e.g. ESC =, ESC >, ESC M)
          i += 2;
          continue;
        }
      }

      if (code == 0x0D) {
        // CR
        _col = 0;
        i++;
        continue;
      }
      if (code == 0x0A) {
        // LF
        _newLine();
        i++;
        continue;
      }
      if (code == 0x08) {
        // BS
        if (_col > 0) _col--;
        i++;
        continue;
      }
      if (code == 0x09) {
        // TAB -> 8-column stops
        final spaces = 8 - (_col % 8);
        for (var s = 0; s < spaces; s++) {
          _putChar(' ');
        }
        i++;
        continue;
      }
      if (code < 0x20 || code == 0x7F) {
        // Ignore BEL and non-printable controls
        i++;
        continue;
      }

      // Handle surrogate pairs cleanly for Unicode characters
      if (code >= 0xD800 && code <= 0xDBFF && i + 1 < len) {
        _putChar(input.substring(i, i + 2));
        i += 2;
      } else {
        _putChar(input[i]);
        i++;
      }
    }
  }

  void _newLine() {
    _row++;
    _col = 0;
    while (_lines.length <= _row) {
      _lines.add(<_TermCell>[]);
      _spanCache.add(null);
    }
    if (_lines.length > maxLines) {
      final drop = _lines.length - maxLines;
      _lines.removeRange(0, drop);
      _spanCache.removeRange(0, drop);
      _row = math.max(0, _row - drop);
    }
  }

  void _putChar(String ch) {
    final line = _lines[_row];
    while (line.length < _col) {
      line.add(_TermCell(' ', _AnsiStyle.normal));
    }
    if (_col < line.length) {
      line[_col] = _TermCell(ch, _style);
    } else {
      line.add(_TermCell(ch, _style));
    }
    _col++;
    _spanCache[_row] = null;
  }

  void _handleCsi(String rawParams, int finalByte) {
    // Ignore private mode prefixes (?, >, !) gracefully
    final clean = rawParams.startsWith('?') || rawParams.startsWith('>') || rawParams.startsWith('!')
        ? rawParams.substring(1)
        : rawParams;
    final parts = clean.isEmpty
        ? const <int>[]
        : clean.split(';').map((s) => int.tryParse(s) ?? 0).toList(growable: false);

    switch (finalByte) {
      case 0x6D: // 'm' SGR
        _applySgr(parts);
      case 0x4A: // 'J' Erase in Display
        final mode = parts.isEmpty ? 0 : parts.first;
        if (mode == 2 || mode == 3) {
          clear();
        } else if (mode == 0) {
          _eraseLineFromCursor();
          if (_row + 1 < _lines.length) {
            _lines.removeRange(_row + 1, _lines.length);
            _spanCache.removeRange(_row + 1, _spanCache.length);
          }
        }
      case 0x4B: // 'K' Erase in Line
        final mode = parts.isEmpty ? 0 : parts.first;
        if (mode == 0) {
          _eraseLineFromCursor();
        } else if (mode == 1) {
          final line = _lines[_row];
          final end = math.min(_col + 1, line.length);
          for (var k = 0; k < end; k++) {
            line[k] = _TermCell(' ', _AnsiStyle.normal);
          }
          _spanCache[_row] = null;
        } else if (mode == 2) {
          _lines[_row].clear();
          _spanCache[_row] = null;
        }
      case 0x47: // 'G' Cursor Horizontal Absolute
        final target = (parts.isEmpty ? 1 : parts.first) - 1;
        _col = math.max(0, target);
      case 0x43: // 'C' Cursor Forward
        final n = parts.isEmpty || parts.first <= 0 ? 1 : parts.first;
        _col += n;
      case 0x44: // 'D' Cursor Back
        final n = parts.isEmpty || parts.first <= 0 ? 1 : parts.first;
        _col = math.max(0, _col - n);
      case 0x48: // 'H' CUP
      case 0x66: // 'f' HVP
        final targetCol = (parts.length >= 2 ? parts[1] : 1) - 1;
        _col = math.max(0, targetCol);
      default:
        break;
    }
  }

  void _eraseLineFromCursor() {
    final line = _lines[_row];
    if (_col < line.length) {
      line.removeRange(_col, line.length);
      _spanCache[_row] = null;
    }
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
      } else if (c == 4) {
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
  final PtyTerminalBuffer _buffer = PtyTerminalBuffer();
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

  HostCapabilities get _caps => widget.store.capabilitiesFor(widget.host);
  String get _targetHostId => _caps.isSelf ? 'self' : widget.host.id;

  @override
  void initState() {
    super.initState();
    _scrollCtrl.addListener(_onScrollChanged);
    unawaited(_bootstrap());
  }

  @override
  void didUpdateWidget(covariant PtyTerminalView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.host.id != widget.host.id) {
      _pollGeneration++;
      _resizeDebounce?.cancel();
      _buffer.resetAll();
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
    _scrollCtrl.dispose();
    _canvasFocus.dispose();
    _inputCtrl.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  void _onScrollChanged() {
    if (!_scrollCtrl.hasClients) return;
    final pos = _scrollCtrl.position;
    final nearBottom = (pos.maxScrollExtent - pos.pixels) <= 36;
    _autoScroll = nearBottom;
  }

  void _scrollToBottom() {
    if (!_autoScroll) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollCtrl.hasClients) return;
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
      final replay = opened.decodeUtf8();
      if (replay.isNotEmpty) {
        _buffer.write(replay);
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

        final text = poll.decodeUtf8();
        final changed = text.isNotEmpty ||
            poll.cursor != _cursor ||
            poll.alive != _alive ||
            poll.exitCode != _exitCode;

        if (text.isNotEmpty) {
          _buffer.write(text);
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
          _scrollToBottom();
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
    _cols = cols;
    _rows = rows;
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
    final meta = HardwareKeyboard.instance.isMetaPressed;
    final key = event.logicalKey;

    // Allow Cmd+C / Cmd+V on macOS to pass through for selection copy.
    if (meta) {
      return KeyEventResult.ignored;
    }

    if (ctrl) {
      final label = key.keyLabel.toLowerCase();
      if (label.length == 1) {
        final code = label.codeUnitAt(0);
        if (code >= 0x61 && code <= 0x7A) {
          final ctrlByte = String.fromCharCode(code - 0x60);
          unawaited(_sendRaw(ctrlByte));
          return KeyEventResult.handled;
        }
      }
    }

    String? mapped;
    if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
      mapped = '\r';
    } else if (key == LogicalKeyboardKey.backspace) {
      mapped = '\x7f';
    } else if (key == LogicalKeyboardKey.tab) {
      mapped = '\t';
    } else if (key == LogicalKeyboardKey.escape) {
      mapped = '\x1b';
    } else if (key == LogicalKeyboardKey.arrowUp) {
      mapped = '\x1b[A';
    } else if (key == LogicalKeyboardKey.arrowDown) {
      mapped = '\x1b[B';
    } else if (key == LogicalKeyboardKey.arrowRight) {
      mapped = '\x1b[C';
    } else if (key == LogicalKeyboardKey.arrowLeft) {
      mapped = '\x1b[D';
    } else if (key == LogicalKeyboardKey.home) {
      mapped = '\x1b[H';
    } else if (key == LogicalKeyboardKey.end) {
      mapped = '\x1b[F';
    } else if (key == LogicalKeyboardKey.delete) {
      mapped = '\x1b[3~';
    } else if (event.character != null && event.character!.isNotEmpty) {
      mapped = event.character;
    }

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

  @override
  Widget build(BuildContext context) {
    final l10n = widget.store.l10n;
    final caps = _caps;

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
                  label: caps.isSelf ? l10n.ptyLocalBadge : l10n.ptyZeroSshBadge,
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

          // Dark Terminal Output Canvas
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
                            _buffer.lineSpanAt(index, fontSize: 13.0),
                            softWrap: true,
                          );
                        },
                      ),
                    ),
                  ),
                );
              },
            ),
          ),

          // Bottom Shortcut Keys & IME-Friendly Command Input Bar
          Container(
            padding: const EdgeInsets.fromLTRB(10, 7, 10, 8),
            decoration: const BoxDecoration(
              color: _termBarBg,
              border: Border(top: BorderSide(color: _termBorder, width: 1)),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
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
                        onPressed: () => unawaited(_sendRaw('\x1b[A')),
                      ),
                      const SizedBox(width: 5),
                      _QuickKeyChip(
                        label: '↓',
                        onPressed: () => unawaited(_sendRaw('\x1b[B')),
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
