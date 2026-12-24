import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plezy/connection/connection.dart';
import 'package:plezy/services/silo/silo_api.dart';
import 'package:plezy/services/silo/silo_client.dart';

void main() {
  late List<String> requests;
  late http.Response Function(http.Request request, String path) answer;

  http.Response json(Object body, [int status = 200]) =>
      http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

  SiloClient client() {
    requests = [];
    return SiloClient.forTesting(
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
      headers: const SiloDeviceHeaders(
        deviceId: 'dev-1',
        deviceName: 'Test',
        platform: 'linux',
        clientFamily: 'desktop',
        clientVersion: '1.0',
      ),
      httpClient: MockClient((request) async {
        final path = Uri.decodeComponent(request.url.path);
        requests.add('${request.method} $path${request.body}');
        return answer(request, path);
      }),
    );
  }

  test('an older server: membership comes from the title\'s own list, ownerless rows are the viewer\'s', () async {
    answer = (_, path) => switch (path) {
      '/api/v2/collections' => json({
        'items': [
          {'id': 'c1', 'name': 'One'},
          {'id': 'c2', 'name': 'Two'},
          {'id': 'c3', 'name': 'Shared', 'is_shared': true},
        ],
      }),
      '/api/v2/catalog/search/capabilities' => json({'item_collections': true}),
      '/api/v2/catalog/items/movie:m1/collections' => json({
        'items': [
          {'id': 'c2', 'source': 'user'},
          {'id': 'c1', 'source': 'library'},
        ],
      }),
      _ => json({}, 404),
    };
    final rows = await client().personalCollections.load('movie:m1');
    expect({for (final row in rows) row.id: row.contains}, {'c1': false, 'c2': true});
  });

  test('membership is unknown when nothing can say, and a refused list throws', () async {
    answer = (_, path) => path == '/api/v2/collections'
        ? json({
            'items': [
              {'id': 'c1', 'name': 'One', 'item_count': 4},
            ],
          })
        : json({}, 404);
    final row = (await client().personalCollections.load('movie:m1')).single;
    expect((row.contains, row.itemCount), (null, 4));
    final added = row.withMembership(true);
    expect((added.contains, added.itemCount), (true, null));

    answer = (_, _) => json({}, 403);
    await expectLater(client().personalCollections.load('movie:m1'), throwsA(anything));
  });

  test('a new collection is a manual one and starts empty', () async {
    answer = (_, _) => json({'id': 'c9', 'name': 'New', 'profile_id': 'p-owner', 'item_count': 0}, 201);
    final row = await client().personalCollections.create('New');
    expect(requests, ['POST /api/v2/collections{"name":"New","collection_type":"manual"}']);
    expect((row.id, row.contains), ('c9', false));
    expect(row.withMembership(true).itemCount, 1);
  });
}
