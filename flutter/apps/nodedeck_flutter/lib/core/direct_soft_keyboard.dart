import 'package:flutter/services.dart';

/// Headless soft-keyboard bridge implementing [TextInputClient] directly so
/// mobile/tablet users (iPadOS, iOS, Android) can stream every keystroke,
/// Backspace, Tab completion, Enter, and IME commit straight into Remote
/// Desktop or Terminal sessions — with **no** obstructing `TextField` box or
/// "Send" button.
///
/// Uses a single zero-width space sentinel (`\u200B`) inside the platform text
/// input buffer so Backspace always triggers a detectable deletion even when
/// no local text is displayed.
class DirectSoftKeyboardController with TextInputClient {
  DirectSoftKeyboardController({
    required this.onText,
    required this.onBackspace,
    required this.onEnter,
    this.onClosed,
  });

  /// Sentinel character kept in the platform buffer so Backspace is detectable.
  static const String sentinel = '\u200B';
  static const TextEditingValue sentinelValue = TextEditingValue(
    text: sentinel,
    selection: TextSelection.collapsed(offset: 1),
  );

  final void Function(String text) onText;
  final VoidCallback onBackspace;
  final VoidCallback onEnter;
  final VoidCallback? onClosed;

  TextInputConnection? _connection;
  TextEditingValue _currentValue = sentinelValue;

  bool get isOpen => _connection != null && _connection!.attached;

  /// Attaches to the native soft keyboard and shows it without rendering any
  /// visible text box.
  void open({Brightness keyboardAppearance = Brightness.dark}) {
    if (isOpen) {
      _connection!.show();
      return;
    }
    final conn = TextInput.attach(
      this,
      TextInputConfiguration(
        inputType: TextInputType.text,
        autocorrect: false,
        enableSuggestions: false,
        smartDashesType: SmartDashesType.disabled,
        smartQuotesType: SmartQuotesType.disabled,
        inputAction: TextInputAction.send,
        keyboardAppearance: keyboardAppearance,
      ),
    );
    _connection = conn;
    _currentValue = sentinelValue;
    conn.setEditingState(sentinelValue);
    conn.show();
  }

  /// Detaches and hides the native soft keyboard.
  void close({bool notify = false}) {
    final conn = _connection;
    _connection = null;
    _currentValue = sentinelValue;
    if (conn != null && conn.attached) {
      conn.close();
    }
    if (notify) {
      onClosed?.call();
    }
  }

  void dispose() => close(notify: false);

  void _resetSentinel() {
    _currentValue = sentinelValue;
    final conn = _connection;
    if (conn != null && conn.attached) {
      conn.setEditingState(sentinelValue);
    }
  }

  @override
  TextEditingValue? get currentTextEditingValue => _currentValue;

  @override
  AutofillScope? get currentAutofillScope => null;

  @override
  void updateEditingValue(TextEditingValue value) {
    // Let iOS/iPadOS/Android IME candidate bar finish composing CJK/Japanese
    // before forwarding committed text to the remote host or PTY.
    if (value.composing.isValid && !value.composing.isCollapsed) {
      _currentValue = value;
      return;
    }

    if (value.text.isEmpty) {
      onBackspace();
      _resetSentinel();
      return;
    }

    final committed = value.text.replaceAll(sentinel, '');
    if (committed.isNotEmpty) {
      final normalized = committed.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
      final parts = normalized.split('\n');
      for (var i = 0; i < parts.length; i++) {
        if (parts[i].isNotEmpty) {
          onText(parts[i]);
        }
        if (i < parts.length - 1) {
          onEnter();
        }
      }
    }
    _resetSentinel();
  }

  @override
  void performAction(TextInputAction action) {
    final pending = _currentValue.text.replaceAll(sentinel, '');
    if (pending.isNotEmpty) {
      onText(pending);
    }
    onEnter();
    _resetSentinel();
  }

  @override
  void connectionClosed() {
    _connection = null;
    _currentValue = sentinelValue;
    onClosed?.call();
  }

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {}

  @override
  void showAutocorrectionPromptRect(int start, int end) {}

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}

  @override
  void insertTextPlaceholder(Size size) {}

  @override
  void removeTextPlaceholder() {}

  @override
  void showToolbar() {}

  @override
  void didChangeInputControl(
    TextInputControl? oldControl,
    TextInputControl? newControl,
  ) {}

  @override
  void performSelector(String selectorName) {}

  @override
  void insertContent(KeyboardInsertedContent content) {}
}
