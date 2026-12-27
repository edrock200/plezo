import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plezy/connection/connection.dart';
import 'package:plezy/database/app_database.dart';
import 'package:plezy/media/media_backend.dart';
import 'package:plezy/media/media_hub.dart';
import 'package:plezy/media/media_item.dart';
import 'package:plezy/media/media_kind.dart';
import 'package:plezy/media/library_query.dart';
import 'package:plezy/services/plex_api_cache.dart';
import 'package:plezy/services/silo/silo_api.dart';
import 'package:plezy/services/silo/silo_api_cache.dart';
import 'package:plezy/services/silo/silo_client.dart';
import 'package:plezy/services/silo/silo_library_scope.dart';
import 'package:plezy/utils/media_navigation_helper.dart';

/// Library-scoped title pages (Silo's `catalog.scope_versions_to_library`;
/// silo-server #5758, Silo Android 801955b20, Silo's Roku app 1c47941 /
/// bc1f5b9): a title opened inside a library reads its item, seasons and
/// episodes with that `library_id`, and its Version menu and Auto offer only
/// the files those reads listed.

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

Map<String, dynamic> _movie(String id, {List<String> files = const []}) => {
  'content_id': id,
  'type': 'movie',
  'title': id,
  'year': 2020,
  'files': [
    for (final file in files) {'file_id': file, 'resolution': '1080p'},
  ],
};

Map<String, dynamic> _file(String id, String resolution, {bool unreadable = false}) => {
  'file_id': id,
  'resolution': resolution,
  'hdr': false,
  'file_size': 0,
  'bitrate': 0,
  if (unreadable) 'unreadable': true,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    PlexApiCache.initialize(db);
    SiloApiCache.initialize(db);
  });

  group('SiloLibraryScope', () {
    final versions = [_file('1', '2160p'), _file('2', '1080p'), _file('3', '720p')];

    test('narrowVersions keeps the scoped files in watch order', () {
      expect(SiloLibraryScope.narrowVersions(versions, {'3', '2'}).map((v) => v['file_id']), ['2', '3']);
    });

    test('narrowVersions keeps every file without a scope or when none of the scoped files can start', () {
      expect(SiloLibraryScope.narrowVersions(versions, null), same(versions));
      expect(SiloLibraryScope.narrowVersions(versions, const {}), same(versions));
      expect(SiloLibraryScope.narrowVersions(versions, {'9'}), same(versions));
      final unreadable = [_file('1', '2160p'), _file('2', '1080p', unreadable: true)];
      expect(SiloLibraryScope.narrowVersions(unreadable, {'2'}), same(unreadable));
    });

    test('fileIdsOf reads versions or files', () {
      expect(SiloLibraryScope.fileIdsOf(_movie('m', files: ['7', '8'])), {'7', '8'});
      expect(
        SiloLibraryScope.fileIdsOf({
          'versions': [
            {'file_id': 5},
            {'file_id': ''},
          ],
        }),
        {'5'},
      );
      expect(SiloLibraryScope.fileIdsOf(null), isEmpty);
    });

    test('only Silo titles open in a library', () {
      final silo = MediaItem.silo(id: 'movie:a', kind: MediaKind.movie, serverId: 'srv-1');
      final opened = SiloLibraryScope.openIn(silo, '4');
      expect(SiloLibraryScope.openLibraryOf(opened), '4');
      expect(SiloLibraryScope.openLibraryOf(silo), isNull);
      expect(SiloLibraryScope.openIn(silo, null), same(silo));
      final plex = MediaItem(id: '1', backend: MediaBackend.plex, kind: MediaKind.movie, serverId: 'p');
      expect(SiloLibraryScope.openIn(plex, '4'), same(plex));
      expect(SiloLibraryScope.openLibraryOf(plex.copyWith(raw: {SiloLibraryScope.openLibraryKey: '4'})), isNull);
    });
  });

  group('SiloLibraryScopes', () {
    test('the newest page of a title decides its scope, until it closes', () {
      final scopes = SiloLibraryScopes();
      final scoped = scopes.open('movie:a', '4');
      expect(scopes.libraryFor('movie:a'), '4');
      final unscoped = scopes.open('movie:a', null);
      expect(scopes.libraryFor('movie:a'), isNull);
      unscoped.close();
      expect(scopes.libraryFor('movie:a'), '4');
      scoped.close();
      scoped.close();
      expect(scopes.libraryFor('movie:a'), isNull);
    });

    test('members follow their title and are forgotten with it', () {
      final scopes = SiloLibraryScopes();
      final page = scopes.open('series:s', '5');
      scopes.join('series:s', ['season:1']);
      scopes.join('season:1', ['episode:1']);
      scopes.recordFiles('episode:1', '5', {'11'});
      expect(scopes.libraryFor('episode:1'), '5');
      expect(scopes.libraryForFirst(['season:1', 'series:s']), '5');
      expect(scopes.fileIdsFor('episode:1'), {'11'});
      // An unscoped page of the series on top: its members read unscoped.
      final top = scopes.open('series:s', null);
      expect(scopes.libraryFor('episode:1'), isNull);
      expect(scopes.fileIdsFor('episode:1'), isNull);
      top.close();
      page.close();
      expect(scopes.libraryFor('episode:1'), isNull);
      // Nothing joins a title without a scope.
      scopes.join('series:s', ['season:2']);
      expect(scopes.libraryFor('season:2'), isNull);
    });
  });

  group('SiloClient reads', () {
    late List<http.Request> requests;

    SiloClient client({Map<String, dynamic>? watch}) => SiloClient.forTesting(
      _connection(),
      headers: _headers,
      httpClient: MockClient((request) async {
        requests.add(request);
        final path = Uri.decodeComponent(request.url.path);
        final library = request.url.queryParameters['library_id'];
        if (path.endsWith('/catalog/items/movie:a')) {
          // The server lists only library 4's file when scoped.
          return _json(_movie('movie:a', files: library == '4' ? ['2'] : ['1', '2', '3']));
        }
        if (path.endsWith('/catalog/items/series:s')) {
          return _json({'content_id': 'series:s', 'type': 'series', 'title': 'S', 'play_content_id': 'episode:2'});
        }
        if (path.endsWith('/catalog/items/episode:2')) {
          return _json({
            'content_id': 'episode:2',
            'type': 'episode',
            'title': 'E2',
            'series_id': 'series:s',
            'season_number': 1,
            'episode_number': 2,
          });
        }
        if (path.endsWith('/catalog/series/series:s/seasons')) {
          return _json({
            'items': [
              {'content_id': 'season:1', 'season_number': 1, 'title': 'Season 1'},
            ],
          });
        }
        if (path.endsWith('/catalog/series/series:s/seasons/1/episodes')) {
          return _json({
            'items': [
              {
                'content_id': 'episode:1',
                'title': 'E1',
                'episode_number': 1,
                'files': [
                  {'file_id': library == '5' ? '21' : '20'},
                ],
              },
            ],
          });
        }
        if (path.endsWith('/watch/movie:a') && watch != null) return _json(watch);
        return _json({}, 404);
      }),
    );

    setUp(() => requests = []);

    List<String?> libraryIdsOf(String pathEnd) => [
      for (final r in requests)
        if (Uri.decodeComponent(r.url.path).endsWith(pathEnd)) r.url.queryParameters['library_id'],
    ];

    test('an item read sends library_id only while its page is scoped, each kept apart', () async {
      final c = client();
      expect((await c.fetchItem('movie:a'))!.mediaVersions!.length, 3);
      final page = c.openLibraryScope('movie:a', '4');
      expect((await c.fetchItem('movie:a'))!.mediaVersions!.map((v) => v.id), ['2']);
      // Extras read the scoped row, not the unscoped one.
      await c.fetchExtras('movie:a');
      page.close();
      await c.fetchItem('movie:a');
      expect(libraryIdsOf('/catalog/items/movie:a'), [null, '4', null]);
    });

    test('a page opened in no library reads as before', () async {
      final c = client();
      final page = c.openLibraryScope('movie:a', null);
      await c.fetchItem('movie:a');
      page.close();
      expect(libraryIdsOf('/catalog/items/movie:a'), [null]);
      expect(requests.single.url.queryParameters.containsKey('library_id'), isFalse);
    });

    test('a series opened in a library reads its next-up episode, seasons and episodes there', () async {
      final c = client();
      final page = c.openLibraryScope('series:s', '5');
      final result = await c.fetchItemWithOnDeck('series:s');
      expect(result.onDeckEpisode?.id, 'episode:2');
      final seasons = await c.fetchChildren('series:s');
      final episodes = await c.fetchChildren(seasons.single.id);
      expect(episodes.single.id, 'episode:1');
      // fetchChildren reads the series again; every read carries the library.
      expect(libraryIdsOf('/catalog/items/series:s'), allOf(isNotEmpty, everyElement('5')));
      expect(libraryIdsOf('/catalog/items/episode:2'), ['5']);
      expect(libraryIdsOf('/seasons'), ['5']);
      expect(libraryIdsOf('/seasons/1/episodes'), ['5']);
      expect(c.libraryScopeFor('episode:1'), '5');
      page.close();
      expect(c.libraryScopeFor('episode:1'), isNull);
      await c.fetchChildren('season:1');
      expect(libraryIdsOf('/seasons/1/episodes'), ['5', null]);
    });

    group('Version menu and Auto', () {
      final watch = {
        'versions': [_file('1', '2160p'), _file('2', '1080p'), _file('3', '720p')],
      };

      test('offer only the files the scoped read listed', () async {
        final c = client(watch: watch);
        final movie = MediaItem.silo(id: 'movie:a', kind: MediaKind.movie, serverId: 'srv-1');
        final unscopedMenu = (await c.fetchVersionMenu(movie))!;
        expect(unscopedMenu.versions.map((v) => v.id), ['1', '2', '3']);

        final page = c.openLibraryScope('movie:a', '4');
        await c.fetchItem('movie:a');
        final menu = (await c.fetchVersionMenu(movie))!;
        expect(menu.versions.map((v) => v.id), ['2']);
        // Auto on the page (the cached watch detail) names that file too, by
        // its index in the watch state's own list.
        final shown = await c.fetchCachedMediaSourceInfo('movie:a');
        expect(shown?.mediaSourceId, '2');
        expect(shown?.mediaIndex, 1);
        page.close();
        expect((await c.fetchVersionMenu(movie))!.versions.map((v) => v.id), ['1', '2', '3']);
      });

      test('offer every file before the scoped read lands', () async {
        final c = client(watch: watch);
        final page = c.openLibraryScope('movie:a', '4');
        final movie = MediaItem.silo(id: 'movie:a', kind: MediaKind.movie, serverId: 'srv-1');
        expect((await c.fetchVersionMenu(movie))!.versions.map((v) => v.id), ['1', '2', '3']);
        page.close();
      });
    });
  });

  group('where titles open', () {
    late List<http.Request> requests;
    late Map<String, dynamic> homeSections;

    Map<String, dynamic> section(String id, {String? libraryId, String type = 'recently_added', List<String>? ids}) => {
      'id': id,
      'section_type': type,
      'title': id,
      'library_id': ?libraryId,
      'total_count': (ids ?? ['movie:$id']).length,
      'items': [
        for (final itemId in ids ?? ['movie:$id']) _movie(itemId),
      ],
    };

    SiloClient client() => SiloClient.forTesting(
      _connection(),
      headers: _headers,
      httpClient: MockClient((request) async {
        requests.add(request);
        final path = Uri.decodeComponent(request.url.path);
        if (path.endsWith('/home/sections')) return _json(homeSections);
        if (path.endsWith('/library/4/sections')) {
          return _json({
            'sections': [
              section('latest'),
              section('picks', type: 'collection', ids: ['movie:other']),
            ],
          });
        }
        if (path.endsWith('/profile/sections/settings')) {
          return _json({
            'items': [
              {'id': 'latest', 'section_type': 'recently_added', 'config': <String, dynamic>{}},
              {
                'id': 'picks',
                'section_type': 'library_collection',
                'config': {'library_collection_id': 'c1', 'user_collection_id': ''},
              },
              {
                'id': 'mine',
                'section_type': 'user_collection',
                'config': {'library_collection_id': 'c1', 'user_collection_id': 'u1'},
              },
              {
                'id': 'gone',
                'section_type': 'collection',
                'hidden': true,
                'config': {'library_collection_id': 'c2'},
              },
            ],
          });
        }
        if (path.endsWith('/api/v2/catalog')) {
          return _json({
            'items': [_movie('movie:paged')],
            'page': {'has_more': false},
            'total': 1,
          });
        }
        return _json({}, 404);
      }),
    );

    setUp(() {
      requests = [];
      homeSections = {
        'sections': [
          section('one', libraryId: '4'),
          section('all'),
          {
            ...section('cw', libraryId: '4', type: 'continue_watching'),
            'items': [
              {
                'content_id': 'episode:9',
                'type': 'episode',
                'title': 'E9',
                'series_id': 'series:9',
                'season_number': 1,
                'episode_number': 9,
              },
            ],
          },
        ],
      };
    });

    test('a Home row filtered to one library opens its titles there; other Home rows and pages in none', () async {
      final c = client();
      final hubs = await c.fetchGlobalHubs();
      final byId = {for (final hub in hubs) hub.id: hub};
      expect(SiloLibraryScope.openLibraryOf(byId['home:one']!.items.single), '4');
      expect(SiloLibraryScope.openLibraryOf(byId['home:all']!.items.single), isNull);
      // Home's own row page (Explore all) opens titles in no library.
      final page = await c.fetchMoreHubItemsPage('home:one');
      expect(SiloLibraryScope.openLibraryOf(page.items.single), isNull);

      final continueWatching = await c.fetchContinueWatching();
      final episode = continueWatching.single;
      expect(SiloLibraryScope.openLibraryOf(episode), '4');
      // The episode opens its series page, in the row's library.
      final target = mediaDetailNavigationTargetFor(episode);
      expect(target.metadata.id, 'series:9');
      expect(target.initialEpisodeId, 'episode:9');
      expect(SiloLibraryScope.openLibraryOf(target.metadata), '4');
    });

    test("a collection row's page knows its collection, so it can be shuffled (#1593)", () async {
      final c = client();
      MediaHub row(String id, {String type = 'collection'}) =>
          MediaHub(id: id, identifier: type, title: 'Picks', type: 'movie', items: const []);
      final picks = (await c.collectionOfRow(row('library:4:picks')))!;
      expect(picks.kind, MediaKind.collection);
      expect(picks.title, 'Picks');
      expect(requests.single.url.queryParameters, {'scope': 'library', 'library_id': '4'});
      requests.clear();
      final titles = await c.fetchPlayableDescendants(picks.id);
      expect(titles.single.id, 'movie:paged');
      expect(requests.single.url.queryParameters, containsPair('source', 'library_collection'));
      expect(requests.single.url.queryParameters, containsPair('collection_id', 'c1'));

      requests.clear();
      final mine = (await c.collectionOfRow(row('home:mine')))!;
      expect(requests.single.url.queryParameters, {'scope': 'home'});
      requests.clear();
      await c.fetchPlayableDescendants(mine.id);
      expect(requests.single.url.queryParameters, containsPair('source', 'user_collection'));
      expect(requests.single.url.queryParameters, containsPair('collection_id', 'u1'));

      expect(await c.collectionOfRow(row('home:gone')), isNull, reason: 'hidden');
      expect(await c.collectionOfRow(row('home:unlisted')), isNull);
      requests.clear();
      expect(await c.collectionOfRow(row('home:latest', type: 'recently_added')), isNull);
      expect(requests, isEmpty);
    });

    test('a library page, its rows and their pages open titles in it, except a collection row', () async {
      final c = client();
      final grid = await c.fetchLibraryPagedContent('4', query: const LibraryQuery(offset: 0, limit: 50));
      expect(SiloLibraryScope.openLibraryOf(grid.items.single), '4');

      final hubs = await c.fetchLibraryHubs('4', libraryName: 'Movies 4K');
      final byId = {for (final hub in hubs) hub.id: hub};
      expect(SiloLibraryScope.openLibraryOf(byId['library:4:latest']!.items.single), '4');
      expect(SiloLibraryScope.openLibraryOf(byId['library:4:picks']!.items.single), isNull);

      final rowPage = await c.fetchMoreHubItemsPage('library:4:latest');
      expect(SiloLibraryScope.openLibraryOf(rowPage.items.single), '4');
      final collectionPage = await c.fetchMoreHubItemsPage('library:4:picks');
      expect(SiloLibraryScope.openLibraryOf(collectionPage.items.single), isNull);
    });
  });
}
