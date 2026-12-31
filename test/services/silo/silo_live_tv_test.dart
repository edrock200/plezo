import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plezy/connection/connection.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/live_tv_support.dart';
import 'package:plezy/models/livetv_channel.dart';
import 'package:plezy/services/playback_initialization_types.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/services/silo/silo_api.dart';
import 'package:plezy/services/silo/silo_api_cache.dart';
import 'package:plezy/services/silo/silo_client.dart';

const _headers = SiloDeviceHeaders(
  deviceId: 'dev-1',
  deviceName: 'Test',
  platform: 'linux',
  clientFamily: 'desktop',
  clientVersion: '1.0',
);

SiloConnection _connection() => SiloConnection(
  id: 'srv-1/1/p-owner',
  baseUrl: 'https://silo.example.com',
  serverName: 'Home Silo',
  serverId: 'srv-1',
  userId: '1',
  userName: 'laura',
  accessToken: 'acc-1',
  refreshToken: 'ref-1',
  deviceId: 'dev-1',
  profileId: 'p-owner',
  profileName: 'Laura',
  createdAt: DateTime(2026),
);

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

http.Response _problem(int status, String code, {String? detail}) => http.Response(
  jsonEncode({
    'type': 'https://siloserver.org/docs/api/v2/problems/$code',
    'title': code,
    'status': status,
    'detail': ?detail,
  }),
  status,
  headers: {'content-type': 'application/problem+json'},
);

Map<String, Object?> _channel(String id, {bool favorite = false}) => {
  'id': id,
  'number': id.substring(3),
  'name': 'Channel $id',
  'mode': 'live',
  'group': 'News',
  'logo_url': '/api/v2/tv/channel-logos/$id/d?exp=1&sig=2',
  'favorite': favorite,
};

Map<String, Object?> _page({String? next}) => {'has_more': next != null, 'next_cursor': ?next};

Map<String, Object?> _session(String state, {String id = 's-1', Map<String, Object?> more = const {}}) => {
  'id': id,
  'channel_id': 'ch-1',
  'state': state,
  'heartbeat_interval_seconds': 15,
  if (state != 'ended') 'master_url': '/api/v2/tv/live/s/grant-$id/master.m3u8',
  ...more,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  late List<http.Request> requests;
  late Map<String, http.Response Function(http.Request request)> routes;

  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    PlexApiCache.initialize(db);
    SiloApiCache.initialize(db);
    requests = [];
    routes = {
      'GET /tv/capabilities': (_) => _json({
        'state': 'available',
        'allowed': true,
        'supported_modes': ['scheduled', 'live'],
        'live_hevc': true,
        'live_quick_start': true,
      }),
      'GET /playback/capabilities': (_) => _json({
        'state': 'available',
        'allowed': true,
        'installation_id': 'inst-1',
        'protocol_versions': [3],
        'features': ['playback_plan_v3', 'sequenced_progress_v1', 'idempotent_stop_v1'],
        'limits': <String, Object?>{},
      }),
      'POST /tv/channels/ch-1/tune': (_) =>
          _json({'status': 'session_required', 'mode': 'live', 'server_time': '2026-01-02T18:04:05Z'}),
    };
  });
  tearDown(() => db.close());

  SiloClient client() => SiloClient.forTesting(
    _connection(),
    headers: _headers,
    httpClient: MockClient((request) async {
      requests.add(request);
      final path = Uri.decodeComponent(request.url.path).replaceFirst('/api/v2', '');
      return routes['${request.method} $path']?.call(request) ?? _problem(404, 'not_found');
    }),
  );
  Iterable<http.Request> sent(String method, String path) =>
      requests.where((r) => r.method == method && r.url.path == '/api/v2$path');
  Map<String, dynamic> bodyOf(http.Request r) => jsonDecode(r.body) as Map<String, dynamic>;

  test('Live TV shows only while the server has it on and the profile may use it', () async {
    expect(await client().liveTv.isAvailable(), isTrue);
    routes['GET /tv/capabilities'] = (_) => _json({'state': 'available', 'allowed': false});
    expect(await client().liveTv.isAvailable(), isFalse);
    routes['GET /tv/capabilities'] = (_) => _json({'state': 'disabled', 'allowed': true});
    expect(await client().liveTv.isAvailable(), isFalse);
    routes.remove('GET /tv/capabilities');
    expect(await client().liveTv.isAvailable(), isFalse);
    routes['GET /tv/capabilities'] = (_) => _problem(503, 'dependency_unavailable');
    await expectLater(client().liveTv.isAvailable(), throwsA(anything));
  });

  test('channels page through the cursor, and start over when the lineup changed', () async {
    var stale = true;
    routes['GET /tv/channels'] = (r) {
      if (r.url.queryParameters['cursor'] == null) {
        return _json({
          'items': [_channel('ch-1')],
          'page': _page(next: 'c2'),
        });
      }
      if (stale) {
        stale = false;
        return _problem(400, 'invalid_cursor');
      }
      return _json({
        'items': [_channel('ch-2')],
        'page': _page(),
      });
    };
    final channels = await client().liveTv.fetchChannels();
    expect(channels.map((c) => c.key), ['ch-1', 'ch-2']);
    expect(channels.first.group, 'News');
    expect(channels.first.number, '1');
    expect(channels.first.thumb, startsWith('https://silo.example.com/api/v2/tv/channel-logos/ch-1/d?'));
  });

  test('the guide maps programmes, blocks and gaps, and fills rows past its pages', () async {
    Map<String, Object?> row(String id) => {
      'channel': _channel(id),
      'cells': [
        {
          'status': 'program',
          'program': {
            'id': 'p-$id',
            'title': 'The Long Voyage',
            'subtitle': 'Harbour',
            'season_number': 2,
            'episode_number': 5,
            'start_at': '2026-01-02T18:00:00.000Z',
            'end_at': '2026-01-02T19:00:00.000Z',
            'media_item_id': 'episode:x',
          },
        },
        {
          'status': 'block',
          'block': {'start_at': '2026-01-02T19:00:00.000Z', 'end_at': '2026-01-02T19:30:00.000Z', 'program_count': 12},
        },
        {'status': 'unavailable', 'reason': 'no_program'},
        {
          'status': 'program',
          'program': {'id': 'none', 'title': 'Channel 1', 'listing': 'none'},
        },
      ],
    };
    routes['GET /tv/channels'] = (_) => _json({
      'items': [_channel('ch-1'), _channel('ch-2')],
      'page': _page(),
    });
    routes['GET /tv/guide'] = (r) => _json({
      'items': [row(r.url.queryParameters['channel_id'] ?? 'ch-1')],
      'page': _page(),
      'summaries': {
        'episode:x': {'overview': 'At sea.', 'backdrop_url': '/art/b.webp'},
      },
    });
    final live = client().liveTv;
    await live.fetchChannels();
    final from = DateTime.utc(2026, 1, 2, 18);
    final to = DateTime.utc(2026, 1, 2, 23);
    final programs = await live.fetchSchedule(from: from, to: to);
    expect(programs.map((p) => p.title), ['Harbour', '12 short programs']);
    expect(programs.first.grandparentTitle, 'The Long Voyage');
    expect(programs.first.summary, 'At sea.');
    expect(programs.first.thumb, 'https://silo.example.com/art/b.webp');
    expect(sent('GET', '/tv/guide').single.url.queryParameters, containsPair('include', 'summary'));

    final onDemand = live as LiveTvGuideOnDemand;
    var filled = 0;
    onDemand.guideFilled.addListener(() => filled++);
    onDemand.channelsShown(['ch-1', 'ch-2'], from: from, to: to);
    await pumpEventQueue();
    expect(filled, 1);
    expect(sent('GET', '/tv/guide'), hasLength(2));
    expect(sent('GET', '/tv/guide').last.url.queryParameters['channel_id'], 'ch-2');
    final again = await live.fetchSchedule(from: from, to: to);
    expect({for (final p in again) p.channelIdentifier}, {'ch-1', 'ch-2'});
    expect(sent('GET', '/tv/guide'), hasLength(2));
  });

  test('a live channel waits until it is ready, replaces the last one and stops on the server', () async {
    var reads = 0;
    routes['POST /tv/channels/ch-1/session'] = (_) => _json(_session('starting'), 201);
    routes['GET /tv/sessions/s-1'] = (_) => _json(_session(++reads < 2 ? 'starting' : 'ready'));
    routes['POST /tv/sessions/s-1/heartbeat'] = (_) => _json(_session('ready'));
    routes['DELETE /tv/sessions/s-1'] = (_) => http.Response('', 204);
    final live = client().liveTv;
    await live.isAvailable();
    final session = (await live.startPlayback('ch-1'))!;
    expect(await session.streamUrlAt(), 'https://silo.example.com/api/v2/tv/live/s/grant-s-1/master.m3u8');
    expect(session, isNot(isA<LiveTvFileStream>()));
    final start = bodyOf(sent('POST', '/tv/channels/ch-1/session').single);
    expect(start['installation_id'], 'inst-1');
    expect(start.containsKey('replace_session_id'), isFalse);
    expect(sent('GET', '/tv/sessions/s-1').first.url.queryParameters, {'wait_seconds': '10'});

    await session.reportTimeline(state: 'paused', positionMs: 0, durationMs: 0);
    expect(bodyOf(sent('POST', '/tv/sessions/s-1/heartbeat').single), {'is_paused': true});

    routes['POST /tv/channels/ch-1/session'] = (_) => _json(_session('ready', id: 's-2'), 201);
    routes['DELETE /tv/sessions/s-2'] = (_) => http.Response('', 204);
    final next = (await live.startPlayback('ch-1'))!;
    expect(bodyOf(sent('POST', '/tv/channels/ch-1/session').last)['replace_session_id'], 's-1');
    await session.reportTimeline(state: 'stopped', positionMs: 0, durationMs: 0);
    await next.discard();
    expect(sent('DELETE', '/tv/sessions/s-1'), hasLength(1));
    expect(sent('DELETE', '/tv/sessions/s-2'), hasLength(1));
    expect(await (live as LiveTvChannelGroups).fetchRecentChannelKeys(), ['ch-1']);
  });

  test('a running session is opened again; one an administrator stopped is not started anew', () async {
    routes['POST /tv/channels/ch-1/session'] = (_) => _json(_session('ready'), 201);
    routes['GET /tv/sessions/s-1'] = (_) => _json(_session('ready'));
    routes['DELETE /tv/sessions/s-1'] = (_) => http.Response('', 204);
    final session = (await client().liveTv.startPlayback('ch-1'))!;
    expect(await session.recover(directStream: true, directStreamAudio: true), same(session));
    routes['GET /tv/sessions/s-1'] = (_) => _json(_session('ended', more: {'end_reason': 'stopped_by_admin'}));
    await expectLater(
      session.recover(directStream: true, directStreamAudio: true),
      throwsA(isA<PlaybackException>().having((e) => e.message, 'message', contains('administrator'))),
    );
    expect(sent('POST', '/tv/channels/ch-1/session'), hasLength(1));
    routes['GET /tv/sessions/s-1'] = (_) => _json(_session('ended', more: {'end_reason': 'expired'}));
    routes['POST /tv/channels/ch-1/session'] = (_) => _json(_session('ready', id: 's-3'), 201);
    routes['DELETE /tv/sessions/s-3'] = (_) => http.Response('', 204);
    final anew = await session.recover(directStream: true, directStreamAudio: true);
    expect(anew, isNot(same(session)));
    await anew!.discard();
  });

  test('a refused start says why, also when it comes late', () async {
    routes['POST /tv/channels/ch-1/session'] = (_) => _json({
      'type': 'https://siloserver.org/docs/api/v2/problems/tv_stream_limit_reached',
      'status': 409,
      'errors': [
        {'code': 'account'},
      ],
    }, 409);
    await expectLater(
      client().liveTv.startPlayback('ch-1'),
      throwsA(isA<PlaybackException>().having((e) => e.message, 'message', contains('No live stream is free'))),
    );
    routes['POST /tv/channels/ch-1/session'] = (_) => _json(
      _session(
        'ended',
        more: {
          'refusal': {'type': 'tv_stream_limit_reached', 'code': 'conversion_off'},
        },
      ),
      201,
    );
    routes['DELETE /tv/sessions/s-1'] = (_) => http.Response('', 204);
    await expectLater(
      client().liveTv.startPlayback('ch-1'),
      throwsA(isA<PlaybackException>().having((e) => e.message, 'message', contains('converted'))),
    );
  });

  test('a scheduled channel plays its file from where the channel is, leaving no progress', () async {
    routes['POST /tv/channels/ch-1/tune'] = (_) => _json({
      'status': 'on_air',
      'mode': 'scheduled',
      'server_time': '2026-01-02T18:04:05Z',
      'slot_end_at': '2026-01-02T19:00:00Z',
      'file_id': '4217',
      'start_position_seconds': 2045,
      'program': {'id': 'p-1', 'start_at': '2026-01-02T17:30:00Z', 'end_at': '2026-01-02T19:00:00Z'},
    });
    routes['POST /playback/start'] = (_) => _json({
      'outcome': 'playable',
      'session_id': 'play-1',
      'playback_plan': {
        'delivery': 'server_remux_hls',
        'stream': {'url': '/api/v2/stream/play-1/master.m3u8?st=x'},
        'timeline': {'source_start_seconds': 2040, 'timeline_offset_seconds': 2036},
      },
    });
    routes['POST /playback/play-1/progress'] = (_) => _json({});
    routes['DELETE /playback/play-1'] = (_) => _json({});
    final session = (await client().liveTv.startPlayback('ch-1'))!;
    expect((session as LiveTvFileStream).startPosition, const Duration(seconds: 4));
    expect(session, isA<LiveTvRetunesAtEnd>());
    expect(session.program.durationMs, 90 * 60 * 1000);
    final start = bodyOf(sent('POST', '/playback/start').single);
    expect(start['origin'], 'tv');
    expect(start['progress_persistence'], 'client');
    expect(start['file_id'], '4217');
    expect(start['start_position'], closeTo(2045, 2));
    await session.reportTimeline(state: 'playing', positionMs: 10000, durationMs: 0);
    expect(bodyOf(sent('POST', '/playback/play-1/progress').single)['position'], 2050.0);
    await session.discard();
    expect(sent('DELETE', '/playback/play-1'), hasLength(1));
  });

  test('a channel with nothing on says so', () async {
    routes['POST /tv/channels/ch-1/tune'] = (_) => _json({'status': 'unavailable', 'retry_after_seconds': 300});
    await expectLater(
      client().liveTv.startPlayback('ch-1'),
      throwsA(isA<PlaybackException>().having((e) => e.message, 'message', contains('Nothing is on'))),
    );
  });

  test('favourites are the ones on the server', () async {
    routes['GET /tv/channels'] = (r) => _json({
      'items': [_channel('ch-1', favorite: true)],
      'page': _page(),
    });
    routes['PUT /tv/favorites/ch-2'] = (_) => http.Response('', 204);
    routes['DELETE /tv/favorites/ch-1'] = (_) => http.Response('', 204);
    final live = client().liveTv;
    final favorites = await live.fetchFavoriteChannels();
    expect(sent('GET', '/tv/channels').single.url.queryParameters['favorites_only'], 'true');
    final other = FavoriteChannel(source: favorites.single.source, id: 'ch-2', title: 'Two');
    await live.setFavoriteChannels([other]);
    expect(sent('PUT', '/tv/favorites/ch-2'), hasLength(1));
    expect(sent('DELETE', '/tv/favorites/ch-1'), hasLength(1));
  });
}
