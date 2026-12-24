import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/media/media_backend.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/utils/card_play_key.dart';

import '../test_helpers/media_items.dart';

void main() {
  late MediaItem? focused;
  late List<MediaItem> played;

  MediaItem item(MediaKind kind) => testMediaItem(id: 'i', backend: MediaBackend.silo, kind: kind, title: 'T');

  Future<void> pump(WidgetTester tester) async {
    played = [];
    final playKey = CardPlayKey(play: (i) => played.add(i));
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Focus(
            autofocus: true,
            onKeyEvent: (_, event) => playKey.handle(context, event, focused),
            child: const SizedBox(),
          ),
        ),
      ),
    );
    await tester.pump();
  }

  for (final key in [LogicalKeyboardKey.mediaPlay, LogicalKeyboardKey.mediaPlayPause]) {
    testWidgets('${key.keyLabel} plays the focused title once, on release', (tester) async {
      focused = item(MediaKind.movie);
      await pump(tester);
      expect(await tester.sendKeyDownEvent(key), isTrue);
      expect(await tester.sendKeyRepeatEvent(key), isTrue);
      expect(played, isEmpty);
      expect(await tester.sendKeyUpEvent(key), isTrue);
      expect(played, hasLength(1));
    });
  }

  testWidgets('other cards and keys keep their own behaviour', (tester) async {
    focused = item(MediaKind.show);
    await pump(tester);
    expect(await tester.sendKeyEvent(LogicalKeyboardKey.mediaPlay), isFalse);
    focused = null;
    expect(await tester.sendKeyEvent(LogicalKeyboardKey.mediaPlay), isFalse);
    focused = item(MediaKind.episode);
    expect(await tester.sendKeyEvent(LogicalKeyboardKey.mediaPause), isFalse);
    expect(played, isEmpty);
  });

  testWidgets('a press that began before the card had focus is ignored', (tester) async {
    focused = null;
    await pump(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.mediaPlay);
    focused = item(MediaKind.movie);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.mediaPlay);
    expect(played, isEmpty);
  });
}
