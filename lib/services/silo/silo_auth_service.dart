import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

import '../../connection/connection.dart';
import '../../exceptions/media_server_exceptions.dart';
import '../../utils/app_logger.dart';
import '../../utils/media_server_http_client.dart';
import '../../utils/url_utils.dart';
import 'silo_api.dart';
import 'pairing/silo_pairing_protocol.dart';
import 'pairing/silo_pairing_receiver.dart';
import 'silo_password_change.dart';

/// What a reachable Silo server told us about itself before sign-in.
class SiloServerInfo {
  final String baseUrl;
  final String serverId;
  final String serverName;
  final String? serverVersion;

  /// Whether `/api/v2/auth/device/capability` says device-code sign-in works.
  final bool deviceLoginAvailable;

  /// Whether the server offers username/password sign-in.
  final bool passwordLoginAvailable;

  /// Whether the device capability reports `session_binding` (Silo Android
  /// #810): the server checks a phone session's binding on device start and
  /// poll. False when the capability could not be read.
  final bool deviceSessionBinding;

  const SiloServerInfo({
    required this.baseUrl,
    required this.serverId,
    required this.serverName,
    this.serverVersion,
    this.deviceLoginAvailable = false,
    this.passwordLoginAvailable = true,
    this.deviceSessionBinding = false,
  });
}

/// A phone sign-in session's binding (Silo Android #810,
/// `PairingSessionBinding.kt`): [binding] goes on every `device/start` and
/// [secret] on every poll of that session, so only this device can collect
/// the tokens of a request the phone approved after checking another bound
/// request. Both are base64url without padding; [binding] is SHA-256 of the
/// 32-byte secret. Sent only to an https server whose capability reports
/// `session_binding` ([siloSessionBindingFor]). Never logged.
class SiloDeviceLoginBinding {
  final String binding;
  final String secret;
  const SiloDeviceLoginBinding._(this.binding, this.secret);

  static const secretBytes = 32;

  /// A fresh secret from a secure random source.
  factory SiloDeviceLoginBinding.generate([Random? random]) {
    final source = random ?? Random.secure();
    return SiloDeviceLoginBinding.of(Uint8List.fromList(List.generate(secretBytes, (_) => source.nextInt(256))));
  }

  /// The binding for [secret] (exactly [secretBytes] bytes).
  factory SiloDeviceLoginBinding.of(List<int> secret) {
    if (secret.length != secretBytes) throw ArgumentError.value(secret.length, 'secret', 'must be $secretBytes bytes');
    String encode(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
    return SiloDeviceLoginBinding._(encode(sha256.convert(secret).bytes), encode(secret));
  }

  @override
  String toString() => 'SiloDeviceLoginBinding(<redacted>)';
}

/// [binding] when a device login at [server] may carry it: the address is
/// https and the server reports `session_binding`. Over plain HTTP the secret
/// would reach the on-path attacker the binding defends against.
SiloDeviceLoginBinding? siloSessionBindingFor(SiloServerInfo server, SiloDeviceLoginBinding? binding) {
  if (binding == null || !server.deviceSessionBinding) return null;
  return Uri.tryParse(server.baseUrl)?.scheme.toLowerCase() == 'https' ? binding : null;
}

/// The problem a poll gets (403) when its `binding_secret` does not match the
/// start request's `binding`.
const siloDeviceBindingMismatchCode = 'device_binding_mismatch';

/// The signed-in account, from `/auth/login`, the device poll or `/account/me`.
class SiloAccount {
  final String id;
  final String username;
  final bool isAdministrator;

  /// `password_change_required`: an admin set a temporary password the
  /// account has not replaced yet. Read from the account, not the session:
  /// right after the change it is false while the access token still carries
  /// the restriction. Null from servers that predate it.
  final bool? passwordChangeRequired;

  const SiloAccount({
    required this.id,
    required this.username,
    this.isAdministrator = false,
    this.passwordChangeRequired,
  });

  static SiloAccount? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    if (id == null) return null;
    return SiloAccount(
      id: id.toString(),
      username: (json['username'] as String?) ?? '',
      isAdministrator: json['role'] == 'admin',
      passwordChangeRequired: switch (json['password_change_required']) {
        final bool value => value,
        _ => null,
      },
    );
  }
}

/// One Silo profile from `GET /api/v2/profiles`.
class SiloProfile {
  final String id;
  final String name;
  final String? avatarUrl;
  final bool hasPin;
  final bool isChild;
  final bool isPrimary;

  const SiloProfile({
    required this.id,
    required this.name,
    this.avatarUrl,
    this.hasPin = false,
    this.isChild = false,
    this.isPrimary = false,
  });

  static SiloProfile? fromJson(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    if (id == null) return null;
    final avatar = json['avatar_url'];
    return SiloProfile(
      id: id.toString(),
      name: (json['name'] as String?) ?? '',
      avatarUrl: avatar is String && avatar.isNotEmpty ? avatar : null,
      hasPin: json['has_pin'] == true,
      isChild: json['is_child'] == true,
      isPrimary: json['is_primary'] == true,
    );
  }
}

/// A started device-code sign-in (`POST /api/v2/auth/device/start`).
class SiloDeviceCode {
  final String deviceCode;
  final String userCode;

  /// The server's `match_code`, sent to a phone signing this device in from
  /// the LAN (it compares it with its own lookup). Empty when not sent.
  final String matchCode;
  final String verificationUri;
  final String? verificationUriComplete;

  /// When the code expires on this device's clock (from `expires_in`).
  final DateTime expiresAt;

  /// How long the code lives from the moment it was issued (`expires_in`).
  final Duration lifetime;

  /// The server's absolute `expires_at` for the same moment, if it sent one.
  final DateTime? serverExpiresAt;
  final Duration interval;

  const SiloDeviceCode({
    required this.deviceCode,
    required this.userCode,
    this.matchCode = '',
    required this.verificationUri,
    required this.expiresAt,
    required this.interval,
    this.lifetime = const Duration(minutes: 15),
    this.serverExpiresAt,
    this.verificationUriComplete,
  });

  /// The code one character per word (`4 8 2 1 7 7 3 0`), so a screen reader
  /// reads it digit by digit rather than as a number, as Silo's TV app does.
  String get spokenCode => userCode.replaceAll(RegExp(r'[^0-9A-Za-z]'), '').toUpperCase().split('').join(' ');

  /// `48217730` → `4821 7730`, as Silo's own TV apps display it.
  String get displayCode {
    final digits = userCode.replaceAll(RegExp(r'[^0-9A-Za-z]'), '');
    if (digits.length != 8) return userCode;
    return '${digits.substring(0, 4)} ${digits.substring(4)}';
  }
}

enum SiloDevicePollStatus {
  pending,
  approved,

  /// The approver declined (`status: denied`). Final: no new code by itself.
  denied,

  /// The server no longer holds the request (`expired`, `consumed`,
  /// `canceled`, or a 404/4xx): start a new code.
  gone,

  /// An answer retrying won't fix: `approved` without tokens, or a status
  /// this build does not know.
  failed,

  /// 403 `device_binding_mismatch`: the server refused this phone session's
  /// binding. Final; the request is withdrawn.
  bindingRefused,
}

class SiloDevicePollResult {
  final SiloDevicePollStatus status;
  final Duration? pollAfter;
  final bool opened;
  final DateTime? expiresAt;
  final SiloTokens? tokens;
  final SiloAccount? account;

  /// Set when the approval already bound the session to a profile.
  final String? profileId;
  final String? profileToken;

  const SiloDevicePollResult({
    required this.status,
    this.pollAfter,
    this.opened = false,
    this.expiresAt,
    this.tokens,
    this.account,
    this.profileId,
    this.profileToken,
  });
}

/// A signed-in session that has not yet chosen a profile.
class SiloSignIn {
  final SiloServerInfo server;

  /// The session's current token pair. Silo refresh tokens rotate, so every
  /// call [SiloAuthService] makes for this sign-in writes a refreshed pair
  /// back here (the old pair is dead once a refresh lands); the connection
  /// saved later and a logout use whatever is current.
  SiloTokens tokens;
  final SiloAccount account;
  final String deviceId;

  /// Profile the device-code approval already bound, if any.
  final String? presetProfileId;
  final String? presetProfileToken;

  SiloSignIn({
    required this.server,
    required this.tokens,
    required this.account,
    required this.deviceId,
    this.presetProfileId,
    this.presetProfileToken,
  });
}

/// Thrown for a Silo server that is reachable but cannot be used: too old for
/// the v2 API ([apiMajor] null) or speaking another API major version.
class SiloServerUnsupportedException implements Exception {
  final String message;
  final Object? apiMajor;
  const SiloServerUnsupportedException(this.message, {this.apiMajor});

  @override
  String toString() => message;
}

/// Why a sign-in step failed, for a localized message in the UI.
enum SiloSignInFailure {
  /// The address answered, but not as a Silo v2 server.
  notSiloServer,

  /// Silo's Jellyfin compatibility listener answered instead of the main Silo
  /// API (a `jellyfin_compat_endpoint` problem; Silo Android #1256).
  jellyfinCompatEndpoint,

  /// The server answered a sign-in call in a shape this app cannot read.
  malformedResponse,

  /// The approval or login did not name the signed-in account.
  missingAccount,

  /// `verify-pin` answered 429: too many attempts.
  pinRateLimited,

  /// `verify-pin` refused the request (a 4xx other than 429); [SiloSignInException.detail]
  /// carries the server's problem detail when it sent one.
  pinRefused,
}

/// A typed sign-in failure. [message] is for logs only; the UI maps [failure]
/// to a translated string and may show the server's [detail].
class SiloSignInException implements Exception {
  final SiloSignInFailure failure;
  final String? detail;
  final int? statusCode;
  const SiloSignInException(this.failure, {this.detail, this.statusCode});

  String get message => 'Silo sign-in failed: ${failure.name}${statusCode == null ? '' : ' (HTTP $statusCode)'}';

  @override
  String toString() => message;
}

/// Sign-in operations that run before a [SiloConnection] exists: probing a
/// server address, password and device-code login, listing profiles and
/// verifying a profile PIN. Uses the Silo v2 API only.
class SiloAuthService {
  SiloAuthService({required this.deviceId, this._clientFactory, this._headers});

  final String deviceId;
  final http.Client Function()? _clientFactory;
  SiloDeviceHeaders? _headers;

  /// Bound on best-effort calls made while leaving (cancel a code, log out).
  static const _bestEffortTimeout = Duration(seconds: 5);

  Future<SiloApi> _api(String baseUrl, {SiloTokens? tokens, String? profileId, String? profileToken}) async {
    final headers = _headers ??= await SiloDeviceHeaders.resolve(deviceId);
    return SiloApi(
      baseUrl: baseUrl,
      device: headers,
      tokens: tokens,
      profileId: profileId,
      profileToken: profileToken,
      client: _clientFactory?.call(),
    );
  }

  /// A client for one call on [signIn]'s session. A refresh it makes is
  /// written back to [signIn] before anyone else sees it, so a later call,
  /// the saved connection and a logout never use the spent refresh token.
  Future<SiloApi> _signInApi(SiloSignIn signIn, {void Function(SiloTokens tokens)? onTokensRefreshed}) async {
    final api = await _api(signIn.server.baseUrl, tokens: signIn.tokens);
    api.onTokensRefreshed = (tokens) {
      signIn.tokens = tokens;
      onTokensRefreshed?.call(tokens);
    };
    return api;
  }

  /// Silo's default listening port, tried last for a bare host.
  static const defaultPort = 8090;

  /// Candidate base URLs for what the user typed: an explicit scheme is kept;
  /// otherwise `https://` is tried before `http://`, and a bare host with no
  /// port also gets `http://host:8090`, as Silo's own apps do.
  static List<String> candidatesFor(String input) {
    final trimmed = canonicalizeBaseUrl(input.trim());
    if (trimmed.isEmpty) return const [];
    if (hasUrlScheme(trimmed)) return [_normalize(trimmed)];
    final candidates = [_normalize('https://$trimmed'), _normalize('http://$trimmed')];
    final parsed = Uri.tryParse('http://$trimmed');
    if (parsed != null && parsed.host.isNotEmpty && !parsed.hasPort) {
      candidates.add(_normalize(parsed.replace(port: defaultPort).toString()));
    }
    return candidates.toSet().toList();
  }

  /// Lower-case scheme and host; keep port, path prefix and query as typed.
  static String _normalize(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || uri.host.isEmpty) return url;
    return canonicalizeBaseUrl(uri.replace(scheme: uri.scheme.toLowerCase(), host: uri.host.toLowerCase()).toString());
  }

  /// Probe [input] and return the first candidate that is a Silo v2 server.
  /// Throws [SiloServerUnsupportedException] for a Silo server too old for
  /// the v2 API, and [MediaServerHttpException] when nothing answers.
  Future<SiloServerInfo> probe(String input) async {
    final candidates = candidatesFor(input);
    if (candidates.isEmpty) throw const MediaServerUrlException('Empty server address');
    final errors = <Object>[];
    for (final candidate in candidates) {
      try {
        return await _probeOne(candidate);
      } on SiloServerUnsupportedException {
        rethrow;
      } catch (e) {
        errors.add(e);
        appLogger.d('Silo probe failed for a candidate', error: e.runtimeType);
      }
    }
    final error = probeErrorToReport(errors);
    if (error is MediaServerException) throw error;
    if (error is SiloSignInException) throw error;
    throw MediaServerHttpException(type: MediaServerHttpErrorType.connectionError, message: 'Server unreachable');
  }

  /// Which of the candidates' [errors] (in [candidatesFor] order, https
  /// first) explains the failure best: the first one where something
  /// answered (an HTTP status, or an answer that was not Silo's), else the
  /// first one. A busy server behind https is not hidden by the plain-HTTP
  /// fallbacks that nothing listens on.
  @visibleForTesting
  static Object? probeErrorToReport(List<Object> errors) {
    for (final e in errors) {
      if (e is SiloSignInException || (e is MediaServerHttpException && e.statusCode != null)) return e;
    }
    return errors.firstOrNull;
  }

  static const _identityPath = '/api/v2/system/identity';

  /// The HTTPS address a proxy sends plain-HTTP [baseUrl] to, by where its
  /// identity read ended up ([answered]), or null to keep the typed one. Reads
  /// follow the redirect, but the sign-in POST stops at it, so the HTTPS
  /// address is the one to save (Silo Android #1376). Only the same host and
  /// path count.
  @visibleForTesting
  static String? secureAddressFor(String baseUrl, Uri? answered) {
    final typed = Uri.tryParse(baseUrl);
    if (typed == null || answered == null || typed.scheme != 'http' || answered.scheme != 'https') return null;
    if (answered.host.toLowerCase() != typed.host.toLowerCase()) return null;
    final base = typed.path.replaceFirst(RegExp(r'/+$'), '');
    if (answered.path != '$base$_identityPath') return null;
    return _normalize(
      Uri(scheme: 'https', host: answered.host, port: answered.hasPort ? answered.port : null, path: base).toString(),
    );
  }

  Future<SiloServerInfo> _probeOne(String baseUrl) async {
    final api = await _api(baseUrl);
    try {
      final info = await api.request('GET', '/api/v2/system/info', auth: false, timeout: probeTimeout);
      if (info.statusCode == 404 && info.data is String && (info.data as String).trim() == '404 page not found') {
        throw const SiloServerUnsupportedException('This Silo server is too old: update it to a release with API v2');
      }
      if (isJellyfinCompatAnswer(info.data)) {
        throw const SiloSignInException(SiloSignInFailure.jellyfinCompatEndpoint);
      }
      throwIfHttpError(info);
      final data = info.data;
      if (data is! Map || data['api_major'] == null) {
        throw const SiloSignInException(SiloSignInFailure.notSiloServer);
      }
      if (data['api_major'] != 2) {
        throw SiloServerUnsupportedException(
          'Unsupported Silo API version ${data['api_major']}',
          apiMajor: data['api_major'],
        );
      }
      final identityAnswer = await api.request('GET', _identityPath, profile: false, timeout: probeTimeout);
      throwIfHttpError(identityAnswer);
      final identity = identityAnswer.data;
      final serverId = identity is Map ? identity['server_id']?.toString() ?? '' : '';
      if (serverId.isEmpty) throw const SiloSignInException(SiloSignInFailure.notSiloServer);
      if (secureAddressFor(baseUrl, identityAnswer.effectiveUri) case final secure?) {
        try {
          final info = await _probeOne(secure);
          if (info.serverId == serverId) return info;
        } catch (e) {
          appLogger.d('Silo: the https address did not answer; keeping the typed one', error: e.runtimeType);
        }
      }
      // Independent, decorative or optional reads: in parallel, each bounded
      // like the probe itself so a stalled route cannot hang "Find server".
      final (name, (deviceLogin, sessionBinding), passwordLogin) = await (
        _serverName(api, baseUrl),
        _deviceCapability(api),
        _passwordLoginAvailable(api),
      ).wait;
      return SiloServerInfo(
        baseUrl: baseUrl,
        serverId: serverId,
        serverName: name,
        serverVersion: data['server_version']?.toString(),
        deviceLoginAvailable: deviceLogin,
        passwordLoginAvailable: passwordLogin,
        deviceSessionBinding: deviceLogin && sessionBinding,
      );
    } finally {
      api.close();
    }
  }

  /// Whether a `GET /api/v2/system/info` answer is Silo's Jellyfin
  /// compatibility listener refusing it (the `jellyfin_compat_endpoint`
  /// problem, Silo Android #1256 / silo-roku #181). Only the server's own
  /// answer counts: Silo's apps also read `/Branding/Configuration` on older
  /// servers, which is not part of API v2.
  @visibleForTesting
  static bool isJellyfinCompatAnswer(Object? data) {
    if (data is! Map) return false;
    final type = data['type'];
    if (type is String && type.split('/').last == 'jellyfin_compat_endpoint') return true;
    return data['code'] == 'jellyfin_compat_endpoint';
  }

  /// Bound on each probe call, so an address that accepts the connection but
  /// never answers fails over to the next candidate.
  static const probeTimeout = Duration(seconds: 8);

  /// Classify one address by `GET /api/v2/system/identity` for a phone's
  /// LAN sign-in (Silo's `ServerIdentityApi.probeIdentity`): its deployment
  /// identity, an older server (the legacy plain-text 404), or unreachable.
  /// Never throws.
  Future<SiloIdentityProbeResult> probeIdentity(String serverUrl) async {
    final base = normalizeSiloPairingUrl(serverUrl);
    if (base.isEmpty) return const SiloIdentityUnreachable();
    final SiloApi api;
    try {
      api = await _api(base);
    } catch (_) {
      return const SiloIdentityUnreachable();
    }
    try {
      final response = await api.request('GET', '/api/v2/system/identity', auth: false, timeout: probeTimeout);
      final data = response.data;
      if (response.statusCode == 200 && data is Map) {
        final id = data['server_id']?.toString().trim() ?? '';
        return id.isEmpty ? const SiloIdentityUnreachable() : SiloIdentityAnswer(id);
      }
      if (response.statusCode == 404 && data is String && data.trim() == '404 page not found') {
        return const SiloIdentityUnsupported();
      }
      return const SiloIdentityUnreachable();
    } catch (_) {
      return const SiloIdentityUnreachable();
    } finally {
      api.close();
    }
  }

  Future<String> _serverName(SiloApi api, String baseUrl) async {
    try {
      final response = await api.request('GET', '/api/v2/theme/branding', auth: false, timeout: probeTimeout);
      final data = response.data;
      if (response.statusCode == 200 && data is Map) {
        for (final key in const ['server_name', 'name', 'app_name', 'title']) {
          final value = data[key];
          if (value is String && value.trim().isNotEmpty) return value.trim();
        }
      }
    } catch (_) {
      // Branding is decorative.
    }
    return Uri.tryParse(baseUrl)?.host ?? 'Silo';
  }

  /// Whether device sign-in is available, and whether the server checks a
  /// phone session's binding (`session_binding`).
  Future<(bool, bool)> _deviceCapability(SiloApi api) async {
    try {
      final response = await api.request('GET', '/api/v2/auth/device/capability', auth: false, timeout: probeTimeout);
      final data = response.data;
      if (response.statusCode != 200 || data is! Map || data['state'] != 'available') return (false, false);
      return (true, data['session_binding'] == true);
    } catch (_) {
      return (false, false);
    }
  }

  Future<bool> _passwordLoginAvailable(SiloApi api) async {
    try {
      final response = await api.request('GET', '/api/v2/auth/providers', auth: false, timeout: probeTimeout);
      final data = response.data;
      if (response.statusCode == 200 && data is Map) {
        // Also honour a `credentials` provider (LDAP and the like), as Silo's
        // apps do for servers that predate `password_login`.
        final items = data['items'];
        final credentialsProvider = items is List && items.whereType<Map>().any((p) => p['mode'] == 'credentials');
        if (data['password_login'] is bool) return data['password_login'] as bool || credentialsProvider;
        if (credentialsProvider) return true;
      }
    } catch (_) {
      // Older servers lack the route; assume the password form works.
    }
    return true;
  }

  /// `POST /api/v2/auth/login`. Throws [MediaServerAuthException] with the
  /// server's message on refusal.
  Future<SiloSignIn> signInWithPassword(
    SiloServerInfo server, {
    required String username,
    required String password,
  }) async {
    final api = await _api(server.baseUrl);
    try {
      final response = await api.request(
        'POST',
        '/api/v2/auth/login',
        auth: false,
        body: {'username': username, 'password': password},
      );
      if (response.statusCode == 200) {
        final tokens = SiloTokens.fromJson(response.data);
        final account = SiloAccount.fromJson((response.data as Map)['user']);
        if (tokens != null && account != null) {
          return SiloSignIn(server: server, tokens: tokens, account: account, deviceId: deviceId);
        }
      }
      if (response.statusCode == 401 || response.statusCode == 403 || response.statusCode == 429) {
        throw MediaServerAuthException(
          siloProblemDetail(response.data) ?? 'Sign-in refused',
          statusCode: response.statusCode,
          display: siloProblemDetail(response.data),
        );
      }
      throwIfHttpError(response);
      throw const SiloSignInException(SiloSignInFailure.malformedResponse);
    } finally {
      api.close();
    }
  }

  /// `POST /api/v2/auth/device/start`, carrying [binding] (`binding`) when
  /// given; pass one only when [siloSessionBindingFor] allows it.
  Future<SiloDeviceCode> startDeviceLogin(SiloServerInfo server, {SiloDeviceLoginBinding? binding}) async {
    final api = await _api(server.baseUrl);
    try {
      final response = await api.send(
        'POST',
        '/api/v2/auth/device/start',
        auth: false,
        body: {
          'device_name': api.device.deviceName,
          'device_platform': api.device.platform,
          'binding': ?binding?.binding,
        },
      );
      final data = response.data;
      if (data is! Map || data['device_code'] is! String || data['user_code'] is! String) {
        throw const SiloSignInException(SiloSignInFailure.malformedResponse);
      }
      final interval = (data['interval'] as num?)?.toInt() ?? 5;
      final expiresIn = (data['expires_in'] as num?)?.toInt() ?? 900;
      final complete = data['verification_uri_complete'];
      return SiloDeviceCode(
        deviceCode: data['device_code'] as String,
        userCode: data['user_code'] as String,
        matchCode: data['match_code'] is String ? data['match_code'] as String : '',
        verificationUri: (data['verification_uri'] as String?) ?? '${server.baseUrl}/activate',
        verificationUriComplete: complete is String && complete.isNotEmpty ? complete : null,
        // Local clock from `expires_in`, so a skewed device clock cannot
        // expire the code before it is shown.
        expiresAt: clock.now().add(Duration(seconds: expiresIn)),
        lifetime: Duration(seconds: expiresIn),
        serverExpiresAt: DateTime.tryParse(data['expires_at']?.toString() ?? ''),
        interval: Duration(seconds: interval.clamp(1, 30)),
      );
    } finally {
      api.close();
    }
  }

  /// `POST /api/v2/auth/device/poll`. Transport failures, 5xx and 429 throw so
  /// the caller can back off; a vanished request (404 or another 4xx,
  /// `expired`/`consumed`/`canceled`) reports [SiloDevicePollStatus.gone], a
  /// declined one [SiloDevicePollStatus.denied]. With [binding] the poll
  /// carries its `binding_secret`; a 403 `device_binding_mismatch` is
  /// [SiloDevicePollStatus.bindingRefused].
  Future<SiloDevicePollResult> pollDeviceLogin(
    SiloServerInfo server,
    SiloDeviceCode code, {
    SiloDeviceLoginBinding? binding,
  }) async {
    final api = await _api(server.baseUrl);
    try {
      final response = await api.request(
        'POST',
        '/api/v2/auth/device/poll',
        auth: false,
        body: {'device_code': code.deviceCode, 'binding_secret': ?binding?.secret},
      );
      if (response.statusCode == 429 || response.statusCode >= 500) throwIfHttpError(response);
      final data = response.data;
      if (response.statusCode == 403 && siloProblemCode(data) == siloDeviceBindingMismatchCode) {
        appLogger.i('[silo-pair] the server refused the session binding');
        return const SiloDevicePollResult(status: SiloDevicePollStatus.bindingRefused);
      }
      if (response.statusCode != 200 || data is! Map) {
        return const SiloDevicePollResult(status: SiloDevicePollStatus.gone);
      }
      final pollAfter = (data['poll_after'] as num?)?.toInt();
      final expiresAt = DateTime.tryParse(data['expires_at']?.toString() ?? '');
      switch (data['status']) {
        case 'pending':
          return SiloDevicePollResult(
            status: SiloDevicePollStatus.pending,
            pollAfter: pollAfter == null ? null : Duration(seconds: pollAfter.clamp(1, 30)),
            opened: data['opened'] == true,
            expiresAt: expiresAt,
          );
        case 'approved':
          final tokensJson = data['tokens'];
          final tokens = SiloTokens.fromJson(tokensJson);
          final account = tokensJson is Map ? SiloAccount.fromJson(tokensJson['user']) : null;
          if (tokens == null) return const SiloDevicePollResult(status: SiloDevicePollStatus.failed);
          final profileId = data['profile_id'];
          final profileToken = data['profile_token'];
          return SiloDevicePollResult(
            status: SiloDevicePollStatus.approved,
            tokens: tokens,
            account: account,
            profileId: profileId is String && profileId.isNotEmpty ? profileId : null,
            profileToken: profileToken is String && profileToken.isNotEmpty ? profileToken : null,
          );
        case 'denied':
          return const SiloDevicePollResult(status: SiloDevicePollStatus.denied);
        case 'expired' || 'consumed' || 'canceled' || 'cancelled':
          return const SiloDevicePollResult(status: SiloDevicePollStatus.gone);
        default:
          appLogger.w('Silo device poll: unknown status ${data['status']}');
          return const SiloDevicePollResult(status: SiloDevicePollStatus.failed);
      }
    } finally {
      api.close();
    }
  }

  /// `POST /api/v2/auth/device/cancel`. Best effort; a 404 is harmless.
  Future<void> cancelDeviceLogin(SiloServerInfo server, SiloDeviceCode code) async {
    try {
      final api = await _api(server.baseUrl);
      try {
        await api.request(
          'POST',
          '/api/v2/auth/device/cancel',
          auth: false,
          body: {'device_code': code.deviceCode},
          timeout: _bestEffortTimeout,
        );
      } finally {
        api.close();
      }
    } catch (_) {
      // Leaving the screen must not fail on a cancel.
    }
  }

  /// `POST /api/v2/auth/logout`: revoke a session that will not be kept (the
  /// person left the screen or changed server after signing in, before a
  /// connection was saved). Best effort and bounded.
  Future<void> logout(SiloServerInfo server, SiloTokens tokens) async {
    try {
      final api = await _api(server.baseUrl, tokens: tokens);
      try {
        await api.request('POST', '/api/v2/auth/logout', profile: false, timeout: _bestEffortTimeout);
      } finally {
        api.close();
      }
    } catch (_) {
      // Leaving the screen must not fail on a logout.
    }
  }

  /// Finish a device-code approval: resolve the account when the poll did
  /// not include it.
  Future<SiloSignIn> completeDeviceLogin(SiloServerInfo server, SiloDevicePollResult result) async {
    var tokens = result.tokens!;
    var account = result.account;
    if (account == null) {
      final api = await _api(server.baseUrl, tokens: tokens);
      try {
        account = SiloAccount.fromJson(await api.getJson('/api/v2/account/me', profile: false));
      } finally {
        // A refresh during the read rotated the pair: keep the live one.
        tokens = api.tokens ?? tokens;
        api.close();
      }
    }
    if (account == null) throw const SiloSignInException(SiloSignInFailure.missingAccount);
    return SiloSignIn(
      server: server,
      tokens: tokens,
      account: account,
      deviceId: deviceId,
      presetProfileId: result.profileId,
      presetProfileToken: result.profileToken,
    );
  }

  /// The calls "Choose a new password" makes for [signIn] when its account
  /// holds a temporary password (`fetchProfiles` threw
  /// [SiloPasswordChangeRequiredException]). Every rotated token pair is
  /// written to [SiloSignIn.tokens] and passed to [onTokensRefreshed]: the
  /// old pair is dead once it fires. The caller closes the session.
  Future<SiloTemporaryPasswordSession> temporaryPasswordSession(
    SiloSignIn signIn, {
    void Function(SiloTokens tokens)? onTokensRefreshed,
  }) async {
    final api = await _signInApi(signIn, onTokensRefreshed: onTokensRefreshed);
    return SiloTemporaryPasswordSession(api);
  }

  /// `GET /api/v2/profiles` for a fresh sign-in. Throws
  /// [SiloPasswordChangeRequiredException] for an account holding a temporary
  /// password.
  Future<List<SiloProfile>> fetchProfiles(SiloSignIn signIn) async {
    final api = await _signInApi(signIn);
    try {
      final data = await api.getJson('/api/v2/profiles', profile: false);
      final items = data['items'];
      if (items is! List) return const [];
      return items.map(SiloProfile.fromJson).nonNulls.map((p) {
        final avatar = p.avatarUrl;
        return avatar == null
            ? p
            : SiloProfile(
                id: p.id,
                name: p.name,
                avatarUrl: api.resolveUrl(avatar),
                hasPin: p.hasPin,
                isChild: p.isChild,
                isPrimary: p.isPrimary,
              );
      }).toList();
    } finally {
      api.close();
    }
  }

  /// `POST /api/v2/profiles/{id}/verify-pin`. Returns the profile token, or
  /// `null` when the PIN is wrong (200 without `valid: true`). Any other
  /// refusal throws [SiloSignInException] with the server's problem detail
  /// ([SiloSignInFailure.pinRateLimited] for 429, [SiloSignInFailure.pinRefused]
  /// for another 4xx); 5xx and transport errors throw [MediaServerHttpException].
  Future<String?> verifyPin(SiloSignIn signIn, SiloProfile profile, String pin) async {
    final api = await _signInApi(signIn);
    try {
      final response = await api.request(
        'POST',
        '/api/v2/profiles/${Uri.encodeComponent(profile.id)}/verify-pin',
        profile: false,
        body: {'pin': pin},
      );
      final status = response.statusCode;
      if (status == 429) {
        throw SiloSignInException(
          SiloSignInFailure.pinRateLimited,
          detail: siloProblemDetail(response.data),
          statusCode: status,
        );
      }
      if (status >= 500) throwIfHttpError(response);
      if (status < 200 || status >= 300) {
        throw SiloSignInException(
          SiloSignInFailure.pinRefused,
          detail: siloProblemDetail(response.data),
          statusCode: status,
        );
      }
      final data = response.data;
      if (data is Map && data['valid'] == true) {
        final token = data['profile_token'];
        if (token is String && token.isNotEmpty) return token;
      }
      return null;
    } finally {
      api.close();
    }
  }

  /// Build the persisted connection for [signIn] acting as [profile].
  SiloConnection buildConnection(SiloSignIn signIn, SiloProfile profile, {String? profileToken}) {
    final now = DateTime.now();
    return SiloConnection(
      id: SiloConnection.compoundId(serverId: signIn.server.serverId, userId: signIn.account.id, profileId: profile.id),
      baseUrl: signIn.server.baseUrl,
      serverName: signIn.server.serverName,
      serverId: signIn.server.serverId,
      userId: signIn.account.id,
      userName: signIn.account.username,
      isAdministrator: signIn.account.isAdministrator,
      accessToken: signIn.tokens.accessToken,
      refreshToken: signIn.tokens.refreshToken,
      accessTokenExpiresAt: signIn.tokens.expiresAt,
      accessTokenLifetimeSeconds: signIn.tokens.lifetimeSeconds,
      deviceId: signIn.deviceId,
      profileId: profile.id,
      profileName: profile.name.isEmpty ? signIn.account.username : profile.name,
      profileAvatarUrl: profile.avatarUrl,
      profileToken: profileToken ?? (profile.id == signIn.presetProfileId ? signIn.presetProfileToken : null),
      profileHasPin: profile.hasPin,
      createdAt: now,
      lastAuthenticatedAt: now,
    );
  }
}

/// Whether [baseUrl] is plain HTTP: the password, sign-in and tokens would
/// travel unencrypted, so the sign-in screen asks first (as Silo's apps do).
bool siloUsesPlainHttp(String baseUrl) => Uri.tryParse(baseUrl.trim())?.scheme.toLowerCase() == 'http';

/// `host[:port]` of [baseUrl], for messages.
String siloHostLabel(String baseUrl) {
  final uri = Uri.tryParse(baseUrl);
  if (uri == null || uri.host.isEmpty) return baseUrl;
  return uri.hasPort ? '${uri.host}:${uri.port}' : uri.host;
}
