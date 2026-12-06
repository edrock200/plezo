import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// One native player of the IPTV multiview, drawing into the Flutter texture [textureId].
class MultiviewTileHandle {
  const MultiviewTileHandle({required this.id, required this.textureId});
  final int id;
  final int textureId;
}

enum MultiviewTileEventKind { buffering, playing, ended, error, size }

class MultiviewTileEvent {
  const MultiviewTileEvent(this.id, this.kind, {this.width, this.height, this.code});
  final int id;
  final MultiviewTileEventKind kind;
  final int? width;
  final int? height;

  /// The player's error code name (never a message: those can quote the stream address).
  final String? code;
}

/// The players behind the multiview tiles. The main video player owns one native surface, so
/// the multiview runs its own small players, one per tile, each drawing into a Flutter texture.
abstract class MultiviewBackend {
  /// Android (phone, tablet, TV) only for now: Apple, Windows and Linux have no texture players.
  static bool get isSupported => !kIsWeb && Platform.isAndroid;

  Stream<MultiviewTileEvent> get events;
  Future<MultiviewTileHandle> create({required int maxWidth, required int maxHeight});
  Future<void> open(int id, String url, Map<String, String> headers);
  Future<void> stop(int id);
  Future<void> setVolume(int id, double volume);
  Future<void> setMaxVideoSize(int id, int width, int height);
  Future<void> dispose(int id);
  Future<void> disposeAll();
}

class NativeMultiviewBackend implements MultiviewBackend {
  NativeMultiviewBackend();

  static const _methods = MethodChannel('com.plezy/multiview');
  static const _eventChannel = EventChannel('com.plezy/multiview/events');

  late final Stream<MultiviewTileEvent> _events = _eventChannel
      .receiveBroadcastStream()
      .map(_parse)
      .where((e) => e != null)
      .cast<MultiviewTileEvent>();

  static MultiviewTileEvent? _parse(dynamic raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final state = raw['state'];
    if (id is! int || state is! String) return null;
    final kind = MultiviewTileEventKind.values.where((k) => k.name == state).firstOrNull;
    if (kind == null) return null;
    return MultiviewTileEvent(
      id,
      kind,
      width: raw['width'] as int?,
      height: raw['height'] as int?,
      code: raw['code'] as String?,
    );
  }

  @override
  Stream<MultiviewTileEvent> get events => _events;

  @override
  Future<MultiviewTileHandle> create({required int maxWidth, required int maxHeight}) async {
    final result = await _methods.invokeMapMethod<String, dynamic>('create', {
      'maxWidth': maxWidth,
      'maxHeight': maxHeight,
    });
    return MultiviewTileHandle(id: result!['id'] as int, textureId: result['textureId'] as int);
  }

  @override
  Future<void> open(int id, String url, Map<String, String> headers) =>
      _methods.invokeMethod('open', {'id': id, 'url': url, 'headers': headers});

  @override
  Future<void> stop(int id) => _methods.invokeMethod('stop', {'id': id});

  @override
  Future<void> setVolume(int id, double volume) => _methods.invokeMethod('setVolume', {'id': id, 'volume': volume});

  @override
  Future<void> setMaxVideoSize(int id, int width, int height) =>
      _methods.invokeMethod('setMaxVideoSize', {'id': id, 'width': width, 'height': height});

  @override
  Future<void> dispose(int id) => _methods.invokeMethod('dispose', {'id': id});

  @override
  Future<void> disposeAll() => _methods.invokeMethod('disposeAll');
}
