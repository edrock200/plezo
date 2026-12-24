import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:provider/provider.dart';

import '../focus/transport_keys.dart';
import '../media/catalog_item_ref.dart';
import '../media/media_item.dart';
import '../media/media_kind.dart';
import '../services/music/music_playback_service.dart';
import 'video_player_navigation.dart';

/// The remote's Play (or Play/Pause) key on a focused movie or episode card
/// plays it, without opening its page first (Silo Android #1442).
///
/// Plays on the key's release: the player listens to the same key, so a press
/// that started it would pause it again. The whole press is consumed; a press
/// that began elsewhere, or on a card that cannot be played, is left alone.
class CardPlayKey {
  CardPlayKey({@visibleForTesting this.play});

  /// Stands in for the player in tests.
  final void Function(MediaItem item)? play;

  LogicalKeyboardKey? _downKey;

  KeyEventResult handle(BuildContext context, KeyEvent event, MediaItem? item, {bool isOffline = false}) {
    final key = event.logicalKey;
    final command = classifyTransportKey(key);
    if (command == null || command == TransportCommand.pause) return KeyEventResult.ignored;
    if (event is KeyDownEvent) {
      _downKey = null;
      if (item == null || !plays(item) || _musicOwnsKeys(context)) return KeyEventResult.ignored;
      _downKey = key;
      return KeyEventResult.handled;
    }
    if (_downKey != key) return KeyEventResult.ignored;
    if (event is KeyUpEvent) {
      _downKey = null;
      if (item != null && plays(item)) {
        if (play case final play?) {
          play(item);
        } else {
          unawaited(navigateToVideoPlayer(context, metadata: item, isOffline: isOffline));
        }
      }
    }
    return KeyEventResult.handled;
  }

  static bool plays(MediaItem item) =>
      !item.isCatalogItem && (item.kind == MediaKind.movie || item.kind == MediaKind.episode);

  /// Music in the mini player keeps the key for itself.
  static bool _musicOwnsKeys(BuildContext context) {
    try {
      return context.read<MusicPlaybackService?>()?.currentTrack != null;
    } on ProviderNotFoundException {
      return false;
    }
  }
}
