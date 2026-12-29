import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/focus/input_mode_tracker.dart';
import 'package:plezy/screens/livetv/live_tv_group_bar.dart';
import 'package:plezy/theme/mono_theme.dart';

void main() {
  testWidgets('Up reaches a selected group that is far out of view', (tester) async {
    final groups = [for (var i = 0; i < 80; i++) i.isEven ? 'G$i' : 'A much longer group name $i'];
    for (final selected in ['G2', 'G44', groups.last]) {
      final key = GlobalKey<LiveTvGroupBarState>();
      await tester.pumpWidget(
        MaterialApp(
          theme: monoTheme(MonoPalette.dark),
          home: InputModeTracker(
            child: Scaffold(
              body: LiveTvGroupBar(key: key, groups: groups, selected: selected, onSelected: (_) {}),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      key.currentState!.focusSelected();
      await tester.pumpAndSettle();
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'live_tv_group_${groups.indexOf(selected) + 1}');
      expect(find.text(selected).hitTestable(), findsOneWidget);
    }
  });
}
