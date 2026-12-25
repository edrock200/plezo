import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/screens/video_player_screen.dart';

void main() {
  test('a PiP window is closed when the app is stopped, expanded otherwise (Silo Android #1546)', () {
    expect(pipWindowWasClosed(AppLifecycleState.paused), isTrue);
    expect(pipWindowWasClosed(AppLifecycleState.hidden), isTrue);
    expect(pipWindowWasClosed(AppLifecycleState.inactive), isFalse);
    expect(pipWindowWasClosed(AppLifecycleState.resumed), isFalse);
    expect(pipWindowWasClosed(null), isFalse);
  });
}
