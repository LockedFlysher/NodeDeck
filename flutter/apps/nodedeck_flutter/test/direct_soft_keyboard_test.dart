import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nodedeck_flutter/core/direct_soft_keyboard.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('DirectSoftKeyboardController streams text, holds IME composing, detects Backspace, and handles Enter/newlines', () {
    final events = <String>[];
    var closedCount = 0;

    final kb = DirectSoftKeyboardController(
      onText: (t) => events.add('text:$t'),
      onBackspace: () => events.add('bs'),
      onEnter: () => events.add('enter'),
      onClosed: () => closedCount++,
    );

    kb.open();
    expect(kb.isOpen, isTrue);

    // 1. Direct ASCII text streams immediately without waiting for any Send button
    kb.updateEditingValue(
      const TextEditingValue(
        text: '${DirectSoftKeyboardController.sentinel}cd /us',
        selection: TextSelection.collapsed(offset: 7),
      ),
    );
    expect(events, equals(<String>['text:cd /us']));

    // 2. IME composing text (e.g. pinyin) is held until committed
    events.clear();
    kb.updateEditingValue(
      const TextEditingValue(
        text: '${DirectSoftKeyboardController.sentinel}nihao',
        selection: TextSelection.collapsed(offset: 6),
        composing: TextRange(start: 1, end: 6),
      ),
    );
    expect(events, isEmpty);

    // Commit Chinese text
    kb.updateEditingValue(
      const TextEditingValue(
        text: '${DirectSoftKeyboardController.sentinel}你好',
        selection: TextSelection.collapsed(offset: 3),
      ),
    );
    expect(events, equals(<String>['text:你好']));

    // 3. Backspace deletes sentinel -> fires onBackspace immediately
    events.clear();
    kb.updateEditingValue(
      const TextEditingValue(
        text: '',
        selection: TextSelection.collapsed(offset: 0),
      ),
    );
    expect(events, equals(<String>['bs']));

    // 4. Embedded newline splits into text + enter
    events.clear();
    kb.updateEditingValue(
      const TextEditingValue(
        text: '${DirectSoftKeyboardController.sentinel}ls\npwd',
        selection: TextSelection.collapsed(offset: 7),
      ),
    );
    expect(events, equals(<String>['text:ls', 'enter', 'text:pwd']));

    // 5. Soft keyboard Done/Send action emits Enter
    events.clear();
    kb.performAction(TextInputAction.send);
    expect(events, equals(<String>['enter']));

    // 6. Native dismissal triggers onClosed
    kb.connectionClosed();
    expect(kb.isOpen, isFalse);
    expect(closedCount, 1);
  });
}
