import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/models/livetv_channel.dart';
import 'package:plezy/screens/livetv/multiview_screen.dart';
import 'package:plezy/services/iptv/multiview/multiview_backend.dart';
import 'package:plezy/services/iptv/multiview/multiview_controller.dart';

class FakeMultiviewBackend implements MultiviewBackend {
  final _events = StreamController<MultiviewTileEvent>.broadcast(sync: true);
  final Map<int, double> volumes = {};
  final Map<int, String> opened = {};
  final Map<int, ({int w, int h})> maxSizes = {};
  final Set<int> live = {};
  int _next = 1;
  bool failOpen = false;
  bool disposedAll = false;

  void emit(MultiviewTileEvent e) => _events.add(e);

  @override
  Stream<MultiviewTileEvent> get events => _events.stream;

  @override
  Future<MultiviewTileHandle> create({required int maxWidth, required int maxHeight}) async {
    final id = _next++;
    live.add(id);
    maxSizes[id] = (w: maxWidth, h: maxHeight);
    return MultiviewTileHandle(id: id, textureId: 100 + id);
  }

  @override
  Future<void> open(int id, String url, Map<String, String> headers) async {
    if (failOpen) throw PlatformException(code: 'MULTIVIEW');
    opened[id] = url;
  }

  @override
  Future<void> setVolume(int id, double volume) async => volumes[id] = volume;

  @override
  Future<void> setMaxVideoSize(int id, int width, int height) async => maxSizes[id] = (w: width, h: height);

  @override
  Future<void> stop(int id) async {}

  @override
  Future<void> dispose(int id) async {
    live.remove(id);
    volumes.remove(id);
  }

  @override
  Future<void> disposeAll() async {
    disposedAll = true;
    live.clear();
  }
}

LiveTvChannel channel(String key, {String? number}) =>
    LiveTvChannel(key: key, title: 'Channel $key', number: number ?? key, serverId: 'iptv-1');

Future<MultiviewStream?> resolve(LiveTvChannel c) async =>
    (url: 'http://iptv.example/${c.key}.ts', headers: const <String, String>{});

int idOf(FakeMultiviewBackend backend, String key) =>
    backend.opened.entries.firstWhere((e) => e.value.endsWith('/$key.ts')).key;

/// The loading spinners never settle; pump frames instead.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  group('neighbour', () {
    test('two boxes sit side by side', () {
      expect(MultiviewController.neighbour(MultiviewLayout.two, 0, MultiviewDirection.right), 1);
      expect(MultiviewController.neighbour(MultiviewLayout.two, 1, MultiviewDirection.left), 0);
      expect(MultiviewController.neighbour(MultiviewLayout.two, 0, MultiviewDirection.left), isNull);
      expect(MultiviewController.neighbour(MultiviewLayout.two, 0, MultiviewDirection.down), isNull);
    });

    test('four boxes make a 2x2 grid', () {
      expect(MultiviewController.neighbour(MultiviewLayout.four, 0, MultiviewDirection.right), 1);
      expect(MultiviewController.neighbour(MultiviewLayout.four, 0, MultiviewDirection.down), 2);
      expect(MultiviewController.neighbour(MultiviewLayout.four, 3, MultiviewDirection.up), 1);
      expect(MultiviewController.neighbour(MultiviewLayout.four, 3, MultiviewDirection.left), 2);
      expect(MultiviewController.neighbour(MultiviewLayout.four, 1, MultiviewDirection.right), isNull);
      expect(MultiviewController.neighbour(MultiviewLayout.four, 0, MultiviewDirection.up), isNull);
    });
  });

  group('MultiviewController', () {
    late FakeMultiviewBackend backend;

    setUp(() => backend = FakeMultiviewBackend());

    test('leaving the app stops every box, coming back tunes them again', () async {
      final c = MultiviewController(backend: backend, resolve: resolve, initial: [channel('a'), channel('b')]);
      await c.start();
      expect(backend.live, hasLength(2));
      await c.suspend();
      expect(backend.live, isEmpty);
      await c.setChannel(1, channel('c'));
      expect(backend.live, isEmpty, reason: 'nothing starts while hidden');
      backend.opened.clear();
      await c.resume();
      expect(backend.live, hasLength(2));
      expect(backend.opened.values, unorderedEquals(['http://iptv.example/a.ts', 'http://iptv.example/c.ts']));
      expect(backend.volumes[idOf(backend, 'c')], 1);
      await c.close();
    });

    test('only the box with focus plays sound, and the sound follows focus', () async {
      final c = MultiviewController(backend: backend, resolve: resolve, initial: [channel('a'), channel('b')]);
      await c.start();
      final a = idOf(backend, 'a');
      final b = idOf(backend, 'b');
      expect(c.audioIndex, 0);
      expect(backend.volumes[a], 1);
      expect(backend.volumes[b], 0);

      c.focus(1);
      await Future<void>.delayed(Duration.zero);
      expect(c.audioIndex, 1);
      expect(backend.volumes[a], 0);
      expect(backend.volumes[b], 1);

      // An empty box with focus leaves every box silent.
      c.focus(3);
      await Future<void>.delayed(Duration.zero);
      expect(c.audioIndex, isNull);
      expect(backend.volumes.values, everyElement(0));
      await c.close();
    });

    test('choosing a channel puts it in the box and gives that box the sound', () async {
      final c = MultiviewController(backend: backend, resolve: resolve);
      await c.setChannel(2, channel('c'));
      expect(c.focusedIndex, 2);
      expect(c.tile(2).textureId, isNotNull);
      expect(backend.volumes[idOf(backend, 'c')], 1);
      await c.close();
      expect(backend.disposedAll, isTrue);
    });

    test('changing the channel of a box reuses its player', () async {
      final c = MultiviewController(backend: backend, resolve: resolve, initial: [channel('a')]);
      await c.start();
      final id = idOf(backend, 'a');
      await c.setChannel(0, channel('b'));
      expect(backend.opened[id], endsWith('/b.ts'));
      expect(backend.live, {id});
      await c.close();
    });

    test('two boxes stop the third and fourth; four restarts them', () async {
      final c = MultiviewController(
        backend: backend,
        resolve: resolve,
        initial: [channel('a'), channel('b'), channel('c'), channel('d')],
      );
      await c.start();
      expect(backend.live, hasLength(4));
      c.focus(3);
      await c.setLayout(MultiviewLayout.two);
      expect(backend.live, hasLength(2));
      expect(c.focusedIndex, 0);
      expect(c.tiles, hasLength(2));
      expect(backend.maxSizes[idOf(backend, 'a')], (w: 1920, h: 1080));
      await c.setLayout(MultiviewLayout.four);
      expect(backend.live, hasLength(4));
      expect(c.tile(3).channel?.key, 'd');
      await c.close();
    });

    test('a dropped box reconnects with back-off', () async {
      MultiviewController.retryDelays = const [Duration(milliseconds: 1)];
      final c = MultiviewController(backend: backend, resolve: resolve, initial: [channel('a')]);
      await c.start();
      final id = idOf(backend, 'a');
      backend.emit(MultiviewTileEvent(id, MultiviewTileEventKind.playing));
      expect(c.tile(0).status, MultiviewTileStatus.playing);
      backend.opened.clear();
      backend.emit(
        MultiviewTileEvent(id, MultiviewTileEventKind.error, code: 'ERROR_CODE_IO_NETWORK_CONNECTION_FAILED'),
      );
      expect(c.tile(0).status, MultiviewTileStatus.reconnecting);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(backend.opened[id], endsWith('/a.ts'));
      await c.close();
    });

    test('a box that keeps failing gives up and says so', () async {
      MultiviewController.retryDelays = const [Duration(milliseconds: 1)];
      backend.failOpen = true;
      final c = MultiviewController(backend: backend, resolve: resolve, initial: [channel('a')]);
      await c.start();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(c.tile(0).status, MultiviewTileStatus.failed);
      backend.failOpen = false;
      await c.retry(0);
      expect(c.tile(0).status, isNot(MultiviewTileStatus.failed));
      await c.close();
    });

    test('a channel without a stream fails at once', () async {
      final c = MultiviewController(backend: backend, resolve: (_) async => null, initial: [channel('a')]);
      await c.start();
      expect(c.tile(0).status, MultiviewTileStatus.failed);
      await c.close();
    });

    test('the video size sets the box aspect ratio', () async {
      final c = MultiviewController(backend: backend, resolve: resolve, initial: [channel('a')]);
      await c.start();
      backend.emit(MultiviewTileEvent(idOf(backend, 'a'), MultiviewTileEventKind.size, width: 720, height: 576));
      expect(c.tile(0).aspectRatio, closeTo(1.25, 0.001));
      await c.close();
    });
  });

  group('MultiviewScreen', () {
    testWidgets('D-pad moves focus between boxes, the sound follows, Select picks a channel', (tester) async {
      final backend = FakeMultiviewBackend();
      final channels = [channel('1'), channel('2'), channel('3')];
      await tester.pumpWidget(
        MaterialApp(
          home: MultiviewScreen(
            channels: channels,
            initial: [channels[0], channels[1]],
            resolve: resolve,
            backend: backend,
          ),
        ),
      );
      await settle(tester);
      expect(find.text('1  Channel 1'), findsOneWidget);
      expect(backend.volumes[idOf(backend, '1')], 1);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await settle(tester);
      expect(backend.volumes[idOf(backend, '1')], 0);
      expect(backend.volumes[idOf(backend, '2')], 1);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await settle(tester);
      expect(find.text('Choose a channel'), findsWidgets);

      // Select on the empty bottom-right box opens the picker; pick channel 3.
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await settle(tester);
      await tester.tap(find.text('Channel 3').last);
      await settle(tester);
      expect(backend.opened.values, contains(endsWith('/3.ts')));
      expect(backend.volumes[idOf(backend, '3')], 1);
      expect(backend.volumes[idOf(backend, '2')], 0);

      await tester.pumpWidget(const SizedBox());
      await settle(tester);
      expect(backend.disposedAll, isTrue);
    });

    testWidgets('the layout button switches between four and two boxes', (tester) async {
      final backend = FakeMultiviewBackend();
      final channels = [channel('1'), channel('2'), channel('3')];
      await tester.pumpWidget(
        MaterialApp(
          home: MultiviewScreen(
            channels: channels,
            initial: [channels[0], channels[1], channels[2]],
            resolve: resolve,
            backend: backend,
          ),
        ),
      );
      await settle(tester);
      expect(backend.live, hasLength(3));
      await tester.tap(find.text('2 channels'));
      await settle(tester);
      expect(backend.live, hasLength(2));
      expect(find.text('4 channels'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      await settle(tester);
    });
  });
}
