import '../../connection/connection.dart';
import 'xtream_api.dart';

/// Keeps the login of a `get.php?username=&password=` playlist out of the IPTV
/// database. Such a playlist writes it into every channel, movie and guide
/// address; they are stored with a mark in its place, and the login is put
/// back from the source's own (encrypted) playlist address when one is used.
class IptvLoginMask {
  IptvLoginMask._(this._pairs);

  factory IptvLoginMask.of(IptvConnection connection) {
    final login = connection.isXtream ? null : XtreamCredentials.fromM3uUrl(connection.m3uUrl);
    if (login == null) return IptvLoginMask._(const []);
    final u = login.username;
    final p = login.password;
    // As typed, percent-encoded, then exactly as the address spells it (`+`,
    // lower-case escapes); the index says which one it was.
    String? raw(String key) => RegExp('[?&]$key=([^&#]*)').firstMatch(connection.m3uUrl)?.group(1);
    final forms = {
      (u, p),
      (Uri.encodeComponent(u), Uri.encodeComponent(p)),
      (raw('username') ?? u, raw('password') ?? p),
    }.toList();
    return IptvLoginMask._([
      for (final (i, (user, pass)) in forms.indexed) ...[
        ('/$user/$pass/', '/{login$i}/'),
        ('username=$user&password=$pass', '{query$i}'),
      ],
    ]);
  }

  final List<(String, String)> _pairs;

  /// [address] as it is stored.
  String hide(String address) => _pairs.fold(address, (text, pair) => text.replaceAll(pair.$1, pair.$2));

  /// A stored address as it is used.
  String show(String address) => _pairs.fold(address, (text, pair) => text.replaceAll(pair.$2, pair.$1));
}
