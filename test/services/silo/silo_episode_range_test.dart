import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plezy/connection/connection.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/i18n/strings.g.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_item_labels.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/services/silo/silo_api.dart';
import 'package:plezy/services/silo/silo_api_cache.dart';
import 'package:plezy/services/silo/silo_client.dart';
import 'package:plezy/services/silo/silo_episode_range.dart';
import 'package:plezy/services/silo/silo_mappers.dart';
import 'package:plezy/utils/formatters.dart';
import 'package:plezy/widgets/silo_episode_parts.dart';

/// Silo Android #1098 / Silo's Roku app #114: a file holding several
/// consecutive episodes (S01E04-E05) is one row for its first episode.
final _ctx = SiloMappingContext(serverId: 'srv-1', serverName: 'Home Silo', resolveUrl: (url) => url);

Map<String, dynamic> _row({
  Object? end = 5,
  Object? spanned = const [
    {'content_id': 'episode:e5', 'episode_number': 5, 'title': 'The Return', 'overview': 'Part two.'},
  ],
  String overview = 'Part one.',
}) => {
  'content_id': 'episode:e4',
  'type': 'episode',
  'title': 'The Journey',
  'series_id': 'series:s',
  'series_title': 'Show',
  'season_number': 1,
  'episode_number': 4,
  'overview': overview,
  'episode_number_end': ?end,
  'spanned_episodes': ?spanned,
};

const _headers = SiloDeviceHeaders(
  deviceId: 'dev-1',
  deviceName: 'Test',
  platform: 'linux',
  clientFamily: 'desktop',
  clientVersion: '1.0',
);

http.Response _json(Object body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => LocaleSettings.setLocaleSync(AppLocale.en));

  group('parsing', () {
    test('a row with an end and spanned episodes is a range', () {
      final range = SiloEpisodeRange.fromJson(_row())!;
      expect(range.start, 4);
      expect(range.end, 5);
      expect(range.count, 2);
      expect(range.parts.map((p) => p.number), [4, 5]);
      expect(range.parts.first.title, 'The Journey');
      expect(range.parts.last.contentId, 'episode:e5');
      expect(range.descriptionsDiffer, isTrue);
    });

    test('a range needs both fields, an end past the start and a spanned episode', () {
      expect(SiloEpisodeRange.fromJson(_row(end: null)), isNull);
      expect(SiloEpisodeRange.fromJson(_row(spanned: null)), isNull);
      expect(SiloEpisodeRange.fromJson(_row(spanned: const [])), isNull);
      expect(SiloEpisodeRange.fromJson(_row(end: 4)), isNull);
      expect(SiloEpisodeRange.fromJson(_row(end: 3)), isNull);
      expect(
        SiloEpisodeRange.fromJson(
          _row(
            spanned: const [
              {'title': 'no number'},
            ],
          ),
        ),
        isNull,
      );
    });

    test('identical descriptions show one text', () {
      final range = SiloEpisodeRange.fromJson(
        _row(
          spanned: const [
            {'episode_number': 5, 'overview': ' Part one. '},
          ],
        ),
      )!;
      expect(range.descriptionsDiffer, isFalse);
    });

    test('only Silo episodes carry a range', () {
      final plex = MediaItem.plex(id: '1', kind: MediaKind.episode, parentIndex: 1, index: 4, raw: _row());
      expect(SiloEpisodeRange.of(plex), isNull);
      final series = SiloMappers.item({..._row(), 'type': 'series', 'content_id': 'series:s'}, _ctx)!;
      expect(SiloEpisodeRange.of(series), isNull);
    });
  });

  group('labels', () {
    test('the code names the range; the title stays the first episode', () {
      final item = SiloMappers.item(_row(), _ctx)!;
      expect(item.title, 'The Journey');
      expect(formatEpisodeLabel(item), 'S1 E4–E5');
      expect(formatQueueItemSubtitle(item), 'Show · S1E4–E5');
      expect(t.discover.playEpisodeRange(season: '1', start: '4', end: '5'), 'S1E4–E5');
      expect(t.discover.episodeRangeCount(n: 2), '2 episodes');
    });

    test('a single episode keeps its code', () {
      final item = SiloMappers.item(_row(end: null), _ctx)!;
      expect(formatEpisodeLabel(item), 'S1 E4');
      expect(formatSeasonEpisodeLabel(1, 4, endEpisode: 4), 'S1 E4');
    });

    test('the range survives the offline item cache round trip', () {
      final item = SiloMappers.item(_row(), _ctx)!;
      final restored = MediaItem.fromJson(jsonDecode(jsonEncode(item.toJson())) as Map<String, dynamic>);
      expect(SiloEpisodeRange.of(restored)?.end, 5);
    });

    test('the sheet text lists every episode', () {
      final text = siloEpisodePartsSheetText(SiloEpisodeRange.fromJson(_row())!);
      expect(text, 'E4 · The Journey\nPart one.\n\nE5 · The Return\nPart two.');
    });
  });

  testWidgets('a tab per episode shows that episode', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: SiloEpisodePartsView(range: SiloEpisodeRange.fromJson(_row())!)),
      ),
    );
    expect(find.text('E4'), findsOneWidget);
    expect(find.text('E5'), findsOneWidget);
    expect(find.text('Part one.'), findsOneWidget);
    expect(find.text('The Return'), findsNothing);
    await tester.tap(find.text('E5'));
    await tester.pump();
    expect(find.text('Part two.'), findsOneWidget);
    expect(find.text('The Return'), findsOneWidget);
  });

  group('client', () {
    setUp(() {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      PlexApiCache.initialize(db);
      SiloApiCache.initialize(db);
    });

    test("an episode's detail read takes its row's range", () async {
      final c = SiloClient.forTesting(
        SiloConnection(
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
        ),
        headers: _headers,
        httpClient: MockClient((request) async {
          final path = Uri.decodeComponent(request.url.path);
          if (path.endsWith('/catalog/series/series:s/seasons/1/episodes')) {
            return _json({
              'items': [_row()..remove('type')],
            });
          }
          if (path.endsWith('/catalog/items/episode:e4')) {
            return _json(_row(end: null, spanned: null));
          }
          if (path.endsWith('/catalog/items/series:s')) {
            return _json({'content_id': 'series:s', 'type': 'series', 'title': 'Show'});
          }
          return _json({}, 404);
        }),
      );
      final episodes = await c.fetchChildren(SiloMappers.syntheticSeasonId('series:s', 1));
      expect(SiloEpisodeRange.of(episodes.single)?.count, 2);
      final detail = await c.fetchItem('episode:e4');
      expect(SiloEpisodeRange.of(detail)?.end, 5);
      expect(formatEpisodeLabel(detail!), 'S1 E4–E5');
    });
  });
}
