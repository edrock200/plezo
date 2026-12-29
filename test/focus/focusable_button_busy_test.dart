import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/focus/focusable_button.dart';
import 'package:plezy/focus/input_mode_tracker.dart';

void main() {
  testWidgets('a button busy with its own action keeps the focus only when asked to', (tester) async {
    for (final keep in [true, false]) {
      final node = FocusNode();
      addTearDown(node.dispose);
      Future<void> pump({required bool busy}) => tester.pumpWidget(
        MaterialApp(
          home: InputModeTracker(
            child: FocusableButton(
              focusNode: node,
              keepFocusWhileBusy: keep,
              onPressed: busy ? null : () {},
              child: const Text('Load more'),
            ),
          ),
        ),
      );
      await pump(busy: false);
      node.requestFocus();
      await tester.pumpAndSettle();
      await pump(busy: true);
      await tester.pumpAndSettle();
      expect(node.hasPrimaryFocus, keep);
    }
  });
}
