import 'dart:async';
import 'dart:io' show InternetAddress, InternetAddressType;

/// Tofa's cloud service.
const tofaCloudUrl = 'https://api.tofa.tv';

/// How a device reaches a Tofa server (Tofa's guide "Local, direct, or
/// relay"): the server's own network, a port-forwarded or tunnelled path, or
/// Tofa's relay. [typed] is the address the person entered.
enum TofaEndpointKind {
  typed,
  lanDirect,
  wanDirect,
  relay;

  static TofaEndpointKind? fromWire(Object? type) => switch (type) {
    'lan-direct' => lanDirect,
    'wan-direct' => wanDirect,
    'relay' => relay,
    _ => null,
  };
}

/// One address to try, after [stagger].
class TofaEndpointCandidate {
  const TofaEndpointCandidate({required this.url, required this.kind, this.stagger = Duration.zero});

  final String url;
  final TofaEndpointKind kind;
  final Duration stagger;

  @override
  String toString() => 'TofaEndpointCandidate(${kind.name}, +${stagger.inMilliseconds} ms)';
}

/// `GET {cloud}/servers/{id}/connection-info` (documented in Tofa's API
/// guide, "Reach the server from anywhere"; not in the cloud OpenAPI
/// document, whose `HouseholdConnectionInfo` has the same shape): the
/// server's candidates, tried in order with their `stagger_ms`.
class TofaConnectionInfo {
  const TofaConnectionInfo({required this.candidates, required this.online, this.bandwidthLimit});

  final List<TofaEndpointCandidate> candidates;
  final bool online;

  /// `bandwidth_limit` (`HouseholdConnectionInfo`). Unverified: its unit is
  /// not documented, so Plezilo shows the relay notice and does not turn it
  /// into a bitrate cap.
  final int? bandwidthLimit;

  /// Candidates of known types, in the server's order, without the ones
  /// marked unavailable (unknown types are skipped, as the guide asks).
  static TofaConnectionInfo? fromJson(Object? data) {
    if (data is! Map) return null;
    final raw = data['candidates'];
    final candidates = <TofaEndpointCandidate>[];
    if (raw is List) {
      for (final c in raw.whereType<Map>()) {
        final kind = TofaEndpointKind.fromWire(c['type']);
        final url = c['url'];
        if (kind == null || url is! String || !tofaAddressAllowed(kind, url)) continue;
        if (c['available'] == false) continue;
        final stagger = c['stagger_ms'];
        candidates.add(
          TofaEndpointCandidate(
            url: url.endsWith('/') ? url.substring(0, url.length - 1) : url,
            kind: kind,
            stagger: Duration(milliseconds: stagger is int && stagger > 0 ? stagger : 0),
          ),
        );
      }
    }
    return TofaConnectionInfo(
      candidates: candidates,
      online: data['online'] != false,
      bandwidthLimit: data['bandwidth_limit'] is int ? data['bandwidth_limit'] as int : null,
    );
  }
}

/// Whether [url] may be used as a [kind] address: the typed one as entered;
/// the relay and a wan-direct (internet) address only over `https`; a
/// lan-direct one over `https`, or plain `http` only to a private-range IP
/// (10/8, 172.16/12, 192.168/16, link-local, loopback, IPv6 ULA/link-local).
bool tofaAddressAllowed(TofaEndpointKind kind, String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || uri.host.isEmpty) return false;
  final scheme = uri.scheme.toLowerCase();
  if (scheme != 'https' && scheme != 'http') return false;
  return switch (kind) {
    TofaEndpointKind.typed => true,
    TofaEndpointKind.relay || TofaEndpointKind.wanDirect => scheme == 'https',
    TofaEndpointKind.lanDirect => scheme == 'https' || isPrivateNetworkHost(uri.host),
  };
}

/// Whether [host] is an IP literal of a private network (not a name: a name
/// can resolve anywhere).
bool isPrivateNetworkHost(String host) {
  final bare = host.startsWith('[') && host.endsWith(']') ? host.substring(1, host.length - 1) : host;
  final address = InternetAddress.tryParse(bare);
  if (address == null) return false;
  final b = address.rawAddress;
  if (address.type == InternetAddressType.IPv4) {
    return b[0] == 10 ||
        b[0] == 127 ||
        (b[0] == 172 && b[1] >= 16 && b[1] <= 31) ||
        (b[0] == 192 && b[1] == 168) ||
        (b[0] == 169 && b[1] == 254);
  }
  if (address.isLoopback) return true;
  return (b[0] & 0xfe) == 0xfc || (b[0] == 0xfe && (b[1] & 0xc0) == 0x80);
}

/// Whether the bearer may go to a [kind] address before it has named this
/// server: only the address the person typed and Tofa's relay. A direct
/// address from the cloud's list must first name this server's `server_id`
/// in an unauthenticated `auth/status`.
bool tofaBearerWithoutProof(TofaEndpointKind kind) => kind == TofaEndpointKind.typed || kind == TofaEndpointKind.relay;

/// Probe [url] as a [kind] address of the server [serverId] with
/// `GET /api/v1/auth/status` ([get] answers status and body; `bearer` says
/// whether to send the account token). Unauthenticated first; the bearer only
/// follows a refusal at an address that may have it without proof
/// ([tofaBearerWithoutProof]). An address that may not must name
/// [serverId]; the others may also answer without a server id.
Future<bool> probeTofaAddress({
  required TofaEndpointKind kind,
  required String url,
  required String serverId,
  required Future<({int status, Object? data})> Function(String statusUrl, {required bool bearer}) get,
}) async {
  if (!tofaAddressAllowed(kind, url)) return false;
  final trusted = tofaBearerWithoutProof(kind);
  bool names(Object? data) {
    if (data is! Map) return false;
    final id = data['server_id'];
    if (id == null) return trusted;
    return serverId.isNotEmpty && id == serverId;
  }

  for (final bearer in trusted ? const [false, true] : const [false]) {
    try {
      final answer = await get('$url/api/v1/auth/status', bearer: bearer);
      if (answer.status == 200) return names(answer.data);
      if (answer.status != 401 && answer.status != 403) return false;
    } catch (_) {
      return false;
    }
  }
  return false;
}

/// The relay base of a server: `{cloud}/servers/{id}/relay`, to which the
/// normal API path is appended.
String tofaRelayUrl(String cloudUrl, String serverId) => '$cloudUrl/servers/${Uri.encodeComponent(serverId)}/relay';

/// Race [candidates]: each starts after its stagger, the first whose [probe]
/// answers true wins (a later answer is ignored). Null when every probe
/// failed. Duplicated addresses are tried once.
Future<TofaEndpointCandidate?> raceTofaEndpoints(
  List<TofaEndpointCandidate> candidates,
  Future<bool> Function(TofaEndpointCandidate candidate) probe, {
  Future<void> Function(Duration delay)? wait,
}) {
  final unique = <String>{};
  final list = [
    for (final c in candidates)
      if (unique.add(c.url)) c,
  ];
  if (list.isEmpty) return Future.value();
  final waitFor = wait ?? (d) => d == Duration.zero ? Future<void>.value() : Future<void>.delayed(d);
  final done = Completer<TofaEndpointCandidate?>();
  var pending = list.length;
  for (final candidate in list) {
    () async {
      try {
        await waitFor(candidate.stagger);
        if (done.isCompleted) return;
        final ok = await probe(candidate);
        if (ok && !done.isCompleted) done.complete(candidate);
      } catch (_) {
        // A failed probe is a lost race, nothing more.
      } finally {
        pending--;
        if (pending == 0 && !done.isCompleted) done.complete(null);
      }
    }();
  }
  return done.future;
}
