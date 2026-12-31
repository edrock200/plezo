import 'dart:async';
import 'dart:collection';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;
import 'package:uuid/uuid.dart';

import '../../connection/connection.dart';
import '../../exceptions/media_server_exceptions.dart';
import '../../i18n/strings.g.dart';
import '../../media/chapter_marker_classifier.dart';
import '../../media/seek_reanchor.dart';
import '../../media/artist_discography.dart';
import '../../media/download_resolution.dart';
import '../../media/home_watch_state.dart';
import '../../media/ids.dart';
import '../../media/library_change_event.dart';
import '../../media/library_filter_result.dart';
import '../../media/library_genre.dart';
import '../../media/library_query.dart';
import '../../media/live_tv_support.dart';
import '../../media/lyrics.dart';
import '../../media/media_backend.dart';
import '../../media/media_file_info.dart';
import '../../media/media_filter.dart';
import '../../media/media_hub.dart';
import '../../media/media_item.dart';
import '../../media/media_kind.dart';
import '../../media/media_library.dart';
import '../../media/media_person.dart';
import '../../media/media_playlist.dart';
import '../../media/media_server_client.dart';
import '../../media/media_sort.dart';
import '../../media/media_source_info.dart';
import '../../media/playback_report_metadata.dart';
import '../../media/remote_trailer.dart';
import '../../media/server_capabilities.dart';
import '../../models/livetv_channel.dart';
import '../../models/livetv_program.dart';
import '../../models/transcode_quality_preset.dart';
import '../../mpv/mpv.dart';
import '../../utils/app_logger.dart';
import '../../utils/external_ids.dart';
import '../../utils/global_key_utils.dart';
import '../../utils/log_redaction_manager.dart';
import '../../utils/media_server_http_client.dart';
import '../../utils/url_utils.dart';
import '../../utils/watch_state_notifier.dart';
import '../api_cache.dart';
import '../connectivity_probe.dart';
import '../../utils/connectivity_link_type.dart';
import '../download_artwork_helpers.dart';
import '../playback_initialization_types.dart';
import '../scrub_preview_source.dart';
import 'silo_api.dart';
import 'silo_api_cache.dart';
import 'silo_end_credits.dart';
import 'silo_audiobook.dart';
import 'silo_card_overlay_store.dart';
import 'silo_card_overlays.dart';
import 'silo_collection_cards.dart';
import 'silo_discover.dart';
import 'silo_home_events.dart';
import 'silo_download_registry.dart';
import 'silo_managed_downloads.dart';
import 'silo_section_titles.dart';
import 'silo_session_end.dart';
import 'silo_stream_auth.dart';
import 'silo_live_subtitles.dart';
import 'silo_mappers.dart';
import 'silo_version_selector.dart';
import 'silo_calendar.dart';
import 'silo_playback_caps.dart';
import 'silo_letter_index.dart';
import 'silo_library_scope.dart';
import 'silo_series_track_choices.dart';
import 'silo_requests.dart';
import 'silo_memberships.dart';
import 'silo_next_up_prompt.dart';
import 'silo_personal_collections.dart';
import 'silo_personal_lists.dart';
import 'silo_episode_range.dart';
import 'silo_sort_options.dart';
import 'silo_subtitles.dart';
import 'silo_track_prefs.dart';
import 'silo_trickplay.dart';
import '../source_track_pick_sink.dart';

part 'silo_client_audiobooks.dart';
part 'silo_client_playback.dart';
part 'silo_client_subtitles.dart';
part 'silo_client_track_prefs.dart';
part 'silo_client_requests.dart';
part 'silo_client_downloads.dart';

/// [MediaServerClient] for a Silo server, spoken over the `/api/v2` REST
/// contract only (the same surface Silo's Android TV app and the Siku Roku
/// port use).
///
/// One client is one [SiloConnection]: an account signed in on one server,
/// acting as one Silo profile. Every content request carries that profile's
/// `X-Profile-Id` (and `X-Profile-Token` for a PIN-locked one).
///
/// Silo paginates with opaque cursors while Plezy pages by offset, so the
/// client remembers the cursor that reaches each offset of a query and walks
/// forward when asked for one it has not seen.
class SiloClient
    with MediaServerCacheMixin, _SiloPlaybackMethods, _SiloSubtitleMethods, _SiloTrackPrefsMethods, _SiloDownloadMethods
    implements
        MediaServerClient,
        ScopedMediaServerClient,
        GracefullyCloseable,
        RemoteTrailerClient,
        DeferredDownloadSubtitles,
        DownloadCompletionRecorder,
        PersonalRecommendationsClient,
        HomeWatchStateClient,
        CollectionRowClient,
        MembershipListsClient,
        PlaybackSessionRestartGuard,
        SeekReanchorSupport,
        SourceTrackPickClient,
        UnplayedSessionClient {
  SiloClient._({required this._connection, required this._api});

  /// How long a session held for a seek's reload waits for its
  /// `seek_reanchor` replan before it is stopped after all.
  @visibleForTesting
  static Duration reanchorHoldTimeout = const Duration(seconds: 30);

  /// Build a client for [connection]. Network I/O stays lazy.
  static Future<SiloClient> create(SiloConnection connection, {http.Client? httpClient}) async {
    final headers = await SiloDeviceHeaders.resolve(connection.deviceId);
    return _build(connection, headers, httpClient);
  }

  @visibleForTesting
  static SiloClient forTesting(
    SiloConnection connection, {
    required SiloDeviceHeaders headers,
    http.Client? httpClient,
  }) => _build(connection, headers, httpClient);

  static SiloClient _build(SiloConnection connection, SiloDeviceHeaders headers, http.Client? httpClient) {
    _registerDiagnostics(connection);
    final api = SiloApi(
      baseUrl: connection.baseUrl,
      device: headers,
      tokens: SiloTokens(
        accessToken: connection.accessToken,
        refreshToken: connection.refreshToken,
        expiresAt: connection.accessTokenExpiresAt,
        lifetimeSeconds: connection.accessTokenLifetimeSeconds,
      ),
      profileId: connection.profileId,
      profileToken: connection.profileToken,
      client: httpClient,
    );
    final client = SiloClient._(connection: connection, api: api);
    api.onTokensRefreshed = client._handleTokensRefreshed;
    api.onSessionExpired = () => client._sessionExpired = true;
    api.onServerUnreachable = () => client.onServerUnreachable?.call();
    SiloManagedDownloads.instance.attach(
      connection.id,
      client._downloadRegistry,
      isOffline: () => client._offlineMode || client._sessionExpired,
    );
    return client;
  }

  static void _registerDiagnostics(SiloConnection connection) {
    // The pair rotates on every refresh: its own ring, so it never evicts
    // another server's long-lived token (see registerRotatingToken).
    LogRedactionManager.registerRotatingToken(connection.accessToken);
    LogRedactionManager.registerRotatingToken(connection.refreshToken);
    LogRedactionManager.registerToken(connection.profileToken);
    LogRedactionManager.registerServerUrl(connection.baseUrl);
  }

  SiloConnection _connection;
  @override
  SiloConnection get connection => _connection;

  @override
  final SiloApi _api;

  bool _offlineMode = false;
  bool _sessionExpired = false;

  /// Every refresh token this client has held. Refresh tokens rotate, so a
  /// connection row read before a rotation was persisted carries an older
  /// one; it still describes this same live session.
  late final Set<String> _knownRefreshTokens = {_connection.refreshToken};

  /// Whether [refreshToken] belongs to this client's login session (current
  /// or rotated away from).
  bool ownsRefreshToken(String refreshToken) => _knownRefreshTokens.contains(refreshToken);

  /// Persists connection changes (rotated tokens, admin role, profile picture). Wired by
  /// `MultiServerManager`.
  FutureOr<void> Function(SiloConnection connection)? onConnectionUpdated;

  /// Take over the login session of [previous], the client this one
  /// replaces: its current token pair (newer than a connection row read
  /// before a rotation was persisted) and every refresh token it has held,
  /// so a later re-bind with one of those is still recognised as this
  /// session. Call before the first request.
  void inheritSession(SiloClient previous) {
    _knownRefreshTokens.addAll(previous._knownRefreshTokens);
    // Series track picks the previous client had not sent yet are this
    // login session's (the same Silo profile): they go out from here.
    _trackChoices.adopt(previous._trackChoices.takePending());
    final current = previous.connection;
    if (current.refreshToken != _connection.refreshToken) adoptTokens(current);
  }

  /// Use the token pair in [rotated], which another client of this login
  /// session obtained by refreshing (Silo refresh tokens are single-use, so
  /// the pair this client holds is dead). Does not call [onConnectionUpdated].
  void adoptTokens(SiloConnection rotated) {
    LogRedactionManager.registerRotatingToken(rotated.accessToken);
    LogRedactionManager.registerRotatingToken(rotated.refreshToken);
    _knownRefreshTokens.add(rotated.refreshToken);
    _sessionExpired = false;
    _api.replaceTokens(
      SiloTokens(
        accessToken: rotated.accessToken,
        refreshToken: rotated.refreshToken,
        expiresAt: rotated.accessTokenExpiresAt,
        lifetimeSeconds: rotated.accessTokenLifetimeSeconds,
      ),
    );
    _connection = _connection.copyWith(
      accessToken: rotated.accessToken,
      refreshToken: rotated.refreshToken,
      accessTokenExpiresAt: rotated.accessTokenExpiresAt,
      accessTokenLifetimeSeconds: rotated.accessTokenLifetimeSeconds,
    );
    streamAuth.tokensChanged();
  }

  /// Keeps a playing stream's `Authorization` header valid (see
  /// [SiloStreamAuth]); the video player holds it while a Silo stream plays.
  late final SiloStreamAuth streamAuth = SiloStreamAuth(api: _api, headers: () => streamHeaders);

  /// Called when requests suggest the server is down or the login is gone
  /// (see [SiloApi.onServerUnreachable]), and on a backed-off schedule while
  /// [checkHealth] keeps finding the server offline. `MultiServerManager`
  /// confirms it with [checkHealth]; the schedule is how an offline server is
  /// noticed coming back. The probe itself never calls this directly: the
  /// manager starts it and reads its answer, and calling back at once made
  /// the manager probe again every few seconds for as long as the server was
  /// down.
  void Function()? onServerUnreachable;

  /// First wait before an offline server is checked again; doubles after
  /// each re-check up to [offlineRecheckMaxDelay].
  static const offlineRecheckBaseDelay = Duration(seconds: 30);
  static const offlineRecheckMaxDelay = Duration(minutes: 10);

  Timer? _offlineRecheck;
  int _offlineRechecks = 0;
  bool _closed = false;

  /// The wait before the next offline re-check.
  @visibleForTesting
  Duration get offlineRecheckDelay {
    final seconds = offlineRecheckBaseDelay.inSeconds * (1 << math.min(_offlineRechecks, 10));
    return Duration(seconds: math.min(seconds, offlineRecheckMaxDelay.inSeconds));
  }

  void _scheduleOfflineRecheck() {
    if (_closed) return;
    _offlineRecheck?.cancel();
    _offlineRecheck = Timer(offlineRecheckDelay, () {
      _offlineRecheck = null;
      if (_closed || _offlineMode) return;
      _offlineRechecks++;
      onServerUnreachable?.call();
    });
  }

  void _cancelOfflineRecheck() {
    _offlineRecheck?.cancel();
    _offlineRecheck = null;
    _offlineRechecks = 0;
  }

  /// Revoke this login session on the server (`POST /auth/logout`). Best
  /// effort: used when the connection is removed, so it never throws and
  /// gives up after [timeout].
  Future<void> logout({Duration timeout = const Duration(seconds: 5)}) async {
    try {
      final response = await _api
          .request('POST', '/api/v2/auth/logout', profile: false, timeout: timeout)
          .timeout(timeout * 2);
      appLogger.d('Silo: logout answered ${response.statusCode}');
    } catch (e) {
      appLogger.d('Silo: logout failed', error: e.runtimeType);
    }
  }

  Future<void> _handleTokensRefreshed(SiloTokens tokens) async {
    LogRedactionManager.registerRotatingToken(tokens.accessToken);
    LogRedactionManager.registerRotatingToken(tokens.refreshToken);
    _sessionExpired = false;
    _knownRefreshTokens.add(tokens.refreshToken);
    _connection = _connection.copyWith(
      accessToken: tokens.accessToken,
      refreshToken: tokens.refreshToken,
      accessTokenExpiresAt: tokens.expiresAt,
      accessTokenLifetimeSeconds: tokens.lifetimeSeconds,
    );
    streamAuth.tokensChanged();
    await onConnectionUpdated?.call(_connection);
  }

  @override
  SiloMappingContext get _ctx =>
      SiloMappingContext(serverId: serverId, serverName: serverName, resolveUrl: _api.resolveUrl);

  // ---------------------------------------------------------------------------
  // Identity
  // ---------------------------------------------------------------------------

  @override
  ServerId get serverId => ServerId(connection.serverId);

  @override
  String get scopedServerId => connection.id;

  @override
  String? get serverName => connection.serverName;

  @override
  MediaBackend get backend => MediaBackend.silo;

  @override
  ServerCapabilities get capabilities => ServerCapabilities.silo;

  @override
  final Object authenticationSessionId = Object();

  @override
  LibraryEventChannel? createLibraryEventChannel() => null;

  @override
  void close() {
    _trackChoices.close();
    SiloManagedDownloads.instance.detach(connection.id, _downloadRegistry);
    _markClosed();
    _api.close();
  }

  @override
  Future<void> closeGracefully({Duration drainTimeout = const Duration(seconds: 2)}) async {
    SiloManagedDownloads.instance.detach(connection.id, _downloadRegistry);
    _markClosed();
    // Queued series track picks go out first (a successor that inherited the
    // session has already taken them): closing the API aborts what is still
    // on the wire.
    await _trackChoices.closeGracefully(timeout: drainTimeout);
    await _api.closeGracefully(drainTimeout: drainTimeout);
  }

  void _markClosed() {
    _closed = true;
    _cancelOfflineRecheck();
    streamAuth.close();
    if (_cardOverlaysCreated) cardOverlays.dispose();
  }

  @override
  bool get isOfflineMode => _offlineMode;

  @override
  void setOfflineMode(bool offline) => _offlineMode = offline;

  @override
  ApiCache get cache => SiloApiCache.instance;

  SiloApiCache? get _siloCache {
    try {
      return SiloApiCache.instance;
    } catch (_) {
      return null;
    }
  }

  /// Authenticated round-trip on `/api/v2/account/me`, which needs no
  /// profile. A refused refresh (signed out elsewhere, session expired)
  /// surfaces as [HealthStatus.authError].
  @override
  Future<HealthStatus> checkHealth() async {
    final status = await _probeHealth();
    if (status == HealthStatus.offline) {
      _scheduleOfflineRecheck();
    } else {
      _cancelOfflineRecheck();
    }
    return status;
  }

  DateTime? _profilePictureReadAt;

  /// Read this profile's picture link again, at most once an hour while the
  /// server answers. Silo signs the links of uploaded and farm pictures
  /// (silo-android #1461) and they expire, so the one saved at sign-in would
  /// leave the profile on its initials; it also follows a changed picture. An
  /// empty link is a profile whose picture was removed.
  Future<void> _refreshProfilePicture() async {
    final readAt = _profilePictureReadAt;
    if (readAt != null && DateTime.now().difference(readAt) < const Duration(hours: 1)) return;
    _profilePictureReadAt = DateTime.now();
    try {
      final data = await _api.getJson('/api/v2/profiles', profile: false, timeout: const Duration(seconds: 10));
      for (final row in _itemsOf(data)) {
        if (row['id']?.toString() != _connection.profileId) continue;
        final link = row['avatar_url'];
        final url = link is String && link.isNotEmpty ? _api.resolveUrl(link) : '';
        if (url == (_connection.profileAvatarUrl ?? '')) return;
        _connection = _connection.copyWith(profileAvatarUrl: url);
        await onConnectionUpdated?.call(_connection);
        return;
      }
    } catch (e) {
      // The saved picture stays; the next health check asks again.
      _profilePictureReadAt = null;
      appLogger.d('SiloClient: profile picture not refreshed', error: e.runtimeType);
    }
  }

  Future<HealthStatus> _probeHealth() async {
    try {
      final response = await _api.request(
        'GET',
        '/api/v2/account/me',
        profile: false,
        timeout: const Duration(seconds: 10),
        reportUnreachable: false,
      );
      if (response.statusCode == 200) {
        _sessionExpired = false;
        final data = response.data;
        if (data is Map) {
          final isAdmin = data['role'] == 'admin';
          if (isAdmin != _connection.isAdministrator) {
            _connection = _connection.copyWith(isAdministrator: isAdmin);
            try {
              await onConnectionUpdated?.call(_connection);
            } catch (e, st) {
              appLogger.w('Failed to persist Silo connection update', error: e, stackTrace: st);
            }
          }
        }
        unawaited(_refreshProfilePicture());
        return HealthStatus.online;
      }
      // Only a refused refresh means the user must sign in again. A 401
      // whose refresh failed for a passing reason (no network, a 5xx, a
      // proxy page) reads as offline and is retried by the next check.
      if (_sessionExpired || (response.statusCode == 401 && (_api.tokens?.refreshToken ?? '').isEmpty)) {
        return HealthStatus.authError;
      }
      if (response.statusCode == 403) return HealthStatus.accessDenied;
      return HealthStatus.offline;
    } on MediaServerHttpException catch (e) {
      if (_sessionExpired) return HealthStatus.authError;
      if (e.statusCode == 403) return HealthStatus.accessDenied;
      return HealthStatus.offline;
    } catch (_) {
      return HealthStatus.offline;
    }
  }

  @override
  Future<String?> getMachineIdentifier() async {
    try {
      final data = await _api.getJson('/api/v2/system/identity', profile: false);
      return data['server_id']?.toString() ?? connection.serverId;
    } catch (e) {
      appLogger.w('SiloClient: getMachineIdentifier failed', error: e.runtimeType);
      return connection.serverId;
    }
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  static String _seg(String id) => Uri.encodeComponent(id);

  static const _imageSize = 'medium';

  /// GET [path] through the cache-fallback helper, returning the JSON object.
  Future<Map<String, dynamic>?> _cachedGet(
    String path, {
    Map<String, dynamic>? query,
    AbortController? abort,
    Duration? timeout,
    void Function()? onCacheFallback,
  }) {
    // `item_limit` depends on a capability read that fails offline, so it
    // stays out of the key: an offline Home still finds the cached rows.
    final keyQuery = query == null ? null : (Map.of(query)..remove('item_limit'));
    final cacheKey = keyQuery == null || keyQuery.isEmpty ? path : '$path?${encodeQueryParameters(keyQuery)}';
    return fetchWithCacheFallback<Map<String, dynamic>>(
      cacheKey: cacheKey,
      networkCall: () => _api.request('GET', path, query: query, abort: abort, timeout: timeout),
      parseCache: (data) => data is Map<String, dynamic> ? data : null,
      parseResponse: (response) => response.data is Map<String, dynamic> ? response.data as Map<String, dynamic> : null,
      shouldFallback: (error) {
        final fallback = error is MediaServerHttpException && error.isTransient;
        if (fallback) onCacheFallback?.call();
        return fallback;
      },
    );
  }

  List<Map<String, dynamic>> _itemsOf(Map<String, dynamic>? data, [String key = 'items']) {
    final list = data?[key];
    return list is List ? list.whereType<Map<String, dynamic>>().toList() : const [];
  }

  // ---------------------------------------------------------------------------
  // Cursor paging
  // ---------------------------------------------------------------------------

  /// (query signature, page size) → cursors. Silo binds cursors to the page
  /// size, so each size keeps its own. Bounded LRU.
  final LinkedHashMap<String, _SiloCursorState> _cursors = LinkedHashMap();
  static const _maxCursorQueries = 64;

  /// Fetch [limit] rows at [offset] of the cursor-paginated `GET /api/v2/catalog`.
  /// [params] must be identical for every page of one listing.
  ///
  /// An adjacent page reuses the previous page's `next_cursor`; any other
  /// offset jumps there with the listing's `window_cursor` and `seek`, so
  /// distant pages never walk the pages before them.
  Future<({List<Map<String, dynamic>> items, int? total, bool hasMore})> _pageAt(
    String path,
    Map<String, dynamic> params, {
    required int offset,
    required int limit,
    AbortController? abort,
  }) async {
    final pageLimit = limit.clamp(1, 200);
    final signature =
        '$path?${encodeQueryParameters(Map.fromEntries(params.entries.toList()..sort((a, b) => a.key.compareTo(b.key))))}'
        '#$pageLimit';
    try {
      return await _pageAtOnce(path, params, signature, offset: offset, limit: pageLimit, abort: abort);
    } on MediaServerHttpException catch (e) {
      // The listing changed under its cursors (or a search window expired):
      // restart the query once.
      if (e.statusCode != 400 || siloProblemCode(e.responseData) != 'invalid_cursor') rethrow;
      _cursors.remove(signature);
      return _pageAtOnce(path, params, signature, offset: offset, limit: pageLimit, abort: abort);
    }
  }

  Future<({List<Map<String, dynamic>> items, int? total, bool hasMore})> _pageAtOnce(
    String path,
    Map<String, dynamic> params,
    String signature, {
    required int offset,
    required int limit,
    AbortController? abort,
  }) async {
    final state = _cursors.remove(signature) ?? _SiloCursorState();
    _cursors[signature] = state;
    while (_cursors.length > _maxCursorQueries) {
      _cursors.remove(_cursors.keys.first);
    }

    Future<({List<Map<String, dynamic>> items, int? total, bool hasMore})> fetch(
      int start, {
      String? cursor,
      int? seek,
    }) async {
      abort?.throwIfAborted();
      // A seek into a list whose exact size is already known skips the
      // count (Silo Android #888): the server need not total the list again
      // for every jump. The window cursor's scope ignores `skip_total`.
      final knownTotal = seek != null ? state.exactTotal : null;
      final query = {
        ...params,
        'limit': limit,
        'cursor': ?cursor,
        'seek': ?seek,
        if (knownTotal != null) 'skip_total': 'true',
      };
      final response = await _api.send('GET', path, query: query, abort: abort);
      final data = response.data is Map<String, dynamic> ? response.data as Map<String, dynamic> : null;
      final page = data?['page'];
      final hasMore = page is Map && page['has_more'] == true;
      final next = page is Map ? page['next_cursor'] as String? : null;
      final window = data?['window_cursor'] as String?;
      if (window != null && window.isNotEmpty) state.window = window;
      final items = _itemsOf(data);
      if (hasMore && next != null && next.isNotEmpty) state.next[start + items.length] = next;
      final total = (data?['total'] as num?)?.toInt();
      if (knownTotal != null) return (items: items, total: knownTotal, hasMore: hasMore);
      if (total != null && data?['total_exact'] == true) state.exactTotal = total;
      return (items: items, total: total, hasMore: hasMore);
    }

    if (offset <= 0) return fetch(0);
    if (state.next[offset] case final cursor?) return fetch(offset, cursor: cursor);
    if (state.window == null) {
      final first = await fetch(0);
      if (!first.hasMore) {
        return (items: const <Map<String, dynamic>>[], total: first.total ?? first.items.length, hasMore: false);
      }
      if (state.next[offset] case final cursor?) return fetch(offset, cursor: cursor);
    }
    if (state.window case final window?) return fetch(offset, cursor: window, seek: offset);

    // No window cursor (older server): walk forward page by page.
    var start = state.next.keys.where((k) => k < offset).fold<int>(0, (a, b) => b > a ? b : a);
    while (true) {
      final cursor = state.next[start];
      if (cursor == null) return (items: const <Map<String, dynamic>>[], total: null, hasMore: false);
      final page = await fetch(start, cursor: cursor);
      if (start + page.items.length > offset || !page.hasMore || page.items.isEmpty) {
        final skip = (offset - start).clamp(0, page.items.length);
        return (items: page.items.sublist(skip), total: page.total, hasMore: page.hasMore);
      }
      start += page.items.length;
    }
  }

  LibraryPage<MediaItem> _libraryPage(
    ({List<Map<String, dynamic>> items, int? total, bool hasMore}) page, {
    required int offset,
    required int limit,
    String? libraryId,
    String? libraryTitle,
    String? openInLibrary,
  }) {
    final items = _openingIn(
      SiloMappers.items(page.items, _ctx, libraryId: libraryId, libraryTitle: libraryTitle),
      openInLibrary,
    );
    final total = page.total ?? (page.hasMore ? offset + page.items.length + 1 : offset + page.items.length);
    return LibraryPage(items: items, totalCount: total, offset: offset);
  }

  // ---------------------------------------------------------------------------
  // Libraries and browse
  // ---------------------------------------------------------------------------

  final Map<String, String> _libraryTitles = {};

  /// Libraries whose `box_sets_enabled` was true in the last library list
  /// (Silo Android #646). Servers without box sets never send the flag, so
  /// nothing below asks them for box sets.
  Set<String> _boxSetLibraryIds = const {};

  /// The libraries Plezilo shows this profile (video and audiobooks; never
  /// e-books, music or podcasts), from the last library list; null until one
  /// was read. A Home row of collections shows a server collection only when
  /// its library is one of these.
  Set<String>? _shownLibraryIds;

  @override
  Future<List<MediaLibrary>> fetchLibraries() async {
    final data = await _cachedGet('/api/v2/user/libraries');
    final libraries = <MediaLibrary>[];
    final boxSetLibraries = <String>{};
    final shown = <String>{};
    for (final json in _itemsOf(data)) {
      // Video and audiobook libraries only: music has no item types in the
      // v2 contract, and reading/podcast libraries have no Plezy surface.
      if (!SiloMappers.isShownLibraryType(json['type'] as String?)) continue;
      final library = SiloMappers.library(json, _ctx);
      if (library == null) continue;
      _libraryTitles[library.id] = library.title;
      if (json['box_sets_enabled'] == true) boxSetLibraries.add(library.id);
      shown.add(library.id);
      libraries.add(library);
    }
    _boxSetLibraryIds = boxSetLibraries;
    // Only a real answer: an unreadable one (null data) proves nothing.
    if (data != null) _shownLibraryIds = shown;
    return libraries;
  }

  /// Whether a library this profile sees has box sets on, or [libraryId]
  /// does when given.
  bool _hasBoxSets([String? libraryId]) =>
      libraryId == null ? _boxSetLibraryIds.isNotEmpty : _boxSetLibraryIds.contains(libraryId);

  @override
  Future<List<MediaSort>> fetchSortOptions(String libraryId, {String? libraryType}) async {
    final shown = await _shownRatingSources();
    return [
      for (final field in SiloSortOptions.forScope(SiloSortOptions.scopeFor(libraryType), shownRatingSources: shown))
        field.toMediaSort(),
    ];
  }

  Future<Set<String>>? _ratingSources;

  /// The rating sources this server shows (`GET /api/v2/capabilities/ratings`,
  /// shared by concurrent callers). Rotten Tomatoes sorts are listed only
  /// while their source is shown, as on Silo's own apps. A failed read hides
  /// them and is tried again on the next sort list.
  Future<Set<String>> _shownRatingSources() {
    if (isOfflineMode) return Future.value(const {});
    return _ratingSources ??= () async {
      try {
        final caps = await _api
            .getJson('/api/v2/capabilities/ratings', timeout: _capabilityReadTimeout)
            .timeout(_capabilityReadTimeout);
        final sources = caps['sources'];
        if (caps['state'] != 'available' || sources is! List) return const <String>{};
        return {
          for (final source in sources)
            if (source is Map && source['source'] is String) source['source'] as String,
        };
      } catch (e) {
        appLogger.d('SiloClient: ratings capability unavailable; no Rotten Tomatoes sorts', error: e.runtimeType);
        _ratingSources = null;
        return const <String>{};
      }
    }();
  }

  /// `field` / `-field` for a neutral sort; unknown fields fall back to
  /// title so the server never answers 422 for an unknown sort.
  static String _sortParam(LibrarySort? sort) {
    if (sort == null) return 'title';
    var field = sort.field;
    var descending = sort.direction == LibrarySortDirection.descending;
    if (field.endsWith(':desc')) {
      field = field.substring(0, field.length - 5);
      descending = true;
    }
    final silo = SiloSortOptions.byKey(field)?.wire ?? 'title';
    if (silo == 'random') return silo;
    return descending ? '-$silo' : silo;
  }

  Map<String, dynamic> _catalogParams(String libraryId, LibraryQuery query, MediaKind? libraryKind) {
    final kind = query.kind ?? (query.includeKinds.length == 1 ? query.includeKinds.single : null) ?? libraryKind;
    final params = <String, dynamic>{
      'source': 'query',
      'library_id': libraryId,
      'sort': _sortParam(query.sort),
      'image_size': _imageSize,
      'type': ?SiloMappers.catalogType(kind),
      if (query.search case final search? when search.trim().isNotEmpty) 'q': search.trim(),
      if (query.nameStartsWith case final prefix? when prefix.isNotEmpty && prefix != '#') 'name_prefix': prefix,
      // Never `group=box_set` (Silo Android #796): the server dropped it from
      // the catalog group enum and answers 422, so a library grid lists a
      // collection's movies as titles. Box sets stay in search and on a
      // movie's page.
    };
    for (final filter in query.filters) {
      if (filter.op != LibraryFilterOperator.is_ || filter.values.isEmpty) continue;
      switch (filter.field) {
        case MediaFilterField.genre:
          params['genre'] = filter.values.first;
        case MediaFilterField.contentRating:
          params['content_rating'] = filter.values;
        case MediaFilterField.year:
          final year = int.tryParse(filter.values.first);
          if (year != null) {
            params['year_min'] = year;
            params['year_max'] = year;
          }
      }
    }
    return params;
  }

  @override
  Future<LibraryPage<MediaItem>> fetchLibraryPagedContent(
    String libraryId, {
    required LibraryQuery query,
    MediaKind? libraryKind,
    AbortController? abort,
  }) async {
    final page = await _pageAt(
      '/api/v2/catalog',
      _catalogParams(libraryId, query, libraryKind),
      offset: query.offset,
      limit: query.limit,
      abort: abort,
    );
    return _libraryPage(
      page,
      offset: query.offset,
      limit: query.limit,
      libraryId: libraryId,
      libraryTitle: _libraryTitles[libraryId],
      // A library page opens its titles in that library.
      openInLibrary: libraryId,
    );
  }

  /// [items] with each title opening its detail page in [libraryId]
  /// ([SiloLibraryScope.openIn]); collections and box sets open as before.
  /// Unchanged when [libraryId] is null.
  static List<MediaItem> _openingIn(List<MediaItem> items, String? libraryId) {
    if (libraryId == null || libraryId.isEmpty) return items;
    return [
      for (final item in items) item.kind == MediaKind.collection ? item : SiloLibraryScope.openIn(item, libraryId),
    ];
  }

  /// The one library a Home or library section's filter names
  /// (`library_id`, silo-server #5758), or null: a row over several
  /// libraries or none, and servers before #5758.
  static String? _sectionLibrary(Map<String, dynamic> section) {
    final value = section['library_id']?.toString();
    return value == null || value.isEmpty ? null : value;
  }

  /// Whether a library section shows a collection's titles
  /// (`section_type: collection`): they may be in other libraries, so its
  /// cards and its row page open them in no library (Silo's Roku app
  /// bc1f5b9, silo-server #5554).
  static bool _isCollectionTitlesRow(Map<String, dynamic> section) =>
      section['section_type']?.toString().toLowerCase() == 'collection';

  /// Library hub ids ([fetchLibraryHubs]) of collection sections
  /// ([_isCollectionTitlesRow]), whose Explore all page opens titles in no
  /// library.
  final Set<String> _collectionTitlesHubs = {};

  // ---------------------------------------------------------------------------
  // Personal lists (For You: Favorites, Watchlist)
  // ---------------------------------------------------------------------------

  /// The sorts a personal list offers ([SiloSortOptions.forPersonalList]); no
  /// sort is the list's own order, most recently saved first.
  Future<List<MediaSort>> fetchPersonalListSortOptions() async {
    final shown = await _shownRatingSources();
    return [for (final field in SiloSortOptions.forPersonalList(shownRatingSources: shown)) field.toMediaSort()];
  }

  /// One page of [list] for this connection's profile:
  /// `GET /api/v2/catalog?source=favorites|watchlist`, cursor-paged like a
  /// library. [sort] null sends no `sort` (the server's saved order, most
  /// recently saved first, as Silo's apps open these lists); [kind] narrows
  /// to movies (`type=movie`) or series (`type=series`).
  Future<LibraryPage<MediaItem>> fetchPersonalListPage(
    SiloPersonalList list, {
    required int offset,
    required int limit,
    LibrarySort? sort,
    MediaKind? kind,
    AbortController? abort,
  }) async {
    final page = await _pageAt(
      '/api/v2/catalog',
      {
        'source': list.source,
        if (sort != null) 'sort': _sortParam(sort),
        'type': ?SiloMappers.catalogType(kind),
        'image_size': _imageSize,
      },
      offset: offset,
      limit: limit,
      abort: abort,
    );
    return _libraryPage(page, offset: offset, limit: limit);
  }

  /// True once the server answered the letter index with 404, 405 or 501:
  /// it has none, and the A–Z bar keeps filtering by `name_prefix`.
  bool _letterIndexUnsupported = false;

  /// Whether the server is known to lack the letter index.
  bool get letterIndexUnsupported => _letterIndexUnsupported;

  /// Where each letter starts in the title-ordered grid
  /// [fetchLibraryPagedContent] pages for the same [libraryId], [query] and
  /// [libraryKind] (`POST /api/v2/catalog/letters`, Silo Android #888).
  ///
  /// The index always counts in title order: [query]'s order when it sorts
  /// by title, ascending otherwise, and never with its `nameStartsWith`.
  /// Returns null from a server without the index (404, 405 or 501; it is
  /// not asked again), or for a list the index cannot describe (a search).
  /// Other failures throw.
  Future<SiloLetterIndex?> fetchLetterIndex(
    String libraryId, {
    required LibraryQuery query,
    MediaKind? libraryKind,
    AbortController? abort,
  }) async {
    if (_letterIndexUnsupported) return null;
    final params = _catalogParams(libraryId, query.copyWith(nameStartsWith: null), libraryKind);
    if (params['sort'] != 'title' && params['sort'] != '-title') params['sort'] = 'title';
    final body = SiloLetterIndex.requestBody(params);
    if (body == null) return null;
    try {
      final response = await _api.send('POST', '/api/v2/catalog/letters', body: body, abort: abort);
      final data = response.data;
      if (data is! Map<String, dynamic>) {
        throw MediaServerHttpException(
          type: MediaServerHttpErrorType.unknown,
          statusCode: response.statusCode,
          requestUri: response.requestUri,
          message: 'Expected a JSON object from /api/v2/catalog/letters',
        );
      }
      return SiloLetterIndex.fromJson(data);
    } on MediaServerHttpException catch (e) {
      if (const {404, 405, 501}.contains(e.statusCode)) {
        _letterIndexUnsupported = true;
        return null;
      }
      rethrow;
    }
  }

  @override
  Future<LibraryFilterResult> fetchLibraryFiltersWithValues(String libraryId, {MediaKind? libraryKind}) async {
    const valueOperators = [LibraryFilterOperator.is_];
    Map<String, dynamic>? data;
    try {
      data = await _api.getJson('/api/v2/catalog/filters', query: {'library_id': libraryId, 'skip_technical': 'true'});
    } on MediaServerHttpException catch (e) {
      if (!e.isTransient) rethrow;
      return LibraryFilterResult.empty;
    }
    List<String> values(String key) {
      final raw = data?[key];
      if (raw is! List) return const [];
      return raw
          .map((v) => v is Map ? (v['value'] ?? v['name'])?.toString() : v?.toString())
          .nonNulls
          .where((v) => v.isNotEmpty)
          .toList();
    }

    final filters = <MediaFilter>[];
    final cached = <String, List<MediaFilterValue>>{};
    void add(String field, String key, String title) {
      final list = values(key);
      if (list.isEmpty) return;
      filters.add(
        MediaFilter(
          filter: field,
          filterType: MediaFilterType.tag,
          key: 'silo:$field',
          title: title,
          type: 'filter',
          operators: valueOperators,
        ),
      );
      cached[field] = (List<String>.from(list)..sort()).map((v) => MediaFilterValue(key: v, title: v)).toList();
    }

    add(MediaFilterField.genre, 'genres', t.libraries.filterCategories.genre);
    add(MediaFilterField.contentRating, 'content_ratings', t.libraries.filterCategories.contentRating);
    return LibraryFilterResult(filters: filters, cachedValues: cached);
  }

  /// The library's genres for the Genres tab, from the same
  /// `/catalog/filters` facets Browse filters by (`genres`, value + name).
  @override
  Future<List<LibraryGenre>> fetchLibraryGenres(String libraryId, {required MediaKind libraryKind}) async {
    final data = await _api.getJson(
      '/api/v2/catalog/filters',
      query: {'library_id': libraryId, 'skip_technical': 'true'},
    );
    final raw = data['genres'];
    if (raw is! List) return const [];
    final genres = <LibraryGenre>[];
    for (final v in raw) {
      final value = (v is Map ? (v['value'] ?? v['name']) : v)?.toString() ?? '';
      if (value.isEmpty) continue;
      final title = (v is Map ? v['name']?.toString() : null) ?? value;
      genres.add(LibraryGenre(title: title, filterValue: value));
    }
    genres.sort((a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()));
    return genres;
  }

  @override
  Future<void> refreshLibraryMetadata(String libraryId) =>
      throw UnsupportedError('Silo library scans are started from the server dashboard.');

  @override
  Future<void> scanLibrary(String libraryId) =>
      throw UnsupportedError('Silo library scans are started from the server dashboard.');

  // ---------------------------------------------------------------------------
  // Items
  // ---------------------------------------------------------------------------

  /// Season content id → (series id, season number), learned from season
  /// lists so a season's episodes can be fetched by series and number.
  final Map<String, ({String seriesId, int seasonNumber})> _seasonRefs = {};

  /// The multi-episode fields (`episode_number_end`, `spanned_episodes`) of
  /// episode rows read in a season list, by episode id (Silo Android #1098).
  /// An episode's own detail read does not repeat them, so its page takes
  /// them from here and still names its range and offers its tabs. Bounded.
  final Map<String, Map<String, dynamic>> _episodeRanges = {};
  static const _maxEpisodeRanges = 400;

  /// Synthetic season id → the real season content id it stands for.
  final Map<String, String> _syntheticSeasonIds = {};

  static const _collectionPrefix = 'silo-collection:';

  /// A personal collection a profile opted into a library's Collections tab
  /// (a `kind: "user_collections"` group). Its titles come from
  /// `source=user_collection`; the library source answers 404 for it.
  static const _userCollectionPrefix = 'silo-user-collection:';

  static bool _isCollectionId(String id) => id.startsWith(_collectionPrefix) || id.startsWith(_userCollectionPrefix);

  /// The library segment of a collection id opened from a Home row of
  /// collections: its page lists every member the viewer sees, so it is read
  /// without `library_id` (Silo's Roku app, silo-roku 8183af8).
  static const _anyLibrary = '~';

  /// `GET /catalog/items/{id}` rows of recently opened items. The detail
  /// screen reads extras and remote trailers right after loading the item;
  /// both live in the same document, so they reuse it instead of fetching it
  /// again. Bounded LRU; [fetchItem] always refreshes its row.
  final LinkedHashMap<String, ({DateTime fetchedAt, Map<String, dynamic> data})> _detailRows = LinkedHashMap();
  final Map<String, Future<Map<String, dynamic>?>> _detailFetches = {};
  static const _maxDetailRows = 16;
  static const _detailRowFreshness = Duration(minutes: 10);

  /// The title pages open on this client and the library each opened in
  /// ([SiloLibraryScope]): their item, season and episode reads carry that
  /// `library_id`.
  @override
  final SiloLibraryScopes _libraryScopes = SiloLibraryScopes();

  /// Open [id]'s detail page in [libraryId] (null: no library) until the
  /// handle is closed: while it is open, reads of the title, its seasons and
  /// its episodes send `library_id`, so a server with
  /// `catalog.scope_versions_to_library` on lists only that library's
  /// versions, and the Version menu and Auto offer only those files.
  SiloLibraryScopeHandle openLibraryScope(String id, String? libraryId) => _libraryScopes.open(id, libraryId);

  /// The library [id]'s reads are sent with, or null ([openLibraryScope]).
  @visibleForTesting
  String? libraryScopeFor(String id) => _libraryScopes.libraryFor(id);

  /// [_detailRows] / [_detailFetches] key: one row per id and library.
  static String _detailKey(String id, String? libraryId) => libraryId == null ? id : '$id\u0000$libraryId';

  /// Fetch an item's detail document, sharing one in-flight request per id
  /// and library. [fresh] never joins a request already in flight: it may
  /// have left before a write the caller needs to see (a playback stop).
  ///
  /// While [id] has a library scope the read sends its `library_id`
  /// ([openLibraryScope]); the cache key carries it (the query is part of the
  /// key), so a scoped and an unscoped read never answer for each other.
  Future<Map<String, dynamic>?> _itemDetail(String id, {bool fresh = false}) {
    final libraryId = _libraryScopes.libraryFor(id);
    final key = _detailKey(id, libraryId);
    final pending = fresh ? null : _detailFetches[key];
    if (pending != null) return pending;
    final query = {'image_size': 'large', 'library_id': ?libraryId};
    final readAt = DateTime.now();
    var saved = isOfflineMode;
    final future = _cachedGet('/api/v2/catalog/items/${_seg(id)}', query: query, onCacheFallback: () => saved = true)
        .then((data) {
          if (data?['user_state'] case final Map userState when !saved) {
            for (final kind in SiloMembership.values) {
              memberships.noteServerState(
                kind,
                readAt,
                (item) => item == id ? userState[kind.userStateField] == true : null,
              );
            }
          }
          _detailRows.remove(key);
          if (data != null) {
            _detailRows[key] = (fetchedAt: DateTime.now(), data: data);
            while (_detailRows.length > _maxDetailRows) {
              _detailRows.remove(_detailRows.keys.first);
            }
            if (libraryId != null) {
              _libraryScopes.recordFiles(id, libraryId, SiloLibraryScope.fileIdsOf(data));
              // A series' next-up episode is read next; it follows the series.
              final playId = data['play_content_id']?.toString();
              if (playId != null && playId != id) _libraryScopes.join(id, [playId]);
            }
          }
          return data;
        });
    _detailFetches[key] = future;
    return future.whenComplete(() {
      if (identical(_detailFetches[key], future)) _detailFetches.remove(key);
    });
  }

  /// The detail document for extras: the row [fetchItem] just read when it
  /// is recent, else a fetch. Null for ids that have no detail document
  /// (synthetic seasons, collections) and for missing items.
  Future<Map<String, dynamic>?> _recentItemDetail(String id) async {
    if (SiloMappers.parseSyntheticSeasonId(id) != null ||
        _isCollectionId(id) ||
        id.startsWith(SiloMappers.boxSetPrefix)) {
      return null;
    }
    final row = _detailRows[_detailKey(id, _libraryScopes.libraryFor(id))];
    if (row != null && DateTime.now().difference(row.fetchedAt) < _detailRowFreshness) return row.data;
    try {
      return await _itemDetail(id);
    } on MediaServerHttpException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  @override
  Future<MediaItem?> fetchItem(String id) => _fetchItem(id);

  /// [fetchItem] read with a request of its own, never one already in flight.
  /// The detail page uses it once the player's stop has landed (Silo Android
  /// #955), when a read sent before the stop would show the old resume point.
  Future<MediaItem?> fetchItemFresh(String id) => _fetchItem(id, fresh: true);

  /// The page item and, for a series, its next-up episode, both read fresh
  /// ([fetchItemFresh]); [fetchItemWithOnDeck]'s shape.
  Future<({MediaItem? item, MediaItem? onDeckEpisode})> fetchItemWithOnDeckFresh(String id) async {
    final item = await fetchItemFresh(id);
    if (item == null || item.kind != MediaKind.show) return (item: item, onDeckEpisode: null);
    final playId = item.raw?['play_content_id']?.toString();
    if (playId == null || playId.isEmpty || playId == id) return (item: item, onDeckEpisode: null);
    MediaItem? onDeck;
    try {
      onDeck = await fetchItemFresh(playId);
    } catch (e) {
      appLogger.d('SiloClient: next-up episode unavailable', error: e.runtimeType);
    }
    return (item: item, onDeckEpisode: onDeck);
  }

  Future<MediaItem?> _fetchItem(String id, {bool fresh = false}) async {
    final synthetic = SiloMappers.parseSyntheticSeasonId(id);
    if (synthetic != null) return _fetchSeason(synthetic.seriesId, synthetic.seasonNumber, id: id);
    if (_isCollectionId(id)) return _collectionItem(id);
    if (SiloMappers.parseBoxSetId(id) != null) return (await _boxSet(id))?.boxSet;
    try {
      var data = await _itemDetail(id, fresh: fresh);
      if (data == null) return null;
      final rangeFields = _episodeRanges[id];
      if (rangeFields != null && !data.containsKey('spanned_episodes')) data = {...data, ...rangeFields};
      final item = SiloMappers.item(data, _ctx);
      if (item == null) return null;
      if (item.kind == MediaKind.season) {
        final seriesId = data['series_id']?.toString();
        final number = (data['season_number'] as num?)?.toInt();
        if (seriesId != null && number != null) _seasonRefs[id] = (seriesId: seriesId, seasonNumber: number);
      }
      // Awaited: a download pins this row right after the fetch returns.
      await _cacheItem(item);
      return item;
    } on MediaServerHttpException catch (e) {
      if (e.statusCode == 404) return null;
      // Offline: a downloaded item's metadata is pinned in the item cache.
      if (e.isTransient) {
        final cached = await _siloCache?.getMetadata(ServerId(cacheServerId), id);
        if (cached != null) return cached;
      }
      rethrow;
    }
  }

  Future<MediaItem?> _fetchSeason(String seriesId, int seasonNumber, {required String id}) async {
    final seasons = await _fetchSeasons(seriesId);
    for (final season in seasons) {
      if (season.index == seasonNumber) {
        if (season.id != id) _syntheticSeasonIds[id] = season.id;
        final item = season.copyWith(id: id);
        await _cacheItem(item);
        return item;
      }
    }
    return null;
  }

  Future<void> _cacheItem(MediaItem item) async {
    try {
      await _siloCache?.putItem(ServerId(cacheServerId), item);
    } catch (e) {
      appLogger.d('SiloClient: item cache write failed', error: e.runtimeType);
    }
  }

  @override
  Future<({MediaItem? item, MediaItem? onDeckEpisode})> fetchItemWithOnDeck(
    String id, {
    void Function(MediaItem item)? onItemReady,
  }) async {
    final item = await fetchItem(id);
    if (item == null || item.kind != MediaKind.show) return (item: item, onDeckEpisode: null);
    final playId = item.raw?['play_content_id']?.toString();
    if (playId == null || playId.isEmpty || playId == id) return (item: item, onDeckEpisode: null);
    onItemReady?.call(item);
    MediaItem? onDeck;
    try {
      onDeck = await fetchItem(playId);
    } catch (e) {
      appLogger.d('SiloClient: next-up episode unavailable', error: e.runtimeType);
    }
    return (item: item, onDeckEpisode: onDeck);
  }

  Future<List<MediaItem>> _fetchSeasons(String seriesId) async {
    final libraryId = _libraryScopes.libraryFor(seriesId);
    final seriesData = await _cachedGet(
      '/api/v2/catalog/series/${_seg(seriesId)}/seasons',
      query: {'image_size': _imageSize, 'include_artwork': 'true', 'library_id': ?libraryId},
    );
    final seasons = <MediaItem>[];
    for (final json in _itemsOf(seriesData)) {
      final number = (json['season_number'] as num?)?.toInt();
      final contentId = json['content_id']?.toString();
      final id = contentId == null || contentId.isEmpty
          ? (number == null ? null : SiloMappers.syntheticSeasonId(seriesId, number))
          : contentId;
      if (id == null) continue;
      if (number != null) _seasonRefs[id] = (seriesId: seriesId, seasonNumber: number);
      final mapped = SiloMappers.item({...json, 'type': 'season', 'content_id': id, 'series_id': seriesId}, _ctx);
      if (mapped != null) seasons.add(mapped);
    }
    if (libraryId != null) _libraryScopes.join(seriesId, [for (final season in seasons) season.id]);
    return seasons;
  }

  Future<({String seriesId, int seasonNumber})?> _seasonRef(String seasonId) async {
    final synthetic = SiloMappers.parseSyntheticSeasonId(seasonId);
    if (synthetic != null) return synthetic;
    final known = _seasonRefs[seasonId];
    if (known != null) return known;
    await fetchItem(seasonId);
    return _seasonRefs[seasonId];
  }

  /// Records (or forgets) each row's multi-episode fields ([_episodeRanges]).
  void _rememberEpisodeRanges(List<Map<String, dynamic>> rows) {
    for (final json in rows) {
      final id = (json['content_id'] ?? json['id'])?.toString();
      if (id == null || id.isEmpty) continue;
      final fields = SiloEpisodeRange.fieldsOf(json);
      _episodeRanges.remove(id);
      if (fields != null) _episodeRanges[id] = fields;
    }
    while (_episodeRanges.length > _maxEpisodeRanges) {
      _episodeRanges.remove(_episodeRanges.keys.first);
    }
  }

  Future<List<MediaItem>> _fetchEpisodes(String seriesId, int seasonNumber, {required String seasonId}) async {
    // Read beside the list; it never throws, so the list's own error stands.
    final labelsFuture = _seriesEpisodeLabels(seriesId);
    // A season page opened in a library, else its series' scope.
    final libraryId = _libraryScopes.libraryForFirst([seasonId, seriesId]);
    final data = await _cachedGet(
      '/api/v2/catalog/series/${_seg(seriesId)}/seasons/$seasonNumber/episodes',
      query: {'image_size': _imageSize, 'library_id': ?libraryId},
    );
    final seriesLabels = await labelsFuture;
    final rows = _itemsOf(data);
    _rememberEpisodeRanges(rows);
    if (libraryId != null) {
      final scopedBy = _libraryScopes.libraryFor(seasonId) != null ? seasonId : seriesId;
      String? idOf(Map<String, dynamic> json) => (json['content_id'] ?? json['id'])?.toString();
      _libraryScopes.join(scopedBy, [for (final json in rows) ?idOf(json)]);
      // An episode's files in this library: its Version menu and Auto offer
      // only these.
      for (final json in rows) {
        final id = idOf(json);
        if (id != null && id.isNotEmpty) _libraryScopes.recordFiles(id, libraryId, SiloLibraryScope.fileIdsOf(json));
      }
    }
    return SiloMappers.items(
      rows.map(
        (json) => {
          ...json,
          'type': 'episode',
          'series_id': json['series_id'] ?? seriesId,
          'season_number': json['season_number'] ?? seasonNumber,
          'season_id': seasonId,
          'episode_labels': ?(json['episode_labels'] ?? seriesLabels),
        },
      ),
      _ctx,
    );
  }

  /// The series' `episode_labels` (`air_date`: its episodes are labeled by
  /// air date, Silo Android #1035). A season's episode list does not carry
  /// it, so it comes from the series detail: the row the detail page just
  /// read, else one shared fetch. Null (numbers) when the detail can't be
  /// read, so a failure never hides the list.
  Future<String?> _seriesEpisodeLabels(String seriesId) async {
    try {
      final labels = (await _recentItemDetail(seriesId))?['episode_labels'];
      return labels is String && labels.isNotEmpty ? labels : null;
    } catch (e) {
      appLogger.d('SiloClient: series episode labels unavailable', error: e.runtimeType);
      return null;
    }
  }

  /// `GET /catalog/box-sets/{id}?library_id=`: the box set's own fields
  /// beside the movies the viewer can see in that library, in collection
  /// (release) order. Null for an id that is not a box set, or a box set the
  /// server no longer has (box sets turned off, too few of its movies left).
  Future<({MediaItem boxSet, List<MediaItem> movies})?> _boxSet(String id, {AbortController? abort}) async {
    final parsed = SiloMappers.parseBoxSetId(id);
    if (parsed == null) return null;
    final Map<String, dynamic>? data;
    try {
      data = await _cachedGet(
        '/api/v2/catalog/box-sets/${_seg(parsed.boxSetId)}',
        query: {'library_id': parsed.libraryId},
        abort: abort,
      );
    } on MediaServerHttpException catch (e) {
      if (e.statusCode == 404 || e.statusCode == 410) return null;
      rethrow;
    }
    if (data == null) return null;
    return _mapBoxSetDetail(data, fallbackLibraryId: parsed.libraryId);
  }

  ({MediaItem boxSet, List<MediaItem> movies})? _mapBoxSetDetail(
    Map<String, dynamic> data, {
    String? fallbackLibraryId,
  }) {
    final libraryId = data['library_id']?.toString() ?? fallbackLibraryId;
    if (libraryId == null) return null;
    final libraryTitle = _libraryTitles[libraryId];
    final boxSet = SiloMappers.boxSet(
      {...data, 'library_id': libraryId}..remove('items'),
      _ctx,
      libraryTitle: libraryTitle,
    );
    if (boxSet == null) return null;
    final movies = SiloMappers.items(_itemsOf(data), _ctx, libraryId: libraryId, libraryTitle: libraryTitle);
    return (boxSet: boxSet, movies: movies);
  }

  @override
  Future<List<MediaItem>> fetchChildren(String parentId) async {
    if (SiloMappers.parseBoxSetId(parentId) != null) return (await _boxSet(parentId))?.movies ?? const [];
    if (_isCollectionId(parentId)) {
      final page = await fetchCollectionPage(parentId, start: 0, size: 200);
      return page.items;
    }
    final ref = SiloMappers.parseSyntheticSeasonId(parentId) ?? _seasonRefs[parentId];
    if (ref != null) return _fetchEpisodes(ref.seriesId, ref.seasonNumber, seasonId: parentId);
    final item = await fetchItem(parentId);
    if (item == null) return const [];
    return switch (item.kind) {
      MediaKind.show => _fetchSeasons(parentId),
      MediaKind.season => switch (await _seasonRef(parentId)) {
        final ref? => _fetchEpisodes(ref.seriesId, ref.seasonNumber, seasonId: parentId),
        null => const <MediaItem>[],
      },
      _ => const <MediaItem>[],
    };
  }

  static LibraryPage<MediaItem> _slice(List<MediaItem> all, int? start, int? size) {
    final from = (start ?? 0).clamp(0, all.length);
    final to = size == null ? all.length : (from + size).clamp(from, all.length);
    return LibraryPage(items: all.sublist(from, to), totalCount: all.length, offset: from);
  }

  @override
  Future<LibraryPage<MediaItem>> fetchChildrenPage(
    String parentId, {
    int? start,
    int? size,
    AbortController? abort,
  }) async => _slice(await fetchChildren(parentId), start, size);

  @override
  Future<List<MediaItem>> fetchPlayableDescendants(String parentId) async {
    if (_isCollectionId(parentId) || parentId.startsWith(SiloMappers.boxSetPrefix)) {
      return fetchChildren(parentId);
    }
    final seasonRef = SiloMappers.parseSyntheticSeasonId(parentId) ?? _seasonRefs[parentId];
    if (seasonRef != null) return _fetchEpisodes(seasonRef.seriesId, seasonRef.seasonNumber, seasonId: parentId);
    final item = await fetchItem(parentId);
    if (item == null) return const [];
    switch (item.kind) {
      case MediaKind.movie || MediaKind.episode:
        return [item];
      case MediaKind.season:
        return fetchChildren(parentId);
      case MediaKind.show:
        final seasons = await _fetchSeasons(parentId);
        final ordered = [...seasons.where((s) => (s.index ?? 0) > 0), ...seasons.where((s) => (s.index ?? 0) == 0)];
        final perSeason = await Future.wait([
          for (final season in ordered)
            if (season.index case final number?) _fetchEpisodes(parentId, number, seasonId: season.id),
        ]);
        return [for (final episodes in perSeason) ...episodes];
      default:
        return const [];
    }
  }

  @override
  Future<LibraryPage<MediaItem>> fetchPlayableDescendantsPage(
    String parentId, {
    int? start,
    int? size,
    AbortController? abort,
  }) async => _slice(await fetchPlayableDescendants(parentId), start, size);

  /// Regular seasons in order; specials are reached only from a special,
  /// matching Silo's own next-episode resolver.
  @override
  Future<List<MediaItem>?> fetchClientSideEpisodeQueue(String seriesId) async {
    final seasons = await _fetchSeasons(seriesId);
    final perSeason = await Future.wait([
      for (final season in seasons.where((s) => (s.index ?? 0) > 0))
        _fetchEpisodes(seriesId, season.index!, seasonId: season.id),
    ]);
    return [for (final episodes in perSeason) ...episodes];
  }

  @override
  Future<List<MediaItem>> fetchLibraryFolders(
    String libraryId, {
    void Function(List<MediaItem> itemsSoFar)? onPage,
  }) async => const [];

  @override
  Future<List<MediaItem>> fetchFolderChildren(
    MediaItem folder, {
    String? libraryId,
    String? libraryTitle,
    void Function(List<MediaItem> itemsSoFar)? onPage,
  }) async => const [];

  // Music is not mapped yet: Silo's v2 contract has no album/artist/track
  // types (its own TV app keeps music minimal), so these have nothing to return.
  @override
  Future<List<MediaItem>> fetchArtistAlbums(MediaItem artist) async => const [];

  @override
  Future<List<ArtistDiscographyGroup>> fetchArtistDiscography(MediaItem artist) async => const [];

  @override
  Future<List<MediaItem>> fetchAlbumTracks(String albumId) async => const [];

  @override
  Future<List<MediaItem>> fetchInstantMix(String itemId, {int limit = 100}) async => const [];

  @override
  Future<Lyrics?> fetchLyrics(MediaItem track) async => null;

  // ---------------------------------------------------------------------------
  // Search
  // ---------------------------------------------------------------------------

  @override
  Future<List<MediaItem>> searchItems(
    String query, {
    int limit = 100,
    AbortController? abort,
    Set<String> excludedLibraryIds = const {},
  }) async {
    final text = query.trim();
    if (text.isEmpty) return const [];
    // Matching box sets lead the results (Silo Android #646). They are asked
    // beside the titles, only while a library has box sets on.
    final boxSets = _hasBoxSets() ? _searchBoxSets(text, abort: abort) : null;
    final response = await _api.send(
      'GET',
      '/api/v2/catalog',
      query: {
        'source': 'query',
        'q': text,
        'limit': limit.clamp(1, 100),
        // The number of matches is never shown (Silo Android #1636).
        'skip_total': 'true',
        'image_size': _imageSize,
      },
      abort: abort,
    );
    final data = response.data is Map<String, dynamic> ? response.data as Map<String, dynamic> : null;
    final titles = SiloMappers.items(_itemsOf(data), _ctx);
    // Box sets only add to the titles, so a slow answer never holds them back
    // for long: past the grace period this query shows none.
    final sets = boxSets == null
        ? const <MediaItem>[]
        : await boxSets.timeout(boxSetSearchGrace, onTimeout: () => const <MediaItem>[]);
    return [
      ...sets,
      ...titles,
    ].where((item) => item.libraryId == null || !excludedLibraryIds.contains(item.libraryId)).toList();
  }

  /// How long search holds its titles for the box sets asked beside them
  /// (Silo's `BOX_SET_SEARCH_GRACE_MILLIS`).
  static const boxSetSearchGrace = Duration(milliseconds: 1500);

  /// `GET /catalog/box-sets?q=&limit=5`: box sets whose name, or two or more
  /// of whose movies' titles, match; best first. A failed read answers none,
  /// so it never fails the search it sits beside.
  Future<List<MediaItem>> _searchBoxSets(String text, {AbortController? abort}) async {
    if (text.length > 200) return const [];
    try {
      final response = await _api.send('GET', '/api/v2/catalog/box-sets', query: {'q': text, 'limit': 5}, abort: abort);
      final data = response.data is Map<String, dynamic> ? response.data as Map<String, dynamic> : null;
      return [
        for (final row in _itemsOf(data))
          ?SiloMappers.boxSet(row, _ctx, libraryTitle: _libraryTitles[row['library_id']?.toString()]),
      ];
    } catch (e) {
      appLogger.d('SiloClient: box set search failed; showing titles only', error: e.runtimeType);
      return const [];
    }
  }

  /// `GET /api/v2/catalog/people/{id}?prefetch=true` (prefetch: read what the server has without
  /// queueing a provider refresh). Dates are calendar days (`YYYY-MM-DD`), kept at UTC midnight.
  @override
  Future<MediaPersonDetails> fetchPersonDetails(String personId, {AbortController? abort}) async {
    if (isOfflineMode) return MediaPersonDetails.empty;
    final response = await _api.send(
      'GET',
      '/api/v2/catalog/people/${_seg(personId)}',
      query: {'prefetch': 'true'},
      abort: abort,
    );
    final data = response.data;
    if (data is! Map<String, dynamic>) return MediaPersonDetails.empty;
    String? text(String key) {
      final v = data[key];
      return v is String && v.trim().isNotEmpty ? v.trim() : null;
    }

    DateTime? day(String key) {
      final v = text(key);
      final parsed = v == null ? null : DateTime.tryParse(v.length >= 10 ? v.substring(0, 10) : v);
      return parsed == null ? null : DateTime.utc(parsed.year, parsed.month, parsed.day);
    }

    return MediaPersonDetails(
      biography: text('bio'),
      birthDate: day('birth_date'),
      deathDate: day('death_date'),
      birthPlace: text('birthplace'),
    );
  }

  @override
  Future<List<MediaPerson>> searchPeople(
    String query, {
    int limit = defaultPeopleSearchLimit,
    AbortController? abort,
    Set<String> excludedLibraryIds = const {},
  }) async {
    final text = query.trim();
    if (text.isEmpty) return const [];
    final response = await _api.send(
      'GET',
      '/api/v2/catalog/people',
      query: {'q': text, 'limit': limit.clamp(1, 100), 'media_scope': 'video'},
      abort: abort,
    );
    final data = response.data is Map<String, dynamic> ? response.data as Map<String, dynamic> : null;
    return [
      for (final json in _itemsOf(data))
        if (json['id'] != null && json['name'] is String)
          MediaPerson(
            id: json['id'].toString(),
            name: json['name'] as String,
            thumbPath: json['photo_url'] is String && (json['photo_url'] as String).isNotEmpty
                ? _api.resolveUrl(json['photo_url'] as String)
                : null,
            backend: MediaBackend.silo,
            serverId: serverId,
            serverName: serverName,
          ),
    ];
  }

  // ---------------------------------------------------------------------------
  // Hubs
  // ---------------------------------------------------------------------------

  static const _playbackSectionTypes = {'continue_watching', 'next_up'};

  Future<_SiloHomeRead>? _homeReadInFlight;

  /// The newest Home read, for [lastHomeReadIncomplete].
  _SiloHomeRead? _latestHomeRead;

  /// Home sections; concurrent callers (continue watching and the hubs load
  /// together) share one request.
  Future<_SiloHomeRead> _homeRead() => _homeReadInFlight ??= () async {
    // A Home load is where the profile's card overlay settings may have
    // changed (edited in Silo's web client); read them again alongside.
    unawaited(cardOverlays.refresh());
    var servedFromCache = false;
    try {
      final data = await _sectionList('/api/v2/home/sections', onCacheFallback: () => servedFromCache = true);
      return _latestHomeRead = _SiloHomeRead(_itemsOf(data, 'sections'))..incomplete = servedFromCache;
    } catch (e) {
      _latestHomeRead = _SiloHomeRead(const [])..incomplete = isTransientHomeReadFailure(e);
      rethrow;
    } finally {
      _homeReadInFlight = null;
    }
  }();

  /// Whether the newest Home read left rows out (or kept the rows already
  /// shown, or came from the offline cache) because of a transient failure;
  /// Home then reads again with a short backoff (Silo Android #1009).
  @override
  bool get lastHomeReadIncomplete => _latestHomeRead?.incomplete ?? false;

  /// A failure a later Home read may not hit: a timeout, a lost connection,
  /// 408, 429 or a 5xx (Silo Android's `isTransientHomeReadFailure`). A
  /// client-side abort is not one.
  @visibleForTesting
  static bool isTransientHomeReadFailure(Object error) {
    if (error is TimeoutException) return true;
    if (error is! MediaServerHttpException || error.isCancellation) return false;
    if (error.isTransient) return true;
    final status = error.statusCode;
    return status == 408 || status == 429 || (status != null && status >= 500 && status <= 599);
  }

  /// The rows each Home section last read through its own items route, kept
  /// so a transient failure shows them again instead of dropping the row.
  final LinkedHashMap<String, List<Map<String, dynamic>>> _lastSectionRows = LinkedHashMap();
  static const _maxRememberedSections = 48;

  void _rememberSectionRows(String itemsPath, List<Map<String, dynamic>> rows) {
    _lastSectionRows.remove(itemsPath);
    _lastSectionRows[itemsPath] = rows;
    while (_lastSectionRows.length > _maxRememberedSections) {
      _lastSectionRows.remove(_lastSectionRows.keys.first);
    }
  }

  @override
  HomeWatchStateWatch? watchHomeWatchState(void Function(HomeWatchStateSignal signal) onSignal) {
    if (_closed || _sessionExpired || isOfflineMode) return null;
    return SiloHomeEventsWatcher(
      url: SiloHomeEvents.socketUrl(_api.baseUrl),
      profileId: connection.profileId,
      mintTicket: _mintEventsTicket,
      connect: (url, ticket) => eventsConnector(url, ticket),
      onSignal: onSignal,
      isClientUsable: () => !_closed && !_sessionExpired && !isOfflineMode,
    )..start();
  }

  /// Opens the events socket; tests replace it.
  @visibleForTesting
  late SiloEventsConnector eventsConnector = (url, ticket) =>
      connectSiloEventsSocket(url, ticket, headers: _api.device.toHeaders());

  /// `POST /events/ws-ticket` for this profile. 404/405/501: the server has
  /// no events socket.
  Future<SiloEventsTicket> _mintEventsTicket() async {
    // The server ends the socket when the ticket's access token expires.
    await _api.refreshTokensIfHalfSpent();
    final response = await _api.request(
      'POST',
      SiloHomeEvents.ticketPath,
      timeout: const Duration(seconds: 10),
      // A background socket must not flip the server's status on its own.
      reportUnreachable: false,
    );
    if (const {404, 405, 501}.contains(response.statusCode)) throw SiloEventsUnsupported(response.statusCode);
    throwIfHttpError(response);
    final ticket = SiloEventsTicket.parse(response.data);
    if (ticket == null) throw const FormatException('unusable events ticket');
    return ticket;
  }

  /// The most cards a Home or library row asks for; the rest are on the
  /// row's full page ([fetchMoreHubItemsPage]).
  static const sectionRowMaxItems = 20;

  /// The `item_limit` a section list may carry given the server's
  /// `section_item_limit_max`: null (send nothing) when it is absent or not
  /// a positive number, since older servers answer 422 `unknown_parameter`.
  @visibleForTesting
  static int? sectionItemLimitParam(Object? advertisedMax) {
    final max = advertisedMax is num && advertisedMax.isFinite ? advertisedMax.toInt() : null;
    return max == null || max < 1 ? null : math.min(sectionRowMaxItems, max);
  }

  Future<int?>? _sectionItemLimit;
  bool _sectionItemLimitRejected = false;

  /// `item_limit` for this server's section lists, read once from
  /// `GET /home/capabilities` (shared by concurrent callers). A failed or
  /// slow read counts as unsupported for the client's life, as does a
  /// server that rejected the parameter.
  Future<int?> _sectionItemLimitFor() {
    if (_sectionItemLimitRejected || isOfflineMode) return Future.value(null);
    return _sectionItemLimit ??= () async {
      try {
        final caps = await _api
            .getJson('/api/v2/home/capabilities', timeout: _capabilityReadTimeout)
            .timeout(_capabilityReadTimeout);
        return sectionItemLimitParam(caps['section_item_limit_max']);
      } catch (e) {
        appLogger.d('SiloClient: home capabilities unavailable; rows carry no item_limit', error: e.runtimeType);
        return null;
      }
    }();
  }

  static const _capabilityReadTimeout = Duration(seconds: 3);

  // ---------------------------------------------------------------------------
  // Card overlays
  // ---------------------------------------------------------------------------

  /// The badges this profile's cards draw (Silo's card overlays): read on the
  /// first Silo card and again on Home loads, one read in flight at a time.
  bool _cardOverlaysCreated = false;

  late final SiloCardOverlayStore cardOverlays = _createCardOverlays();

  SiloCardOverlayStore _createCardOverlays() {
    _cardOverlaysCreated = true;
    return SiloCardOverlayStore(
      cacheKey: connection.id,
      readConfig: () => _readOptionalJson('/api/v2/settings/overlay-config'),
      readValues: () => _readOptionalJson(
        '/api/v2/settings/values/effective',
        query: {
          'keys': const [SiloCardOverlays.documentKey, SiloCardOverlays.enabledKey],
        },
      ),
      isOffline: () => isOfflineMode,
    );
  }

  /// The URL of an uploaded overlay image: a public, immutable API read under
  /// the server's base URL, loaded without any credentials.
  String cardOverlayImageUrl(String ref) {
    final base = _api.baseUrl.endsWith('/') ? _api.baseUrl.substring(0, _api.baseUrl.length - 1) : _api.baseUrl;
    return '$base${SiloCardOverlays.imagePath}${Uri.encodeComponent(ref)}';
  }

  /// GET a JSON object, or null when the server has no such route (404).
  Future<Map<String, dynamic>?> _readOptionalJson(String path, {Map<String, dynamic>? query}) async {
    final response = await _api.request('GET', path, query: query, timeout: const Duration(seconds: 10));
    if (response.statusCode == 404) return null;
    throwIfHttpError(response);
    final data = response.data;
    if (data is Map<String, dynamic>) return data;
    throw MediaServerHttpException(
      type: MediaServerHttpErrorType.unknown,
      statusCode: response.statusCode,
      requestUri: response.requestUri,
      message: 'Expected a JSON object from $path',
    );
  }

  /// Whether [error] is v2's 422 `validation_failed` naming `query.<name>`
  /// as an `unknown_parameter`.
  static bool _rejectsQueryParameter(Object error, String name) {
    if (error is! MediaServerHttpException || error.statusCode != 422) return false;
    final data = error.responseData;
    if (data is! Map) return false;
    final code = siloProblemCode(data) ?? data['code']?.toString();
    if (code != null && code != 'validation_failed') return false;
    final errors = data['errors'];
    return errors is List &&
        errors.whereType<Map>().any((e) => e['location'] == 'query.$name' && e['code'] == 'unknown_parameter');
  }

  /// A Home or library section list, with `item_limit` when the server
  /// advertises it. A server that still rejects it is read again once
  /// without it and is not sent it again.
  Future<Map<String, dynamic>?> _sectionList(String path, {void Function()? onCacheFallback}) async {
    final limit = await _sectionItemLimitFor();
    try {
      return await _cachedGet(
        path,
        query: {'image_size': _imageSize, 'item_limit': ?limit},
        onCacheFallback: onCacheFallback,
      );
    } catch (e) {
      if (limit == null || !_rejectsQueryParameter(e, 'item_limit')) rethrow;
      _sectionItemLimitRejected = true;
      return _cachedGet(path, query: {'image_size': _imageSize}, onCacheFallback: onCacheFallback);
    }
  }

  /// Sections may arrive without inline items while `total_count > 0`. On a
  /// Home read ([read]) a transient failure marks the read incomplete and
  /// shows the rows this section last had, if any (Silo Android #1009: a
  /// partial refresh does not clobber a good Home).
  Future<List<Map<String, dynamic>>> _sectionItems(
    Map<String, dynamic> section,
    String itemsPath, {
    _SiloHomeRead? read,
  }) async {
    final inline = _itemsOf(section);
    final total = (section['total_count'] as num?)?.toInt() ?? 0;
    if (inline.isNotEmpty || total == 0) return inline;
    try {
      final data = await _api.getJson(itemsPath, query: {'image_size': _imageSize});
      final rows = _itemsOf(data);
      if (read != null) _rememberSectionRows(itemsPath, rows);
      return rows;
    } catch (e) {
      if (read != null && isTransientHomeReadFailure(e)) {
        read.incomplete = true;
        final kept = _lastSectionRows[itemsPath];
        appLogger.d(
          'SiloClient: section items unavailable for now; ${kept == null ? 'row left out' : 'keeping its rows'}',
          error: e.runtimeType,
        );
        if (kept != null) return kept;
        return const [];
      }
      appLogger.d('SiloClient: section items unavailable', error: e.runtimeType);
      return const [];
    }
  }

  /// Rows built from playback state, whose `total_count` counts the list
  /// itself (other rows are counted before Home drops repeated titles).
  static const _wholeListSectionTypes = {'continue_watching', 'in_progress', 'next_up'};

  /// Whether a Home or library row shows its whole list, so its "Explore all"
  /// page would only repeat it (Silo Android #908, `showsWholeList`): a
  /// playback row whose `total_count` (at least 1) is no more than the
  /// [cards] it shows, holding fewer than its limit (`item_limit` when
  /// positive, at most [sectionRowMaxItems]). A row filled to its limit was
  /// cut there and reports the cut size as its total, so it keeps the page;
  /// a missing total proves nothing.
  @visibleForTesting
  static bool sectionShowsWholeList(Map<String, dynamic> section, int cards) {
    final type = section['section_type']?.toString().toLowerCase();
    if (!_wholeListSectionTypes.contains(type)) return false;
    final itemLimit = (section['item_limit'] as num?)?.toInt() ?? 0;
    final limit = itemLimit > 0 ? math.min(sectionRowMaxItems, itemLimit) : sectionRowMaxItems;
    final total = (section['total_count'] as num?)?.toInt() ?? 0;
    return cards < limit && total >= 1 && total <= cards;
  }

  /// Whether a Home or library section is a row of collections
  /// (`section_type: collection_posters`, silo-server #4410): its cards are in
  /// `collections`, `items` is empty, and it has no row page (a section page
  /// of it answers no items).
  @visibleForTesting
  static bool isCollectionRow(Map<String, dynamic> section) =>
      section['section_type']?.toString().toLowerCase() == 'collection_posters';

  /// The readable cards of a row of collections, in the server's order, each
  /// once ([SiloCollectionCards.readable]: a card with a wrongly typed field,
  /// an unknown source or a server collection without a library is left out).
  static List<Map<String, dynamic>> _collectionCards(Map<String, dynamic> section) {
    final list = section['collections'];
    if (list is! List) return const [];
    final seen = <String>{};
    return [
      for (final card in list)
        if (SiloCollectionCards.readable(card) case final json? when seen.add('${json['source']}:${json['id']}')) json,
    ];
  }

  /// What the rows of collections in [sections] need to know before they are
  /// built. [home]: the libraries Plezilo shows this profile, so a server
  /// collection of an e-book (or other hidden) library never shows; read
  /// when no library list was read yet, and when that read fails Home holds
  /// server collections back (as Silo's Android TV app does). For every row:
  /// the account's profile names, when a personal collection was made by
  /// another profile (its card reads "by Name"); a failed read shows the
  /// count instead.
  Future<({Set<String>? shownLibraries, Map<String, String> profileNames})> _collectionRowContext(
    Iterable<Map<String, dynamic>> sections, {
    required bool home,
  }) async {
    final cards = [
      for (final section in sections)
        if (isCollectionRow(section)) ..._collectionCards(section),
    ];
    if (cards.isEmpty) return (shownLibraries: _shownLibraryIds, profileNames: const <String, String>{});
    final ownProfile = _connection.profileId;
    final needsLibraries =
        home && _shownLibraryIds == null && cards.any((card) => card['source'] == SiloCollectionCards.sourceLibrary);
    final needsNames = cards.any((card) {
      final creator = SiloCollectionCards.creatorOf(card);
      return creator != null && creator != ownProfile;
    });
    Future<void> libraries() async {
      try {
        await fetchLibraries();
      } catch (e) {
        appLogger.d('SiloClient: library list for Home collections unavailable', error: e.runtimeType);
      }
    }

    final (_, names) = await (
      needsLibraries ? libraries() : Future<void>.value(),
      needsNames ? _accountProfileNames() : Future.value(const <String, String>{}),
    ).wait;
    return (shownLibraries: _shownLibraryIds, profileNames: names);
  }

  Map<String, String>? _profileNames;
  DateTime? _profileNamesReadAt;
  Future<Map<String, String>>? _profileNamesInFlight;

  /// The account's profile names by id (`GET /profiles`, without profile
  /// headers, as the sign-in reads them), kept 10 minutes; concurrent rows
  /// share one read. A failed or slow read (3 s) answers the last names known,
  /// or none.
  Future<Map<String, String>> _accountProfileNames() {
    final known = _profileNames;
    final readAt = _profileNamesReadAt;
    if (known != null && readAt != null && DateTime.now().difference(readAt) < const Duration(minutes: 10)) {
      return Future.value(known);
    }
    return _profileNamesInFlight ??= () async {
      try {
        final data = await _api.getJson('/api/v2/profiles', profile: false, timeout: const Duration(seconds: 3));
        final names = <String, String>{
          for (final row in _itemsOf(data))
            if (row['id'] case final id? when id is String || id is int)
              if (row['name'] case final String name when name.trim().isNotEmpty) id.toString(): name.trim(),
        };
        _profileNames = names;
        _profileNamesReadAt = DateTime.now();
        return names;
      } catch (e) {
        appLogger.d('SiloClient: profile names unavailable', error: e.runtimeType);
        return _profileNames ?? const <String, String>{};
      } finally {
        _profileNamesInFlight = null;
      }
    }();
  }

  /// A row of collections as a hub of collection cards, the Collections tab's
  /// (title, item count, the server's poster or collage), in the server's
  /// order. Every card the server sends shows (at most 30; `item_limit` does
  /// not apply), and there is no View All: the row has no page. A card opens
  /// the collection's page: from Home ([libraryId] null) every member the
  /// viewer sees, from a library page that library's view, as its
  /// Collections tab reads it. A server collection's `backdrop_url`
  /// (silo-server #4415) is its art, which the TV spotlight shows.
  ///
  /// On Home ([libraryId] null) a server collection shows only when its
  /// library is in [shownLibraries] (none while that is null), so an e-book
  /// library's collections never show; each Home server card names its
  /// library in [MediaItem.sourceLibraryKey], so hiding that library in
  /// Plezilo hides the card (personal collections stay). A personal collection another profile
  /// made carries that profile's name from [profileNames] ("by Name").
  /// A `featured` flag changes nothing: the row stays and is never a hero.
  MediaHub _collectionRowHub({
    required String id,
    required Map<String, dynamic> section,
    String? libraryId,
    Set<String>? shownLibraries,
    Map<String, String> profileNames = const {},
  }) {
    final ownProfile = _connection.profileId;
    final items = <MediaItem>[];
    for (final card in _collectionCards(section)) {
      final personal = card['source'] == SiloCollectionCards.sourceUser;
      if (!personal && libraryId == null) {
        final cardLibrary = SiloCollectionCards.libraryIdOf(card);
        if (shownLibraries == null || !shownLibraries.contains(cardLibrary)) continue;
      }
      final creator = SiloCollectionCards.creatorOf(card);
      final owner = creator == null || creator == ownProfile ? null : profileNames[creator];
      items.add(
        _mapCollection(libraryId ?? _anyLibrary, {
          ...card,
          SiloCollectionCards.rowCardKey: true,
          SiloCollectionCards.ownerNameKey: ?owner,
          // A Home server card opens across libraries (no libraryId), but
          // hiding its library in Plezilo hides it.
          if (!personal && libraryId == null) MediaItem.sourceLibraryKey: ?SiloCollectionCards.libraryIdOf(card),
        }, personal: personal),
      );
    }
    return MediaHub(
      id: id,
      identifier: section['section_type']?.toString() ?? section['id']?.toString(),
      title: SiloSectionTitles.of(section),
      type: MediaKind.collection.id,
      items: items,
      size: items.length,
      more: false,
      libraryId: libraryId,
      serverId: serverId,
      serverName: serverName,
    );
  }

  static String _hubType(List<MediaItem> items) {
    final kinds = items.map((item) => item.kind).toSet();
    if (kinds.length == 1) return kinds.single.id;
    return 'mixed';
  }

  MediaHub _hub({
    required String id,
    required Map<String, dynamic> section,
    required List<Map<String, dynamic>> rows,
    required int limit,
    String? libraryId,
    String? openInLibrary,
  }) {
    final items = _openingIn(
      SiloMappers.items(rows.take(limit), _ctx, libraryId: libraryId, libraryTitle: _libraryTitles[libraryId]),
      openInLibrary,
    );
    final total = (section['total_count'] as num?)?.toInt() ?? rows.length;
    // A row with cards opens its full page, as in Silo's apps: rows are capped
    // (`item_limit`) and Home drops titles another row already shows, so a row
    // can look complete while its page holds more. Only a playback row known
    // to hold its whole list has none (Silo Android #908).
    return MediaHub(
      id: id,
      identifier: section['section_type']?.toString() ?? section['id']?.toString(),
      title: SiloSectionTitles.of(section),
      type: _hubType(items),
      items: items,
      size: total,
      more: items.isNotEmpty && !sectionShowsWholeList(section, items.length),
      libraryId: libraryId,
      serverId: serverId,
      serverName: serverName,
    );
  }

  @override
  Future<List<MediaItem>> fetchContinueWatching({int? count = 20, Set<String> excludedLibraryIds = const {}}) async {
    final read = await _homeRead();
    final perSection = await Future.wait([
      for (final section in read.sections.where((s) => s['section_type'] == 'continue_watching'))
        _continueWatchingRows(
          section,
          count,
          read,
        ).then((rows) => _openingIn(SiloMappers.items(rows, _ctx), _sectionLibrary(section))),
    ]);
    final items = continueWatchingInServerOrder([for (final items in perSection) ...items]);
    // Silo's Continue Watching cards carry no library (`CatalogItem` has no
    // `library_id`), so a hidden library's cards are found through that
    // library's own Continue Watching section and left out by content id.
    final hiddenIds = excludedLibraryIds.isEmpty ? const <String>{} : await _continueWatchingIdsIn(excludedLibraryIds);
    final visible = items.where(
      (item) =>
          !hiddenIds.contains(item.id) && (item.libraryId == null || !excludedLibraryIds.contains(item.libraryId)),
    );
    final kept = visible.toList();
    if (kept.length < items.length) {
      appLogger.i('SiloClient: Continue Watching left out ${items.length - kept.length} card(s) from hidden libraries');
    }
    return count == null ? kept : kept.take(count).toList();
  }

  /// Content ids in the Continue Watching sections of [libraryIds]
  /// (`GET /api/v2/catalog?source=section&scope=library&section_id=continue_watching`;
  /// a library layout's built-in Continue Watching section has the id
  /// `continue_watching`, contract fixture `get_library_layout_ok.json`),
  /// read together. A library whose read fails adds nothing: its cards stay
  /// rather than being dropped on a guess.
  Future<Set<String>> _continueWatchingIdsIn(Set<String> libraryIds) async {
    final pages = await Future.wait([
      for (final libraryId in libraryIds)
        () async {
          final params = _hubCatalogParams('library:$libraryId:continue_watching');
          if (params == null) return const <Map<String, dynamic>>[];
          try {
            return (await _pageAt('/api/v2/catalog', params, offset: 0, limit: continueWatchingFullListMax)).items;
          } catch (e) {
            appLogger.d('SiloClient: hidden library Continue Watching unavailable', error: e.runtimeType);
            return const <Map<String, dynamic>>[];
          }
        }(),
    ]);
    return {
      for (final rows in pages)
        for (final item in SiloMappers.items(rows, _ctx)) item.id,
    };
  }

  /// The most Continue Watching cards "View All" reads from one section.
  static const continueWatchingFullListMax = 200;

  /// A Continue Watching section's cards, [count] of them (all, up to
  /// [continueWatchingFullListMax], when null). The Home row is capped at
  /// [sectionRowMaxItems], so Discover's probe for one card more than it shows
  /// never saw a 21st and the row had no View All, unlike Silo's apps (which
  /// open the row's full page). When the row may hold more than it carried,
  /// the section's own catalog list is read instead, in the same order and
  /// with the same `progress_updated_at` stamps; if that fails, the row's
  /// cards are kept.
  Future<List<Map<String, dynamic>>> _continueWatchingRows(
    Map<String, dynamic> section,
    int? count,
    _SiloHomeRead read,
  ) async {
    final sectionId = section['id'].toString();
    final rows = await _sectionItems(section, '/api/v2/home/sections/${_seg(sectionId)}/items', read: read);
    final total = (section['total_count'] as num?)?.toInt();
    final wanted = count ?? continueWatchingFullListMax;
    final mayHoldMore = (total != null && total > rows.length) || rows.length >= sectionRowMaxItems;
    if (rows.length >= wanted || !mayHoldMore) return rows;
    final params = _hubCatalogParams('home:$sectionId');
    if (params == null) return rows;
    try {
      final page = await _pageAt('/api/v2/catalog', params, offset: 0, limit: wanted);
      return page.items.length > rows.length ? page.items : rows;
    } catch (e) {
      if (isTransientHomeReadFailure(e)) read.incomplete = true;
      appLogger.d('SiloClient: Continue Watching full list unavailable', error: e.runtimeType);
      return rows;
    }
  }

  /// Silo already orders Continue Watching newest first, mixing resumable
  /// cards (with `progress_updated_at`) and next-up episodes (ordered by when
  /// the previous episode was finished, with no timestamp of their own). The
  /// shelf re-sorts by [MediaItem.recencySortKey], which would fall back to a
  /// next-up episode's *added* date and scatter it, so each row gets a
  /// recency that falls down the list: its own watch time, kept at least a
  /// second below the row above (Dart's sort is not stable, so no two rows may
  /// tie). The first row without a time of its own takes the newest time in the
  /// list ([now] when none has one). Silo's order is kept exactly, and the rows
  /// still interleave by time with other servers'.
  @visibleForTesting
  static List<MediaItem> continueWatchingInServerOrder(List<MediaItem> items, {int? now}) {
    if (items.isEmpty) return items;
    final known = [for (final item in items) item.lastViewedAt].whereType<int>();
    int? previous;
    return [
      for (final item in items)
        () {
          final own = item.lastViewedAt;
          final int key;
          if (previous == null) {
            key =
                own ??
                (known.isEmpty ? (now ?? DateTime.now().millisecondsSinceEpoch ~/ 1000) : known.reduce(math.max));
          } else {
            key = math.min(own ?? previous! - 1, previous! - 1);
          }
          previous = key;
          return item.copyWith(raw: {...?item.raw, MediaItem.continueWatchingRecencyKey: key});
        }(),
    ];
  }

  @override
  Future<List<MediaHub>> fetchGlobalHubs({
    int limit = defaultHubPreviewLimit,
    bool includePlaybackHubs = true,
    HubFetchDiagnostics? diagnostics,
  }) async {
    final _SiloHomeRead read;
    try {
      read = await _homeRead();
    } catch (e) {
      diagnostics?.recordFailure(e);
      return const [];
    }
    final sections = read.sections;
    final collections = await _collectionRowContext(sections, home: true);
    final hubs = await Future.wait([
      for (final section in sections)
        if (section['id']?.toString() case final sectionId?)
          if (isCollectionRow(section))
            Future.value(
              _collectionRowHub(
                id: 'home:$sectionId',
                section: section,
                shownLibraries: collections.shownLibraries,
                profileNames: collections.profileNames,
              ),
            )
          else if (includePlaybackHubs || !_playbackSectionTypes.contains(section['section_type']))
            _sectionItems(section, '/api/v2/home/sections/${_seg(sectionId)}/items', read: read).then(
              (rows) => _hub(
                id: 'home:$sectionId',
                section: section,
                rows: rows,
                limit: limit,
                // A row filtered to one library opens its titles there.
                openInLibrary: _sectionLibrary(section),
              ),
            ),
    ]);
    return hubs.where((hub) => hub.items.isNotEmpty).toList();
  }

  // ---------------------------------------------------------------------------
  // Recommendations (Silo's "For You")
  // ---------------------------------------------------------------------------

  /// Set once the server answered that it has no Discover feed (404/405/501):
  /// it is not asked again for this client's life.
  bool _discoverUnsupported = false;

  /// The longest a Discover read may take. Home never waits for it (the rows
  /// are added when they arrive), and the server blends upcoming airings and
  /// renders every card, which can take a while on a large library.
  static const discoverReadTimeout = Duration(seconds: 60);

  @visibleForTesting
  Duration recommendationsReadTimeout = discoverReadTimeout;

  /// The rows of `GET /recommendations/discover` for this connection's
  /// profile (the feed of Silo's For You page), read through the offline
  /// cache like the Home rows (a failed read serves the last answer when
  /// there is one). Each outcome is logged at info level, without ids.
  @override
  Future<List<MediaHub>?> fetchPersonalRecommendationHubs() async {
    if (_discoverUnsupported) return const [];
    final stopwatch = Stopwatch()..start();
    String took() => '${(stopwatch.elapsedMilliseconds / 1000).toStringAsFixed(1)} s';
    final abort = AbortController();
    try {
      final data = await _cachedGet(
        SiloDiscover.path,
        query: {'image_size': _imageSize},
        abort: abort,
        timeout: recommendationsReadTimeout,
        // A little past the request's own budget, so a request that times
        // out there can still be answered from the last cached feed.
      ).timeout(recommendationsReadTimeout + const Duration(seconds: 5));
      if (data == null) {
        appLogger.i(
          isOfflineMode
              ? 'Silo recommendations: offline, none saved'
              : 'Silo recommendations: unreadable answer after ${took()}',
        );
        return null;
      }
      final hubs = _discoverHubs(SiloDiscover.rows(data));
      if (hubs.isEmpty) {
        appLogger.i('Silo recommendations: empty feed after ${took()} (no recommendations for this profile yet)');
      } else {
        appLogger.i('Silo recommendations: ${hubs.length} rows after ${took()}');
      }
      return hubs;
    } on TimeoutException {
      abort.abort();
      appLogger.i('Silo recommendations: timed out after ${took()}');
      return null;
    } on MediaServerHttpException catch (e) {
      if (const {404, 405, 501}.contains(e.statusCode)) {
        _discoverUnsupported = true;
        appLogger.i('Silo recommendations: none, the server has no recommendations feed (status ${e.statusCode})');
        return const [];
      }
      final status = e.statusCode;
      appLogger.i(
        'Silo recommendations: unavailable after ${took()} '
        '(${status == null ? e.type.name : 'status $status'})',
      );
      return null;
    } catch (e) {
      appLogger.i('Silo recommendations: unavailable after ${took()} (${e.runtimeType})');
      return null;
    }
  }

  List<MediaHub> _discoverHubs(List<SiloDiscoverRow> rows) => [
    for (final row in rows)
      if (SiloMappers.items(row.items, _ctx) case final items when items.isNotEmpty)
        MediaHub(
          id: row.id,
          identifier: row.id,
          title: row.title.isEmpty
              ? SiloSectionTitles.localize(titleKey: 'home.section.recommendedForYou', fallback: 'Recommended for You')
              : row.title,
          type: _hubType(items),
          items: items,
          size: items.length,
          // Discover rows have no full page in Silo's apps (no "Explore all").
          more: false,
          serverId: serverId,
          serverName: serverName,
          personalRecommendations: true,
        ),
  ];

  @override
  Future<List<MediaHub>> fetchLibraryHubs(
    String libraryId, {
    required String libraryName,
    int limit = defaultHubPreviewLimit,
    bool includePlaybackHubs = true,
    MediaKind? libraryKind,
    HubFetchDiagnostics? diagnostics,
  }) async {
    _libraryTitles[libraryId] = libraryName;
    final Map<String, dynamic>? data;
    try {
      data = await _sectionList('/api/v2/library/${_seg(libraryId)}/sections');
    } catch (e) {
      diagnostics?.recordFailure(e);
      return const [];
    }
    final hubs = <MediaHub>[];
    final sections = _itemsOf(data, 'sections');
    final collections = await _collectionRowContext(sections, home: false);
    for (final section in sections) {
      final sectionId = section['id']?.toString();
      if (sectionId == null) continue;
      if (isCollectionRow(section)) {
        final hub = _collectionRowHub(
          id: 'library:$libraryId:$sectionId',
          section: section,
          libraryId: libraryId,
          profileNames: collections.profileNames,
        );
        if (hub.items.isNotEmpty) hubs.add(hub);
        continue;
      }
      if (!includePlaybackHubs && _playbackSectionTypes.contains(section['section_type'])) continue;
      final rows = await _sectionItems(section, '/api/v2/library/${_seg(libraryId)}/sections/${_seg(sectionId)}/items');
      final hubId = 'library:$libraryId:$sectionId';
      final collectionTitles = _isCollectionTitlesRow(section);
      if (collectionTitles) {
        _collectionTitlesHubs.add(hubId);
      } else {
        _collectionTitlesHubs.remove(hubId);
      }
      final hub = _hub(
        id: hubId,
        section: section,
        rows: rows,
        limit: limit,
        libraryId: libraryId,
        // The library's rows open titles in it, except a collection's.
        openInLibrary: collectionTitles ? null : libraryId,
      );
      if (hub.items.isNotEmpty) hubs.add(hub);
    }
    return hubs;
  }

  @override
  Future<List<MediaHub>> fetchRelatedHubs(String id, {int count = 10}) async {
    // Not a record's `.wait`: that hides the reason of a failed read.
    final [boxSet, collections, similar] = await Future.wait([
      _movieBoxSetHub(id),
      _itemCollectionsHub(id),
      _similarHub(id, count),
    ]);
    // A movie page's box set row sits above More Like This, as in Silo's
    // apps; the collections holding the title sit between them (Silo Android
    // #1007, as on the web).
    return [?boxSet, ?collections, ?similar];
  }

  // ---------------------------------------------------------------------------
  // Show Next Up (Silo Android #994)
  // ---------------------------------------------------------------------------

  ({int seconds, DateTime readAt})? _nextUpPromptSeconds;
  Future<int>? _nextUpPromptInFlight;

  /// How many seconds before the end of an episode its Play Next prompt
  /// opens: the profile's Show Next Up setting (`playback.next_up_prompt_seconds`,
  /// 0 = at the end). Read once per 10 minutes, one read in flight; a failed
  /// read answers the last value, else Silo's default of 30.
  Future<int> nextUpPromptSeconds() {
    final known = _nextUpPromptSeconds;
    if (known != null && DateTime.now().difference(known.readAt) < _searchCapabilitiesFreshness) {
      return Future.value(known.seconds);
    }
    return _nextUpPromptInFlight ??= () async {
      try {
        final body = await _readOptionalJson(
          '/api/v2/settings/values/effective',
          query: {
            'keys': const [SiloNextUpPrompt.settingKey],
          },
        );
        final seconds = SiloNextUpPrompt.secondsFromEffective(body) ?? SiloNextUpPrompt.defaultSeconds;
        _nextUpPromptSeconds = (seconds: seconds, readAt: DateTime.now());
        return seconds;
      } catch (e) {
        appLogger.d('SiloClient: Show Next Up setting unavailable', error: e.runtimeType);
        return known?.seconds ?? SiloNextUpPrompt.defaultSeconds;
      } finally {
        _nextUpPromptInFlight = null;
      }
    }();
  }

  // ---------------------------------------------------------------------------
  // The collections holding a title (Silo Android #1007, silo-server #4528)
  // ---------------------------------------------------------------------------

  /// Titles a single collection's preview shows, as Silo's apps and web do.
  static const itemCollectionPreviewLimit = 6;

  /// How long a search capabilities answer is used before it is read again.
  static const _searchCapabilitiesFreshness = Duration(minutes: 10);

  ({Map<String, dynamic> data, DateTime readAt})? _searchCapabilities;
  Future<Map<String, dynamic>>? _searchCapabilitiesInFlight;

  /// `GET /catalog/search/capabilities` for this connection's profile: one
  /// read in flight, an answer kept for 10 minutes, a failure not kept.
  Future<Map<String, dynamic>> _readSearchCapabilities() {
    final known = _searchCapabilities;
    if (known != null && DateTime.now().difference(known.readAt) < _searchCapabilitiesFreshness) {
      return Future.value(known.data);
    }
    return _searchCapabilitiesInFlight ??= () async {
      try {
        final data = await _api.getJson('/api/v2/catalog/search/capabilities').timeout(_capabilityReadTimeout * 2);
        _searchCapabilities = (data: data, readAt: DateTime.now());
        return data;
      } finally {
        _searchCapabilitiesInFlight = null;
      }
    }();
  }

  /// The last collections row each page showed, so a failed refresh keeps it
  /// on screen (as Silo's apps do) while a failed first read shows none.
  final Map<String, MediaHub?> _itemCollectionRows = {};

  /// The collections row of a movie or series page (Silo Android #1007):
  /// when one collection holds the title, up to six of its other titles under
  /// its name and then its card (Silo's "Explore all"); when several do, an
  /// "Also in" row of their cards. Only a movie or series asks, and only on a
  /// server whose search capabilities advertise `item_collections`, so older
  /// servers never see `GET /catalog/items/{id}/collections`. No collection
  /// (or none Plezilo shows) means no row; a failed read keeps the row this
  /// page showed last, else shows none.
  Future<MediaHub?> _itemCollectionsHub(String id) async {
    try {
      final detail = await _recentItemDetail(id);
      if (detail == null) return null;
      final kind = SiloMappers.itemKind(detail['type']?.toString());
      if (kind != MediaKind.movie && kind != MediaKind.show) return null;
      final capabilities = await _readSearchCapabilities();
      if (capabilities['item_collections'] != true) return null;
      final libraryId = detail['library_id']?.toString();
      final data = await _api.getJson(
        '/api/v2/catalog/items/${_seg(id)}/collections',
        query: {'library_id': ?libraryId},
      );
      final hub = await _itemCollectionsRow(id, data);
      _itemCollectionRows[id] = hub;
      return hub;
    } catch (e) {
      appLogger.d('SiloClient: collections holding the title unavailable', error: e.runtimeType);
      return _itemCollectionRows[id];
    }
  }

  /// The row for a `listCatalogItemCollections` answer (`items`: the
  /// collection cards, server ones first; `preview_items`: other titles of
  /// the collection, filled only when one holds the title). Cards decode on
  /// their own and server collections show only from libraries Plezilo lists,
  /// as on Home.
  Future<MediaHub?> _itemCollectionsRow(String id, Map<String, dynamic> data) async {
    final cards = data['items'];
    if (cards is! List) throw const FormatException('Missing collection items.');
    final section = <String, dynamic>{
      'section_type': 'collection_posters',
      'title': SiloCollectionCards.alsoInTitle,
      'collections': cards,
    };
    final context = await _collectionRowContext([section], home: true);
    final alsoIn = _collectionRowHub(
      id: 'item-collections:$id',
      section: section,
      shownLibraries: context.shownLibraries,
      profileNames: context.profileNames,
    );
    if (alsoIn.items.isEmpty) return null;
    final only = alsoIn.items.length == 1 ? alsoIn.items.single : null;
    final previewRows = data['preview_items'];
    final preview = only == null || previewRows is! List
        ? const <MediaItem>[]
        : SiloMappers.items(previewRows, _ctx).where((item) => item.id != id).take(itemCollectionPreviewLimit).toList();
    if (only == null || preview.isEmpty) {
      return MediaHub(
        id: alsoIn.id,
        identifier: 'item_collections',
        title: alsoIn.title,
        type: MediaKind.collection.id,
        items: alsoIn.items,
        size: alsoIn.items.length,
        serverId: serverId,
        serverName: serverName,
      );
    }
    return MediaHub(
      id: 'item-collection:$id',
      identifier: 'item_collection_preview',
      title: only.title ?? '',
      type: _hubType(preview),
      items: [...preview, only],
      size: preview.length + 1,
      serverId: serverId,
      serverName: serverName,
    );
  }

  Future<MediaHub?> _similarHub(String id, int count) async {
    try {
      final data = await _api.getJson(
        '/api/v2/recommendations/similar/${_seg(id)}',
        query: {'limit': count.clamp(1, 50)},
      );
      final items = SiloMappers.items(_itemsOf(data), _ctx);
      if (items.isEmpty) return null;
      return MediaHub(
        id: 'similar:$id',
        identifier: 'similar',
        title: t.discover.moreLikeThis,
        type: _hubType(items),
        items: items,
        size: items.length,
        serverId: serverId,
        serverName: serverName,
      );
    } on MediaServerHttpException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  /// The box set row of a movie page (Silo Android #646): the box set's
  /// movies in release order, then the box set itself as a card that opens
  /// its page (Silo's "Explore all"). Only a movie asks, and only while its
  /// library (or, when the detail names none, any library) has box sets on,
  /// so servers without box sets are never asked. `GET
  /// /catalog/items/{id}/box-set` answers `{}` for a movie in no box set. A
  /// failed read shows no row; it never costs the page its other rows.
  Future<MediaHub?> _movieBoxSetHub(String id) async {
    if (!_hasBoxSets()) return null;
    try {
      final detail = await _recentItemDetail(id);
      if (detail == null || SiloMappers.itemKind(detail['type']?.toString()) != MediaKind.movie) return null;
      final libraryId = detail['library_id']?.toString();
      if (!_hasBoxSets(libraryId)) return null;
      final data = await _api.getJson('/api/v2/catalog/items/${_seg(id)}/box-set', query: {'library_id': ?libraryId});
      final boxSetData = data['box_set'];
      if (boxSetData is! Map<String, dynamic>) return null;
      final mapped = _mapBoxSetDetail(boxSetData, fallbackLibraryId: libraryId);
      if (mapped == null || mapped.movies.isEmpty) return null;
      return MediaHub(
        id: 'boxset:${mapped.boxSet.id}',
        identifier: 'box_set',
        title: mapped.boxSet.title ?? '',
        type: MediaKind.movie.id,
        items: [...mapped.movies, mapped.boxSet],
        size: mapped.movies.length + 1,
        serverId: serverId,
        serverName: serverName,
      );
    } catch (e) {
      appLogger.d('SiloClient: movie box set unavailable', error: e.runtimeType);
      return null;
    }
  }

  /// Local extras (trailers, featurettes, …) from the item detail's
  /// `extras[]`. They play through the normal playback flow with their own
  /// `content_id` and `file_id`, as in Silo's apps.
  @override
  Future<List<MediaItem>> fetchExtras(String id) async => SiloMappers.extras(await _recentItemDetail(id), _ctx);

  /// YouTube videos from the item detail's `videos[]`.
  @override
  Future<List<RemoteTrailer>> fetchRemoteTrailers(String id) async =>
      SiloMappers.remoteTrailers(await _recentItemDetail(id));

  /// `GET /catalog?source=section` parameters for a hub id built by
  /// [fetchGlobalHubs] / [fetchLibraryHubs].
  Map<String, dynamic>? _hubCatalogParams(String hubId) {
    if (hubId.startsWith('home:')) {
      return {'source': 'section', 'section_id': hubId.substring(5), 'scope': 'home', 'image_size': _imageSize};
    }
    if (hubId.startsWith('library:')) {
      final rest = hubId.substring(8);
      final colon = rest.indexOf(':');
      if (colon <= 0) return null;
      return {
        'source': 'section',
        'library_id': rest.substring(0, colon),
        'section_id': rest.substring(colon + 1),
        'scope': 'library',
        'image_size': _imageSize,
      };
    }
    return null;
  }

  @override
  Future<List<MediaItem>> fetchMoreHubItems(String hubId, {int? limit}) async {
    final page = await fetchMoreHubItemsPage(hubId, start: 0, size: limit ?? 100);
    return page.items;
  }

  @override
  Future<LibraryPage<MediaItem>> fetchMoreHubItemsPage(
    String hubId, {
    int? start,
    int? size,
    AbortController? abort,
  }) async {
    final params = _hubCatalogParams(hubId);
    if (params == null) return const LibraryPage(items: [], totalCount: 0);
    final offset = start ?? 0;
    final limit = size ?? 50;
    final page = await _pageAt('/api/v2/catalog', params, offset: offset, limit: limit, abort: abort);
    final libraryId = params['library_id'] as String?;
    return _libraryPage(
      page,
      offset: offset,
      limit: limit,
      libraryId: libraryId,
      // A library row's page opens titles in that library, except a
      // collection row's; Home's row pages open them in none.
      openInLibrary: _collectionTitlesHubs.contains(hubId) ? null : libraryId,
    );
  }

  @override
  Future<LibraryPage<MediaItem>> fetchPersonMediaPage(
    String personId, {
    int? start,
    int? size,
    AbortController? abort,
  }) async {
    final offset = start ?? 0;
    final limit = size ?? 50;
    final page = await _pageAt(
      '/api/v2/catalog',
      {'source': 'person', 'person_id': personId, 'sort': '-year', 'image_size': _imageSize},
      offset: offset,
      limit: limit,
      abort: abort,
    );
    return _libraryPage(page, offset: offset, limit: limit);
  }

  // ---------------------------------------------------------------------------
  // Watch state
  // ---------------------------------------------------------------------------

  @override
  Future<void> markWatched(MediaItem item) async {
    await _api.send('POST', '/api/v2/watched/${_seg(await _writeId(item))}');
  }

  @override
  Future<void> markUnwatched(MediaItem item) async {
    await _api.send('DELETE', '/api/v2/watched/${_seg(await _writeId(item))}');
  }

  /// Silo writes take real content ids. A synthetic season id (from an
  /// episode card) is resolved to its season's content id; writing to the
  /// series instead would change every season.
  Future<String> _writeId(MediaItem item) async {
    final synthetic = SiloMappers.parseSyntheticSeasonId(item.id);
    if (synthetic == null) return item.id;
    if (_syntheticSeasonIds[item.id] case final real?) return real;
    await _fetchSeason(synthetic.seriesId, synthetic.seasonNumber, id: item.id);
    if (_syntheticSeasonIds[item.id] case final real?) return real;
    throw UnsupportedError('Silo season ${synthetic.seasonNumber} of ${synthetic.seriesId} has no content id');
  }

  /// Silo Android's `HomeDismissal`: a card with a progress stamp leaves
  /// `continue_watching` against that exact `progress_updated_at` (playing it
  /// again brings it back); a card without one but with a series (a Next Up
  /// episode) leaves `next_up`, keyed by its series. Item detail never carries
  /// the stamp, so a card with neither cannot be removed: that throws rather
  /// than reporting a removal the server never saw.
  @override
  Future<void> removeFromContinueWatching(MediaItem item) async {
    final raw = item.raw;
    final updatedAt = _nonEmpty(raw?['progress_updated_at']);
    if (updatedAt != null && raw?['item_source'] != 'next_up') {
      await _api.send(
        'PUT',
        '/api/v2/home/dismissals/continue_watching/${_seg(item.id)}',
        body: {'progress_updated_at': updatedAt},
      );
      return;
    }
    final seriesId =
        _nonEmpty(raw?['series_id']) ??
        (item.kind == MediaKind.episode ? _nonEmpty(item.grandparentId) : null) ??
        (item.kind == MediaKind.show ? item.id : null);
    if (seriesId == null) {
      throw MediaServerHttpException(
        type: MediaServerHttpErrorType.unknown,
        message: 'Silo cannot remove this card from Continue Watching: it has no progress stamp or series',
        display: t.messages.cannotRemoveFromContinueWatching,
      );
    }
    await _api.send('PUT', '/api/v2/home/dismissals/next_up/${_seg(item.id)}', body: {'series_id': seriesId});
  }

  /// [rating] is Plezy's 0–10 scale; Silo stores 1–5. A non-positive value
  /// clears the rating.
  @override
  Future<void> rate(MediaItem item, double rating) async {
    final path = '/api/v2/ratings/${_seg(await _writeId(item))}';
    if (rating <= 0) {
      final response = await _api.request('DELETE', path);
      if (response.statusCode != 404) throwIfHttpError(response);
      return;
    }
    await _api.send('PUT', path, body: {'rating': (rating / 2).round().clamp(1, 5)});
  }

  @override
  Future<void> setFavorite(MediaItem item, bool isFavorite) => setMembership(item, SiloMembership.favorite, isFavorite);

  /// Puts [item] on, or takes it off, the profile's Watchlist.
  Future<void> setWatchlist(MediaItem item, bool inWatchlist) =>
      setMembership(item, SiloMembership.watchlist, inWatchlist);

  /// `PUT` (add) or `DELETE` (remove) `/api/v2/{watchlist|favorites}/{content_id}`
  /// (204), as Silo's apps write them. Throws on a refusal.
  Future<void> setMembership(MediaItem item, SiloMembership kind, bool value) async {
    await _api.send(value ? 'PUT' : 'DELETE', '/api/v2/${kind.pathSegment}/${_seg(await _writeId(item))}');
  }

  /// The profile's own collections, for the Add to Collection picker.
  late final SiloPersonalCollections personalCollections = SiloPersonalCollections(
    _api,
    profileId: _connection.profileId,
  );

  /// Watchlist and Favorites state for this connection, with the session's
  /// presses (see [SiloMembershipStore]).
  @override
  Set<SiloMembership> get membershipKinds => const {SiloMembership.watchlist, SiloMembership.favorite};

  @override
  late final SiloMembershipStore memberships = SiloMembershipStore(
    serverId: serverId.value,
    write: (item, kind, value) => setMembership(item, kind, value),
  );

  // ---------------------------------------------------------------------------
  // Playlists (not in the Silo v2 contract)
  // ---------------------------------------------------------------------------

  @override
  Future<LibraryPage<MediaPlaylist>> fetchPlaylistsPage({
    String playlistType = 'video',
    bool? smart,
    int? start,
    int? size,
    AbortController? abort,
  }) async => const LibraryPage(items: [], totalCount: 0);

  @override
  Future<MediaPlaylist?> fetchPlaylistMetadata(String id) async => null;

  @override
  Future<LibraryPage<MediaItem>> fetchPlaylistPage(String id, {int? start, int? size, AbortController? abort}) async =>
      const LibraryPage(items: [], totalCount: 0);

  static Never _unsupported(String what) => throw UnsupportedError('Silo does not support $what.');

  @override
  Future<MediaPlaylist?> createPlaylist({required String title, required List<MediaItem> items}) =>
      _unsupported('playlists');

  @override
  Future<bool> addToPlaylist({required String playlistId, required List<MediaItem> items}) => _unsupported('playlists');

  @override
  Future<bool> deletePlaylist(MediaPlaylist playlist) => _unsupported('playlists');

  @override
  Future<bool> movePlaylistItem({
    required String playlistId,
    required MediaItem item,
    required int newIndex,
    required MediaItem? afterItem,
  }) => _unsupported('playlists');

  @override
  Future<bool> removeFromPlaylist({required String playlistId, required MediaItem item}) => _unsupported('playlists');

  // ---------------------------------------------------------------------------
  // Collections (read-only library collections)
  // ---------------------------------------------------------------------------

  String _collectionId(String libraryId, String collectionId, {required bool personal}) =>
      '${personal ? _userCollectionPrefix : _collectionPrefix}$libraryId:$collectionId';

  ({String libraryId, String collectionId, bool personal})? _parseCollectionId(String id) {
    final personal = id.startsWith(_userCollectionPrefix);
    if (!personal && !id.startsWith(_collectionPrefix)) return null;
    final rest = id.substring((personal ? _userCollectionPrefix : _collectionPrefix).length);
    final colon = rest.indexOf(':');
    if (colon <= 0) return null;
    return (libraryId: rest.substring(0, colon), collectionId: rest.substring(colon + 1), personal: personal);
  }

  final Map<String, MediaItem> _collections = {};

  static String? _nonEmpty(Object? value) {
    final text = value?.toString().trim();
    return text == null || text.isEmpty ? null : text;
  }

  /// Silo's items carry their own list state (`user_state`).
  @override
  Future<void> ensureMemberships() async {}

  /// Section reads don't name the collection, so it comes from the profile's
  /// layout of the page the row is on (Silo Android #1593).
  @override
  Future<MediaItem?> collectionOfRow(MediaHub hub) async {
    if (isOfflineMode || !_isCollectionTitlesRow({'section_type': hub.identifier})) return null;
    final row = _hubCatalogParams(hub.id);
    if (row == null) return null;
    final libraryId = row['library_id'] as String?;
    try {
      final layout = await _api.getJson(
        '/api/v2/profile/sections/settings',
        query: {'scope': row['scope'], 'library_id': ?libraryId},
      );
      final items = layout['items'];
      for (final setting in items is List ? items : const <Object?>[]) {
        if (setting is! Map || setting['id']?.toString() != row['section_id']) continue;
        final config = setting['config'];
        if (setting['hidden'] == true || config is! Map) return null;
        // A row that names both shows the personal one, as the server decides it.
        final personal = _nonEmpty(config['user_collection_id']);
        final id = personal ?? _nonEmpty(config['library_collection_id']);
        if (id == null) return null;
        // Not [_mapCollection]: this knows only the title, not the card.
        return MediaItem.silo(
          id: _collectionId(libraryId ?? _anyLibrary, id, personal: personal != null),
          kind: MediaKind.collection,
          title: hub.title,
          libraryId: libraryId,
          serverId: serverId,
          serverName: serverName,
        );
      }
    } catch (e) {
      appLogger.d('SiloClient: the collection of a row is unavailable', error: e.runtimeType);
    }
    return null;
  }

  /// A collection card ([libraryId] [_anyLibrary] for one opened from Home,
  /// which belongs to no one library here).
  MediaItem _mapCollection(String libraryId, Map<String, dynamic> json, {required bool personal}) {
    final id = _collectionId(libraryId, json['id'].toString(), personal: personal);
    final poster = json['poster_url'];
    final backdrop = _nonEmpty(json['backdrop_url']);
    final itemLibraryId = libraryId == _anyLibrary ? null : libraryId;
    final item = MediaItem.silo(
      id: id,
      kind: MediaKind.collection,
      title: _nonEmpty(json['title']) ?? _nonEmpty(json['name']),
      // The contract's field is `description`; `overview` is kept for older
      // answers. The server sends "" for none.
      summary: _nonEmpty(json['description']) ?? _nonEmpty(json['overview']),
      thumbPath: poster is String && poster.isNotEmpty ? _api.resolveUrl(poster) : null,
      // Only a row of collections' server cards carry one (silo-server
      // #4415); presigned, so it is used as it came.
      artPath: backdrop == null ? null : _api.resolveUrl(backdrop),
      leafCount: (json['item_count'] as num?)?.toInt(),
      childCount: (json['item_count'] as num?)?.toInt(),
      libraryId: itemLibraryId,
      libraryTitle: _libraryTitles[itemLibraryId],
      serverId: serverId,
      serverName: serverName,
      raw: json,
    );
    _collections[id] = item;
    return item;
  }

  Future<MediaItem?> _collectionItem(String id) async {
    final cached = _collections[id];
    if (cached != null) return cached;
    final parsed = _parseCollectionId(id);
    // A Home card's collection is only known from the Home row it came in.
    if (parsed == null || parsed.libraryId == _anyLibrary) return null;
    await fetchCollectionsPage(parsed.libraryId);
    return _collections[id];
  }

  /// A library's Collections tab in display order: its groups and the
  /// ungrouped bucket by `sort_order`, then any curated collection only the
  /// flat `collections` list names (older servers send nothing else). Cards
  /// of a `user_collections` group are personal collections; a curated card
  /// takes the flat list's full row under it (the card has no description).
  /// Each collection appears once per kind.
  List<({Map<String, dynamic> json, bool personal})> _collectionTabRows(Map<String, dynamic>? data) {
    final flat = {
      for (final row in _itemsOf(data, 'collections'))
        if (row['id'] != null) row['id'].toString(): row,
    };
    final sections = <({num order, int index, bool personal, List<Map<String, dynamic>> rows})>[];
    final groups = _itemsOf(data, 'groups');
    for (var i = 0; i < groups.length; i++) {
      final group = groups[i];
      sections.add((
        order: (group['sort_order'] as num?) ?? i,
        index: i,
        personal: group['kind'] == 'user_collections',
        rows: _itemsOf(group, 'collections'),
      ));
    }
    final ungrouped = data?['ungrouped'];
    if (ungrouped is Map<String, dynamic>) {
      sections.add((
        order: (ungrouped['sort_order'] as num?) ?? double.infinity,
        index: groups.length,
        personal: false,
        rows: _itemsOf(ungrouped, 'collections'),
      ));
    }
    sections.sort((a, b) {
      final byOrder = a.order.compareTo(b.order);
      return byOrder != 0 ? byOrder : a.index.compareTo(b.index);
    });
    final seen = <String>{};
    final out = <({Map<String, dynamic> json, bool personal})>[];
    void add(Map<String, dynamic> row, {required bool personal}) {
      final id = row['id']?.toString();
      if (id == null || !seen.add('${personal ? 'u' : 'c'}:$id')) return;
      out.add((json: personal ? row : {...?flat[id], ...row}, personal: personal));
    }

    for (final section in sections) {
      for (final row in section.rows) {
        add(row, personal: section.personal);
      }
    }
    for (final row in flat.values) {
      add(row, personal: false);
    }
    return out;
  }

  @override
  Future<LibraryPage<MediaItem>> fetchCollectionsPage(
    String libraryId, {
    int? start,
    int? size,
    AbortController? abort,
  }) async {
    final data = await _cachedGet('/api/v2/library/${_seg(libraryId)}/collections', abort: abort);
    final items = [
      for (final row in _collectionTabRows(data)) _mapCollection(libraryId, row.json, personal: row.personal),
    ];
    return _slice(items, start, size);
  }

  @override
  Future<LibraryPage<MediaItem>> fetchCollectionPage(
    String collectionId, {
    int? start,
    int? size,
    AbortController? abort,
    String? libraryId,
    String? libraryTitle,
  }) async {
    if (SiloMappers.parseBoxSetId(collectionId) != null) {
      return _slice((await _boxSet(collectionId, abort: abort))?.movies ?? const [], start, size);
    }
    final parsed = _parseCollectionId(collectionId);
    if (parsed == null) return const LibraryPage(items: [], totalCount: 0);
    final offset = start ?? 0;
    final limit = size ?? 50;
    // Every member the viewer sees, the titles its card counts, wherever it
    // was opened from (Silo Android #1362): a collection can hold titles of
    // several libraries, so no library narrows it or names its titles.
    final page = await _pageAt(
      '/api/v2/catalog',
      {
        // Silo Android/TV: a `user_collections` group's card reads its titles
        // from the personal source, everything else from the library's.
        'source': parsed.personal ? 'user_collection' : 'library_collection',
        'collection_id': parsed.collectionId,
        'image_size': _imageSize,
      },
      offset: offset,
      limit: limit,
      abort: abort,
    );
    return _libraryPage(page, offset: offset, limit: limit);
  }

  @override
  Future<List<CollectionMembership>> fetchCollectionMemberships(Set<String> itemIds, {AbortController? abort}) async =>
      const [];

  @override
  Future<String?> createCollection({
    required String libraryId,
    required String title,
    required List<MediaItem> items,
    MediaKind? itemKind,
  }) => _unsupported('editing collections');

  @override
  Future<bool> addToCollection({required String collectionId, required List<MediaItem> items}) =>
      _unsupported('editing collections');

  @override
  Future<bool> removeFromCollection({required String collectionId, required MediaItem item}) =>
      _unsupported('editing collections');

  @override
  Future<bool> deleteCollection(MediaItem collection) => _unsupported('editing collections');

  @override
  Future<bool> deleteMediaItem(MediaItem item) => _unsupported('deleting media');

  @override
  Future<MediaFileInfo?> getFileInfo(MediaItem item) async => null;

  // ---------------------------------------------------------------------------
  // Images and identity
  // ---------------------------------------------------------------------------

  /// Silo hands out ready-made, self-authorising artwork URLs; the mapper has
  /// already made them absolute, so they are used as they are (never with an
  /// `Authorization` header, and never re-encoded).
  @override
  String thumbnailUrl(String? path, {int? width, int? height, bool cover = true}) =>
      path == null || path.isEmpty ? '' : _api.resolveUrl(path);

  @override
  String externalImageUrl(String url, {int? width, int? height, bool cover = true}) => url;

  @override
  Map<String, String> get streamHeaders => {..._api.device.toHeaders(), ..._api.authHeaders(includeProfile: false)};

  @override
  Future<ExternalIds> fetchExternalIds(String itemId) async {
    final item = await fetchItem(itemId);
    final raw = item?.raw;
    if (raw == null) return const ExternalIds();
    int? asInt(Object? v) => v is num ? v.toInt() : int.tryParse(v?.toString() ?? '');
    final imdb = raw['imdb_id']?.toString();
    return ExternalIds(
      imdb: imdb == null || imdb.isEmpty ? null : imdb,
      tmdb: asInt(raw['tmdb_id']),
      tvdb: asInt(raw['tvdb_id']),
    );
  }

  /// Title search narrowed by kind and year, then confirmed by external id
  /// where the rows carry one.
  @override
  Future<List<MediaItem>?> findByExternalIds(
    ExternalIds ids, {
    required MediaKind kind,
    List<String> titles = const [],
    int? year,
    String? plexGuid,
    ExternalSeasonRef? season,
  }) async {
    // Audiobooks (Silo's "albums") carry no external ids to match.
    final type = kind == MediaKind.album ? null : SiloMappers.catalogType(kind);
    if (type == null || titles.isEmpty) return null;
    final matches = <String, MediaItem>{};
    for (final title in titles.take(3)) {
      final response = await _api.send(
        'GET',
        '/api/v2/catalog',
        query: {'source': 'query', 'q': title, 'type': type, 'limit': 20, 'image_size': _imageSize},
      );
      final data = response.data is Map<String, dynamic> ? response.data as Map<String, dynamic> : null;
      for (final item in SiloMappers.items(_itemsOf(data), _ctx)) {
        if (item.kind != kind) continue;
        final raw = item.raw ?? const {};
        final tmdb = raw['tmdb_id']?.toString();
        final imdb = raw['imdb_id']?.toString();
        final idMatch = (ids.tmdb != null && tmdb == ids.tmdb.toString()) || (ids.imdb != null && imdb == ids.imdb);
        final idKnown = tmdb != null || imdb != null;
        final yearMatch = year == null || item.year == null || (item.year! - year).abs() <= 1;
        final titleMatch = (item.title ?? '').toLowerCase() == title.toLowerCase();
        if (idMatch || (!idKnown && yearMatch && titleMatch)) matches[item.id] = item;
      }
    }
    return matches.values.toList();
  }

  @override
  LiveTvSupport get liveTv => const _SiloNoLiveTv();

  @override
  Future<MediaItem> stampLibrary(MediaItem item) async {
    if (item.libraryId != null) return item;
    final raw = item.raw?['library_id']?.toString();
    if (raw == null || raw.isEmpty) return item;
    return (item as SiloMediaItem).copyWith(libraryId: raw, libraryTitle: _libraryTitles[raw]);
  }

  /// Artwork URLs are already absolute and self-authorising;
  /// [artworkStorageKey] drops their rotating signature for the local key.
  @override
  List<DownloadArtworkSpec> resolveDownloadArtwork(MediaItem item) => buildArtworkSpecs(item, (path) => path);
}

/// Silo has no live TV.
class _SiloNoLiveTv implements LiveTvSupport {
  const _SiloNoLiveTv();

  @override
  LiveTvDvrSupport? get dvr => null;

  @override
  Future<bool> isAvailable() async => false;

  @override
  Future<List<LiveTvChannel>> fetchChannels({String? lineup}) async => const [];

  @override
  Future<List<LiveTvProgram>> fetchSchedule({DateTime? from, DateTime? to}) async => const [];

  @override
  Future<LiveTvPlaybackSession?> startPlayback(
    String channelKey, {
    String? dvrKey,
    TranscodeQualityPreset quality = TranscodeQualityPreset.original,
  }) async => null;

  @override
  Future<String> buildFavoriteChannelSource({String? lineup}) async => '';

  @override
  String get favoriteStoreKey => 'silo';

  @override
  FavoriteChannelPersistenceMode get favoritePersistenceMode => FavoriteChannelPersistenceMode.serverSlice;

  @override
  Future<List<FavoriteChannel>> fetchFavoriteChannels({bool migrate = true, void Function()? checkCurrent}) async =>
      const [];

  @override
  Future<void> setFavoriteChannels(List<FavoriteChannel> channels, {void Function()? checkCurrent}) async {}
}

/// Cursors of one catalog query at one page size.
class _SiloCursorState {
  /// Seed for `seek` jumps; carries the query scope.
  String? window;

  /// The list's size from a page that counted it exactly (`total_exact`);
  /// later seeks skip the count and report this.
  int? exactTotal;

  /// Offset → `next_cursor` that starts there.
  final Map<int, String> next = {};
}

/// One `GET /home/sections` answer, shared by the Continue Watching and hub
/// reads built from it. [incomplete] is set when it came from the offline
/// cache or a section's items could not be read for a transient reason.
class _SiloHomeRead {
  _SiloHomeRead(this.sections);

  final List<Map<String, dynamic>> sections;
  bool incomplete = false;
}
