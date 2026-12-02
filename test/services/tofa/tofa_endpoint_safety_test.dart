import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/services/tofa/tofa_endpoints.dart';

/// A fake `auth/status`: records whether each call carried the bearer.
class _Status {
  _Status(this.unauthenticated, {this.authenticated});
  final ({int status, Object? data}) unauthenticated;
  final ({int status, Object? data})? authenticated;
  final calls = <bool>[];

  Future<({int status, Object? data})> get(String url, {required bool bearer}) async {
    expect(url, endsWith('/api/v1/auth/status'));
    calls.add(bearer);
    return bearer ? (authenticated ?? unauthenticated) : unauthenticated;
  }
}

void main() {
  group('which addresses may be used', () {
    test('wan-direct and the relay need https', () {
      expect(tofaAddressAllowed(TofaEndpointKind.wanDirect, 'https://tofa.example.com:8443'), isTrue);
      expect(tofaAddressAllowed(TofaEndpointKind.wanDirect, 'http://tofa.example.com:8080'), isFalse);
      expect(tofaAddressAllowed(TofaEndpointKind.wanDirect, 'http://203.0.113.5:8080'), isFalse);
      expect(tofaAddressAllowed(TofaEndpointKind.relay, 'http://relay.example.com'), isFalse);
      expect(tofaAddressAllowed(TofaEndpointKind.relay, 'https://relay.example.com'), isTrue);
    });

    test('lan-direct over http only to a private-range IP', () {
      for (final ok in [
        'http://192.168.1.20:8080',
        'http://10.0.0.5',
        'http://172.20.1.1:80',
        'http://169.254.3.4',
        'http://127.0.0.1:8080',
        'http://[fd12:3456::1]:8080',
        'http://[fe80::1]',
        'https://tofa.lan',
      ]) {
        expect(tofaAddressAllowed(TofaEndpointKind.lanDirect, ok), isTrue, reason: ok);
      }
      for (final bad in [
        'http://172.32.0.1',
        'http://8.8.8.8',
        'http://tofa.lan',
        'http://[2001:db8::1]',
        'ftp://192.168.1.2',
      ]) {
        expect(tofaAddressAllowed(TofaEndpointKind.lanDirect, bad), isFalse, reason: bad);
      }
    });

    test('the typed address is used as entered', () {
      expect(tofaAddressAllowed(TofaEndpointKind.typed, 'http://my-server.example.com:8080'), isTrue);
    });

    test('connection-info drops candidates that break the rules', () {
      final info = TofaConnectionInfo.fromJson({
        'candidates': [
          {'type': 'lan-direct', 'url': 'http://192.168.1.20:8080'},
          {'type': 'lan-direct', 'url': 'http://tofa.example.com'},
          {'type': 'wan-direct', 'url': 'http://203.0.113.5:8080'},
          {'type': 'wan-direct', 'url': 'https://203.0.113.5:8443'},
          {'type': 'relay', 'url': 'https://api.tofa.tv/servers/s1/relay'},
        ],
      })!;
      expect(info.candidates.map((c) => c.url), [
        'http://192.168.1.20:8080',
        'https://203.0.113.5:8443',
        'https://api.tofa.tv/servers/s1/relay',
      ]);
    });
  });

  group('probing an address', () {
    Future<bool> probe(TofaEndpointKind kind, _Status status, {String url = 'https://203.0.113.5:8443'}) =>
        probeTofaAddress(kind: kind, url: url, serverId: 'srv-1', get: status.get);

    test('a cloud-listed direct address must name this server, without the bearer', () async {
      final named = _Status((status: 200, data: {'server_id': 'srv-1'}));
      expect(await probe(TofaEndpointKind.wanDirect, named), isTrue);
      expect(named.calls, [false]);

      final anonymous = _Status((status: 200, data: <String, Object?>{}));
      expect(await probe(TofaEndpointKind.wanDirect, anonymous), isFalse, reason: 'no server id is no proof');

      final other = _Status((status: 200, data: {'server_id': 'someone-else'}));
      expect(await probe(TofaEndpointKind.lanDirect, other, url: 'http://192.168.1.2:8080'), isFalse);
    });

    test('a direct address that refuses is never sent the bearer', () async {
      final refusing = _Status((status: 401, data: null), authenticated: (status: 200, data: {'server_id': 'srv-1'}));
      expect(await probe(TofaEndpointKind.wanDirect, refusing), isFalse);
      expect(refusing.calls, [false]);
      expect(await probe(TofaEndpointKind.lanDirect, refusing, url: 'http://10.0.0.2'), isFalse);
      expect(refusing.calls, [false, false]);
    });

    test('the typed address and the relay may be asked again with the bearer', () async {
      final relay = _Status((status: 401, data: null), authenticated: (status: 200, data: <String, Object?>{}));
      expect(await probe(TofaEndpointKind.relay, relay, url: 'https://api.tofa.tv/servers/srv-1/relay'), isTrue);
      expect(relay.calls, [false, true]);

      final typed = _Status((status: 403, data: null), authenticated: (status: 200, data: {'server_id': 'srv-1'}));
      expect(await probe(TofaEndpointKind.typed, typed, url: 'http://my-server:8080'), isTrue);
      expect(typed.calls, [false, true]);
    });

    test('an address that breaks the scheme rules is not even asked', () async {
      final status = _Status((status: 200, data: {'server_id': 'srv-1'}));
      expect(await probe(TofaEndpointKind.wanDirect, status, url: 'http://203.0.113.5:8080'), isFalse);
      expect(status.calls, isEmpty);
    });
  });
}
