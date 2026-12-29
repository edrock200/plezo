import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../../models/livetv_channel.dart';
import '../../../utils/app_logger.dart';
import 'multiview_backend.dart';

/// How many channels the multiview shows at once.
enum MultiviewLayout {
  two(2),
  four(4);

  const MultiviewLayout(this.tiles);
  final int tiles;
}

enum MultiviewDirection { up, down, left, right }

enum MultiviewTileStatus { empty, loading, playing, reconnecting, failed }

/// What a tile plays: the stream address and the headers it needs. Never logged.
typedef MultiviewStream = ({String url, Map<String, String> headers});
typedef MultiviewStreamResolver = Future<MultiviewStream?> Function(LiveTvChannel channel);

class MultiviewTile {
  LiveTvChannel? channel;
  MultiviewTileStatus status = MultiviewTileStatus.empty;
  int? textureId;
  int? _backendId;

  /// Display width / height of the video, once known.
  double aspectRatio = 16 / 9;

  int _generation = 0;
  int _failures = 0;
  Timer? _retry;
}

/// The IPTV multiview: two or four live channels at once. The tile with focus is the one whose
/// sound plays; the others play muted. Each tile has its own native player (see
/// [MultiviewBackend]); a tile that drops reconnects on its own with back-off.
class MultiviewController extends ChangeNotifier {
  MultiviewController({
    required this.backend,
    required this.resolve,
    MultiviewLayout startLayout = MultiviewLayout.four,
    List<LiveTvChannel?> initial = const [],
  }) : _layout = startLayout {
    for (var i = 0; i < initial.length && i < maxTiles; i++) {
      _tiles[i].channel = initial[i];
    }
    _events = backend.events.listen(_onEvent);
  }

  static const maxTiles = 4;

  /// Back-off between reconnects of a dropped tile; the last delay repeats.
  @visibleForTesting
  static List<Duration> retryDelays = const [
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 15),
  ];

  /// Tiles that failed this many times in a row stop retrying and say so.
  static const maxFailures = 8;

  final MultiviewBackend backend;
  final MultiviewStreamResolver resolve;
  final List<MultiviewTile> _tiles = List.generate(maxTiles, (_) => MultiviewTile());
  late final StreamSubscription<MultiviewTileEvent> _events;
  MultiviewLayout _layout;
  int _focused = 0;
  bool _closed = false;
  bool _suspended = false;

  MultiviewLayout get layout => _layout;
  List<MultiviewTile> get tiles => List.unmodifiable(_tiles.take(_layout.tiles));
  MultiviewTile tile(int index) => _tiles[index];

  /// The tile with focus; its sound is the one that plays.
  int get focusedIndex => _focused;

  /// The tile whose sound plays, or null when the focused tile has no channel.
  int? get audioIndex => _tiles[_focused].channel == null ? null : _focused;

  /// The tile reached from [index] by moving in [direction], or null at an edge.
  /// Two tiles sit side by side; four make a 2×2 grid.
  static int? neighbour(MultiviewLayout layout, int index, MultiviewDirection direction) {
    switch (layout) {
      case MultiviewLayout.two:
        return switch (direction) {
          MultiviewDirection.left => index == 1 ? 0 : null,
          MultiviewDirection.right => index == 0 ? 1 : null,
          _ => null,
        };
      case MultiviewLayout.four:
        final row = index ~/ 2;
        final col = index % 2;
        return switch (direction) {
          MultiviewDirection.left => col == 1 ? index - 1 : null,
          MultiviewDirection.right => col == 0 ? index + 1 : null,
          MultiviewDirection.up => row == 1 ? index - 2 : null,
          MultiviewDirection.down => row == 0 ? index + 2 : null,
        };
    }
  }

  /// The largest picture worth decoding in one tile of [layout] (adaptive streams pick a
  /// variant no bigger; four full-HD decodes overload many TV boxes).
  static ({int width, int height}) maxVideoSize(MultiviewLayout layout) => switch (layout) {
    MultiviewLayout.two => (width: 1920, height: 1080),
    MultiviewLayout.four => (width: 1280, height: 720),
  };

  /// Start every tile that has a channel.
  Future<void> start() async {
    await Future.wait([
      for (var i = 0; i < _layout.tiles; i++)
        if (_tiles[i].channel != null) _play(i),
    ]);
  }

  /// The app left the screen: stop every tile, so nothing sounds unseen and
  /// the provider's connections are free. [resume] tunes them again.
  Future<void> suspend() async {
    if (_suspended || _closed) return;
    _suspended = true;
    appLogger.i('[iptv] multiview stopped while the app is hidden');
    await Future.wait([
      for (final tile in _tiles) _release(tile).then((_) => tile.status = tile.channel == null ? .empty : .loading),
    ]);
    if (!_closed) notifyListeners();
  }

  Future<void> resume() async {
    if (!_suspended || _closed) return;
    _suspended = false;
    for (final tile in _tiles) {
      tile._failures = 0;
    }
    await start();
  }

  /// Move focus (and the sound) to [index].
  void focus(int index) {
    if (index < 0 || index >= _layout.tiles || index == _focused) return;
    _focused = index;
    _applyVolumes();
    notifyListeners();
  }

  /// Put [channel] in tile [index] (it takes focus and the sound).
  Future<void> setChannel(int index, LiveTvChannel channel) async {
    if (index < 0 || index >= _layout.tiles) return;
    _tiles[index].channel = channel;
    _tiles[index]._failures = 0;
    _focused = index;
    notifyListeners();
    await _play(index);
  }

  /// Empty tile [index].
  Future<void> clear(int index) async {
    final tile = _tiles[index];
    tile.channel = null;
    await _release(tile);
    tile.status = MultiviewTileStatus.empty;
    notifyListeners();
  }

  /// Switch between two and four tiles. Going to two keeps the first two channels and stops
  /// the others; going back to four restarts the channels still assigned to tiles 3 and 4.
  Future<void> setLayout(MultiviewLayout layout) async {
    if (layout == _layout) return;
    final previous = _layout;
    _layout = layout;
    if (_focused >= layout.tiles) _focused = 0;
    final size = maxVideoSize(layout);
    final work = <Future<void>>[];
    for (var i = 0; i < maxTiles; i++) {
      final tile = _tiles[i];
      if (i >= layout.tiles) {
        work.add(_release(tile).then((_) => tile.status = tile.channel == null ? .empty : .loading));
      } else if (i >= previous.tiles) {
        if (tile.channel != null) work.add(_play(i));
      } else if (tile._backendId case final id?) {
        work.add(backend.setMaxVideoSize(id, size.width, size.height).catchError((_) {}));
      }
    }
    _applyVolumes();
    notifyListeners();
    await Future.wait(work);
    notifyListeners();
  }

  Future<void> _play(int index) async {
    final tile = _tiles[index];
    final channel = tile.channel;
    if (channel == null || _closed || _suspended) return;
    tile._retry?.cancel();
    final generation = ++tile._generation;
    tile.status = tile._failures > 0 ? MultiviewTileStatus.reconnecting : MultiviewTileStatus.loading;
    notifyListeners();
    try {
      final stream = await resolve(channel);
      if (!_current(tile, generation)) return;
      if (stream == null) {
        appLogger.w('[iptv] multiview tile ${index + 1}: channel has no stream');
        tile.status = MultiviewTileStatus.failed;
        notifyListeners();
        return;
      }
      var id = tile._backendId;
      if (id == null) {
        final size = maxVideoSize(_layout);
        final handle = await backend.create(maxWidth: size.width, maxHeight: size.height);
        if (!_current(tile, generation) || index >= _layout.tiles) {
          await backend.dispose(handle.id).catchError((_) {});
          return;
        }
        id = handle.id;
        tile._backendId = id;
        tile.textureId = handle.textureId;
      }
      await backend.setVolume(id, index == audioIndex ? 1 : 0);
      await backend.open(id, stream.url, stream.headers);
      appLogger.i('[iptv] multiview tile ${index + 1} of ${_layout.tiles} tuned');
    } catch (e) {
      if (!_current(tile, generation)) return;
      appLogger.w('[iptv] multiview tile ${index + 1} not started (${e.runtimeType})');
      _scheduleRetry(index);
    }
    notifyListeners();
  }

  bool _current(MultiviewTile tile, int generation) => !_closed && tile._generation == generation;

  void _scheduleRetry(int index) {
    final tile = _tiles[index];
    tile._failures++;
    if (tile._failures >= maxFailures) {
      tile.status = MultiviewTileStatus.failed;
      appLogger.w('[iptv] multiview tile ${index + 1} gave up after ${tile._failures} attempts');
      notifyListeners();
      return;
    }
    tile.status = MultiviewTileStatus.reconnecting;
    final delay = retryDelays[(tile._failures - 1).clamp(0, retryDelays.length - 1)];
    tile._retry?.cancel();
    tile._retry = Timer(delay, () {
      if (index < _layout.tiles) unawaited(_play(index));
    });
    notifyListeners();
  }

  /// Retry a tile that gave up.
  Future<void> retry(int index) async {
    _tiles[index]._failures = 0;
    await _play(index);
  }

  void _onEvent(MultiviewTileEvent event) {
    final index = _tiles.indexWhere((t) => t._backendId == event.id);
    if (index < 0 || _closed) return;
    final tile = _tiles[index];
    switch (event.kind) {
      case MultiviewTileEventKind.buffering:
        if (tile.status == MultiviewTileStatus.playing) tile.status = MultiviewTileStatus.loading;
      case MultiviewTileEventKind.playing:
        tile.status = MultiviewTileStatus.playing;
        tile._failures = 0;
      case MultiviewTileEventKind.size:
        final w = event.width ?? 0;
        final h = event.height ?? 0;
        if (w > 0 && h > 0) tile.aspectRatio = w / h;
      case MultiviewTileEventKind.ended:
      case MultiviewTileEventKind.error:
        // A live stream that ends has dropped.
        appLogger.w('[iptv] multiview tile ${index + 1} dropped ${event.code ?? event.kind.name}');
        tile._generation++;
        _scheduleRetry(index);
        return;
    }
    notifyListeners();
  }

  void _applyVolumes() {
    final audio = audioIndex;
    for (var i = 0; i < maxTiles; i++) {
      final id = _tiles[i]._backendId;
      if (id != null) unawaited(backend.setVolume(id, i == audio ? 1 : 0).catchError((_) {}));
    }
  }

  Future<void> _release(MultiviewTile tile) async {
    tile._generation++;
    tile._retry?.cancel();
    final id = tile._backendId;
    tile._backendId = null;
    tile.textureId = null;
    tile.aspectRatio = 16 / 9;
    if (id != null) await backend.dispose(id).catchError((_) {});
  }

  /// An answer that lands after the screen closed has nobody to tell.
  @override
  void notifyListeners() {
    if (!_closed) super.notifyListeners();
  }

  /// Stop every tile and release the players.
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    unawaited(_events.cancel());
    for (final tile in _tiles) {
      tile._retry?.cancel();
      tile._generation++;
      tile._backendId = null;
      tile.textureId = null;
    }
    await backend.disposeAll().catchError((_) {});
  }

  @override
  void dispose() {
    unawaited(close());
    super.dispose();
  }
}
