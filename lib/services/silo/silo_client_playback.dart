part of 'silo_client.dart';

/// One live Silo playback session (`POST /api/v2/playback/start`).
class _SiloPlaybackSession {
  _SiloPlaybackSession({
    required this.sessionId,
    required this.installationId,
    required this.itemId,
    this.item,
    this.fileId,
    this.subtitleInventory = const [],
    this.audioTracks = const [],
    this.selectedAudioIndex,
    this.planAudioIndex,
    this.isOriginal = false,
    this.seriesKey,
  });

  final String sessionId;
  final String installationId;
  final String itemId;

  /// The played movie or episode, for the watched mark a finished stop
  /// confirms ([_SiloPlaybackMethods._confirmFinished]); null for an extra
  /// (a trailer or featurette is never marked watched).
  final MediaItem? item;

  /// The playing file and the tracks the player's AI subtitle sheet offers.
  final String? fileId;
  final List<Map<dynamic, dynamic>> subtitleInventory;
  final List<Map<dynamic, dynamic>> audioTracks;
  final int? selectedAudioIndex;

  /// The audio ordinal the plan's `selected_tracks` names, null when it names
  /// none; and whether the plan streams the original file (whose every audio
  /// track the player can switch to itself). A pick that reopened the source
  /// is remembered only when this plan plays it.
  final int? planAudioIndex;
  final bool isOriginal;

  /// The key track picks are remembered under (Silo Android #680): an
  /// episode's series, or the movie itself; null for extras.
  final String? seriesKey;

  /// Strictly increasing per session; the server rejects lower values.
  int sequence = 0;

  /// Minted once and reused on retries so a repeated stop is idempotent.
  final String stopId = const Uuid().v4();

  /// The stop's progress sequence, also fixed on its first attempt.
  int? stopSequence;
  int stopAttempts = 0;

  /// The last progress sample the server took, for the one progress post a
  /// restart sends first ([_SiloPlaybackMethods.confirmPlaybackSessionBeforeRestart]);
  /// null until a sample landed.
  Duration? lastReportedPosition;

  Future<void>? stopping;
  bool stopped = false;

  /// What a `seek_reanchor` replan needs: the plan the session plays (its
  /// `plan_id`, `plan_attempt_key`, `selected_tracks`), the start's attempt,
  /// quality and cap, the plan keys tried, and whether the server re-anchors.
  Map<dynamic, dynamic>? plan;
  String? playbackAttemptId;
  String? qualityPreference;
  int? bandwidthCapKbps;
  bool originalOnly = false;
  final List<String> attemptedPlanKeys = [];
  bool reanchors = false;

  /// Held through the stop report before a seek's reload
  /// ([_SiloPlaybackMethods.holdSessionForSeekReanchor]); released by the
  /// replan, or after [SiloClient.reanchorHoldTimeout].
  bool heldForReanchor = false;
  Timer? holdTimer;
}

mixin _SiloPlaybackMethods on MediaServerCacheMixin {
  SiloApi get _api;
  SiloMappingContext get _ctx;
  SiloConnection get connection;

  /// `installation_id` from `GET /api/v2/playback/capabilities`. Every
  /// playback mutation echoes it; a 409 `installation_changed` drops it.
  String? _installationId;

  final Map<String, _SiloPlaybackSession> _sessions = {};

  /// `features` of `GET /playback/capabilities` (`seek_reanchor_v1`, …).
  Set<String> _serverFeatures = const {};

  /// Sessions the server ended for good, and why ([SiloSessionEnd]): an
  /// administrator's stop (410 `playback_session_ended`) or a pause past the
  /// server's limit (410 `playback_session_paused_timeout`). The contract says
  /// the player leaves: nothing more is written for them (no stop either),
  /// not even the sessionless progress or watched mark a forgotten (404)
  /// session falls back to, and no fresh session replaces them.
  final Map<String, SiloSessionEnd> _endedSessions = {};

  /// Item id → the file its latest playback started, so the player's
  /// markers come from the version being played.
  final Map<String, String> _playingFileIds = {};

  static String _watchPath(String id) => SiloApiCache.watchEndpoint(id);

  /// Title pages opened in a library ([SiloClient.openLibraryScope]).
  SiloLibraryScopes get _libraryScopes;

  // Series-wide track memory, implemented in `silo_client_track_prefs.dart`.
  SiloSeriesTrackChoices get _trackChoices;
  int? _seriesStartAudio({
    required String? seriesKey,
    required bool applies,
    required Map<String, dynamic> version,
    required bool isOriginal,
    required int? planSelected,
  });
  SiloSubtitleStart _seriesStartSubtitle({
    required String? seriesKey,
    required Map<String, dynamic>? watch,
    required List<SiloSubtitleCandidate> candidates,
    required Object? audioLanguage,
  });
  MediaSourceInfo _applySubtitleStart(MediaSourceInfo info, SiloSubtitleStart start);

  /// Register a download with Silo's managed registry (`_SiloDownloadMethods`).
  Future<_SiloManagedDownload?> _managedDownload(MediaItem item, Map<String, dynamic> watch, String fileId);

  /// Cache key of the watch detail fetched for one file. The plain path stays
  /// the key of the file-less detail that downloads pin.
  static String _watchFileKey(String id, String fileId) =>
      '${_watchPath(id)}?file_id=${Uri.encodeQueryComponent(fileId)}';

  Future<String> _ensureInstallationId({bool refresh = false}) async {
    final cached = _installationId;
    if (cached != null && !refresh) return cached;
    final data = await _api.getJson('/api/v2/playback/capabilities');
    final protocols = data['protocol_versions'];
    final features = data['features'];
    if (features is List) _serverFeatures = {for (final f in features) f.toString()};
    final installation = data['installation_id']?.toString() ?? '';
    final ok =
        data['state'] == 'available' &&
        data['allowed'] != false &&
        protocols is List &&
        protocols.contains(3) &&
        // Progress and stop carry sequences; Silo's own apps refuse playback
        // on a server without this feature too.
        features is List &&
        features.contains('sequenced_progress_v1') &&
        installation.isNotEmpty;
    if (!ok) {
      throw PlaybackException(t.messages.playbackNotAllowedBody, reason: PlaybackFailureReason.playbackNotAllowed);
    }
    return _installationId = installation;
  }

  /// Watch detail for [itemId], through the cache so markers and versions
  /// stay readable offline.
  ///
  /// With [fileId], `?file_id=` names the version being played, for which
  /// the server fills its on-demand markers; that answer is cached per file.
  Future<Map<String, dynamic>?> _watchDetail(String itemId, {bool forceRefresh = false, String? fileId}) async {
    final path = _watchPath(itemId);
    final cacheKey = fileId == null ? path : _watchFileKey(itemId, fileId);
    if (!forceRefresh) {
      final fresh = await cache.getIfFresh(ServerId(cacheServerId), cacheKey, maxAge: playbackMetadataCacheFreshness);
      if (fresh != null) return fresh;
    }
    return fetchWithCacheFallback<Map<String, dynamic>>(
      cacheKey: cacheKey,
      networkCall: () => _api.request('GET', path, query: fileId == null ? null : {'file_id': fileId}),
      parseCache: (data) => data is Map<String, dynamic> ? data : null,
      parseResponse: (response) => response.data is Map<String, dynamic> ? response.data as Map<String, dynamic> : null,
      shouldFallback: (error) => error is MediaServerHttpException && error.isTransient,
    );
  }

  /// [UnplayedSessionClient].
  Future<void> dropUnplayedSession(String playSessionId) async {
    final session = _sessions[playSessionId];
    if (session == null) return;
    try {
      await _stopSession(session, position: null, isPaused: true);
    } catch (e) {
      // Kept for the next start of the title.
      appLogger.d('SiloClient: unplayed session stop failed', error: e.runtimeType);
    }
  }

  /// Stop any session this client still holds for [itemId] — a reload for a
  /// new track or quality replaces it with a fresh one.
  Future<void> _stopStaleSessions(String itemId) async {
    final stale = _sessions.values.where((s) => s.itemId == itemId && !s.stopped).toList();
    for (final session in stale) {
      try {
        await _stopSession(session, position: null, isPaused: true);
      } catch (e) {
        // Kept for the next attempt; the new session must not wait on it.
        appLogger.d('SiloClient: stale session stop failed', error: e.runtimeType);
      }
    }
  }

  Future<Map<String, dynamic>> _startPlayback({
    required String fileId,
    required TranscodeQualityPreset preset,
    int? audioIndex,
    Duration? startPosition,
    bool originalOnly = false,
    bool pausedTimeout = false,
    Map<String, Object?> Function(Map<String, Object?> body)? shapeBody,
  }) async {
    final metered = await _isMetered();
    final attemptId = const Uuid().v4();
    Map<String, Object?> baseBody(String installationId) => {
      'protocol_version': SiloPlaybackCaps.protocolVersion,
      'installation_id': installationId,
      'file_id': fileId,
      'profile_id': connection.profileId,
      'playback_attempt_id': attemptId,
      'client_features': SiloPlaybackCaps.clientFeaturesFor(
        pausedTimeout: pausedTimeout,
        seekReanchor: _serverFeatures.contains(SiloPlaybackCaps.seekReanchorFeature),
      ),
      'quality_preference': SiloPlaybackCaps.qualityPreference(preset),
      'bandwidth_cap_kbps': ?preset.videoBitrateKbps,
      'subtitle_fidelity_preference': 'preserve',
      'metered': metered,
      // Where the player will open (the resume point), as Silo's apps send
      // it. A remuxed or transcoded stream starts producing here; started at
      // 0, the player's seek to the resume point lands past what the server
      // has made and the open stalls. The plan's timeline is the source's,
      // so the player still opens at the same position.
      'start_position': startPosition == null || startPosition <= Duration.zero ? 0 : _seconds(startPosition),
      'audio_track_index': ?audioIndex,
      'client_capabilities': SiloPlaybackCaps.clientCapabilities(),
      'client_playback_context': _playbackContextBody(originalOnly: originalOnly),
    };

    Map<String, Object?> body(String installationId) {
      final built = baseBody(installationId);
      return shapeBody == null ? built : shapeBody(built);
    }

    var installationId = await _ensureInstallationId();
    var response = await _api.request('POST', '/api/v2/playback/start', body: body(installationId));
    if (response.statusCode == 409 && siloProblemCode(response.data) == 'installation_changed') {
      installationId = await _ensureInstallationId(refresh: true);
      response = await _api.request('POST', '/api/v2/playback/start', body: body(installationId));
    }
    if (response.statusCode == 404) {
      throw PlaybackException(t.messages.playbackNoMediaSources, reason: PlaybackFailureReason.noPlayableSource);
    }
    throwIfHttpError(response);
    final data = response.data;
    if (data is! Map<String, dynamic>) {
      throw PlaybackException(t.messages.playbackDataInvalid, reason: PlaybackFailureReason.invalidPlaybackData);
    }
    return {...data, '_installation_id': installationId, '_playback_attempt_id': attemptId};
  }

  /// [SeekReanchorSupport]: keep [playSessionId] through the stop report the
  /// player sends before reloading for a seek past the produced stream. Only
  /// a session whose server re-anchors is held.
  void holdSessionForSeekReanchor(String playSessionId) {
    final session = _sessions[playSessionId];
    if (session == null || session.stopped || session.stopping != null || !session.reanchors) return;
    session.heldForReanchor = true;
    session.holdTimer?.cancel();
    session.holdTimer = Timer(SiloClient.reanchorHoldTimeout, () {
      if (!session.heldForReanchor) return;
      appLogger.d('SiloClient: held session not re-anchored in time; stopping it');
      _releaseHold(session);
      unawaited(_stopSession(session, position: session.lastReportedPosition, isPaused: true).catchError((_) {}));
    });
  }

  /// [SeekReanchorSupport]: the reload did not happen, the stream plays on.
  void releaseSeekReanchorHold(String playSessionId) {
    final session = _sessions[playSessionId];
    if (session != null && session.heldForReanchor) _releaseHold(session);
  }

  _SiloPlaybackSession? _heldSessionFor(String itemId, String fileId) {
    for (final session in _sessions.values) {
      if (session.heldForReanchor && !session.stopped && session.itemId == itemId && session.fileId == fileId) {
        return session;
      }
    }
    return null;
  }

  void _releaseHold(_SiloPlaybackSession session) {
    session.heldForReanchor = false;
    session.holdTimer?.cancel();
    session.holdTimer = null;
  }

  /// `POST /playback/{session}/replan` with `operation: seek_reanchor`: the
  /// server reopens the playing recipe at [target] (source seconds) and
  /// answers a plan whose timeline starts there. Answers the decision, shaped
  /// like a start's, or null when the server could not (the caller starts
  /// afresh). A 410 for a session the server ended leaves playback.
  Future<Map<String, dynamic>?> _reanchor(_SiloPlaybackSession session, Duration target) async {
    final plan = session.plan;
    if (plan == null || !session.reanchors) return null;
    final replanId = const Uuid().v4();
    Map<String, Object?> body(String installationId) => {
      'protocol_version': SiloPlaybackCaps.protocolVersion,
      'installation_id': installationId,
      'client_features': SiloPlaybackCaps.clientFeaturesFor(pausedTimeout: true, seekReanchor: true),
      'operation': 'seek_reanchor',
      'playback_attempt_id': session.playbackAttemptId ?? const Uuid().v4(),
      'replan_request_id': replanId,
      'failed_plan_id': plan['plan_id']?.toString() ?? '',
      'plan_attempt_id': const Uuid().v4(),
      'plan_attempt_key': plan['plan_attempt_key']?.toString() ?? '',
      'attempted_plan_keys': session.attemptedPlanKeys.length > 16
          ? session.attemptedPlanKeys.sublist(session.attemptedPlanKeys.length - 16)
          : session.attemptedPlanKeys,
      'attempt_count': 1,
      'quality_preference': session.qualityPreference ?? 'auto',
      'bandwidth_cap_kbps': ?session.bandwidthCapKbps,
      'position_seconds': _seconds(target),
      'selected_tracks': plan['selected_tracks'] is Map ? plan['selected_tracks'] : const <String, Object?>{},
      'client_capabilities': SiloPlaybackCaps.clientCapabilities(),
      'client_playback_context': _playbackContextBody(originalOnly: session.originalOnly),
    };
    final path = '/api/v2/playback/${Uri.encodeComponent(session.sessionId)}/replan';
    try {
      var installationId = session.installationId;
      var response = await _api.request('POST', path, body: body(installationId));
      if (response.statusCode == 409 && siloProblemCode(response.data) == 'installation_changed') {
        installationId = await _ensureInstallationId(refresh: true);
        response = await _api.request('POST', path, body: body(installationId));
      }
      final status = response.statusCode;
      final end = SiloSessionEnd.of(status, response.data);
      if (end != null) {
        _releaseHold(session);
        session.stopped = true;
        _sessions.remove(session.sessionId);
        _endedSessions[session.sessionId] = end;
        throw _sessionEndedException(end, response.data);
      }
      final data = response.data;
      if (status < 200 || status >= 300 || data is! Map<String, dynamic>) {
        appLogger.i(
          'SiloClient: seek reanchor refused status=$status '
          'problem=${siloProblemCode(data) ?? '-'}; starting afresh at ${target.inSeconds} s',
        );
        return null;
      }
      final newPlan = data['playback_plan'];
      final stream = newPlan is Map ? newPlan['stream'] : null;
      if (data['outcome'] != 'playable' || newPlan is! Map || stream is! Map || stream['url'] == null) {
        appLogger.i('SiloClient: seek reanchor answered outcome=${data['outcome']}; starting afresh');
        return null;
      }
      _releaseHold(session);
      appLogger.i(
        'SiloClient: seek reanchored target=${target.inSeconds} s '
        'origin=${SiloMappers.planTimelineOffset(newPlan).inSeconds} s '
        'same_route=${newPlan['plan_attempt_key'] == plan['plan_attempt_key']}',
      );
      return {...data, 'session_id': data['session_id'] ?? session.sessionId, '_installation_id': installationId};
    } on PlaybackSessionTerminatedException {
      rethrow;
    } catch (e) {
      appLogger.i('SiloClient: seek reanchor failed (${e.runtimeType}); starting afresh');
      return null;
    }
  }

  /// `client_playback_context` of a start or replan; [originalOnly] keeps
  /// only the original file's delivery.
  Map<String, Object?> _playbackContextBody({bool originalOnly = false}) {
    final context = SiloPlaybackCaps.playbackContext(
      appVersion: _api.device.clientVersion,
      formFactor: _api.device.formFactor.playbackFormFactor,
    );
    if (originalOnly) {
      final deliveries = Map<String, Object?>.from(context['deliveries']! as Map);
      deliveries.removeWhere((key, _) => key != 'original_http');
      context['deliveries'] = deliveries;
    }
    return context;
  }

  /// Whether the active link is metered. Like the rest of Plezy, cellular
  /// alone counts as metered and Wi-Fi or Ethernet as not; an unknown link
  /// reads as unmetered.
  Future<bool> _isMetered() async {
    try {
      return (await ConnectivityProbe.check(timeout: const Duration(seconds: 1))).isCellularOnly;
    } catch (_) {
      return false;
    }
  }

  /// Make a server stream or subtitle URL absolute without touching its query.
  String _streamUrl(String url) => _api.resolveUrl(url);

  /// Subtitle routes carry no signed `st` query, so they need account auth.
  /// mpv sends the stream headers on them too; `token=` (which the server
  /// also accepts) covers players and paths that drop headers.
  String _subtitleUrl(String url) {
    final absolute = _streamUrl(url);
    final token = _api.accessToken;
    if (token == null || token.isEmpty) return absolute;
    final separator = absolute.contains('?') ? '&' : '?';
    return '$absolute${separator}token=${Uri.encodeQueryComponent(token)}';
  }

  @override
  Future<PlaybackInitializationResult> getPlaybackInitialization(PlaybackInitializationOptions options) async {
    final metadata = options.metadata;
    // An extra names its file in the item detail; Silo's apps start it with
    // that `file_id`, so it also stands in for watch detail the server may
    // not give for an extra.
    final extraFileId = SiloMappers.extraFileId(metadata);
    Map<String, dynamic>? watch;
    try {
      // Refresh the access token before handing it to the player: the
      // stream URL and its headers are fixed for the session.
      await _api.refreshTokensIfHalfSpent();
      // A series pick still queued (made moments ago on the previous
      // episode) gets a short chance to land first, so this answer has it.
      await _trackChoices.flush();
      watch = await _watchDetail(metadata.id, forceRefresh: true);
    } catch (error, stackTrace) {
      final missing = error is MediaServerHttpException && (error.statusCode == 404 || error.statusCode == 422);
      if (extraFileId == null || !missing) {
        Error.throwWithStackTrace(classifyPlaybackFailure(error), stackTrace);
      }
      appLogger.d('SiloClient: no watch detail for extra, playing its file', error: error.runtimeType);
    }
    var versions = SiloMappers.watchVersions(watch);
    if (versions.isEmpty && extraFileId != null) {
      final durationMs = metadata.durationMs;
      versions = [
        {'file_id': extraFileId, if (durationMs != null) 'duration_seconds': durationMs / 1000},
      ];
    }
    if (versions.isEmpty) {
      throw PlaybackException(t.messages.playbackNoMediaSources, reason: PlaybackFailureReason.noPlayableSource);
    }
    final versionIndex = _selectVersionIndex(
      versions,
      watch,
      itemId: metadata.id,
      requestedIndex: options.selectedMediaIndex,
      requestedFileId: options.selectedMediaSourceId ?? extraFileId,
      preferredSignature: options.preferredVersionSignature,
      qualityPreset: options.qualityPreset,
    );
    final version = versions[versionIndex];
    final fileId = version['file_id']?.toString();
    if (fileId == null || fileId.isEmpty) {
      throw PlaybackException(t.messages.playbackNoMediaSources, reason: PlaybackFailureReason.noPlayableSource);
    }
    final availableVersions = versions.map(SiloMappers.version).nonNulls.toList();

    final audioIndex = switch (options.selectedAudioStreamId) {
      final id? when id > 0 => id - 1,
      _ => null,
    };

    // A seek past what the playing stream holds: re-anchor the held session
    // at the target when the server can; otherwise (or when it refuses) a
    // fresh start at the target replaces it.
    final reanchoredFrom = options.seekReanchor ? _heldSessionFor(metadata.id, fileId) : null;
    Map<String, dynamic>? reanchored;
    if (reanchoredFrom != null && options.startPosition != null) {
      reanchored = await _reanchor(reanchoredFrom, options.startPosition!);
    }
    final Map<String, dynamic> decision;
    if (reanchored != null) {
      decision = reanchored;
    } else {
      if (reanchoredFrom != null) _releaseHold(reanchoredFrom);
      await _stopStaleSessions(metadata.id);
      try {
        decision = await _startPlayback(
          fileId: fileId,
          preset: options.qualityPreset,
          audioIndex: audioIndex,
          startPosition: options.startPosition,
          // The video player leaves on the paused-timeout answer with its own
          // notice. The download-subtitle and external-player sessions cannot,
          // so they keep the default.
          pausedTimeout: true,
        );
      } catch (error, stackTrace) {
        if (error is PlaybackException) rethrow;
        Error.throwWithStackTrace(classifyPlaybackFailure(error), stackTrace);
      }
    }

    if (decision['outcome'] != 'playable') {
      final terminal = decision['terminal'];
      final message = terminal is Map ? terminal['message']?.toString() : null;
      throw PlaybackException(
        message == null || message.isEmpty ? t.messages.playbackFailed : message,
        reason: PlaybackFailureReason.noPlayableSource,
      );
    }
    final plan = decision['playback_plan'];
    final stream = plan is Map ? plan['stream'] : null;
    final rawUrl = stream is Map ? stream['url']?.toString() : null;
    final sessionId = (decision['session_id'] ?? (plan is Map ? plan['session_id'] : null))?.toString();
    if (plan is! Map || rawUrl == null || rawUrl.isEmpty || sessionId == null) {
      throw PlaybackException(t.messages.playbackDataInvalid, reason: PlaybackFailureReason.invalidPlaybackData);
    }
    final delivery = plan['delivery']?.toString() ?? 'original_http';
    // The stream starts part-way into the source when asked to start at a
    // resume point (a remux, or a transcode from a growing playlist).
    final timelineOffset = SiloMappers.planTimelineOffset(plan);
    final isOriginal = delivery == 'original_http';
    final subtitle = plan['subtitle'];
    final inventory = subtitle is Map ? subtitle['inventory'] : null;
    final selected = plan['selected_tracks'];
    final namedAudio = selected is Map && selected['audio'] is Map
        ? ((selected['audio'] as Map)['index'] as num?)?.toInt()
        : null;
    final planAudio = selected is Map && selected['audio'] is Map ? namedAudio : audioIndex;
    // Episodes start with the series' remembered audio (Silo Android #680),
    // movies with their own, unless the viewer asked for a track.
    final seriesKey = extraFileId == null ? SiloTrackPrefs.seriesKey(watch) : null;
    // Movies and episodes (not extras) start with the profile's effective
    // tracks, as Silo's apps do; a pick is written under [seriesKey].
    final profileTracks = extraFileId == null && watch != null;
    final selectedAudio = audioIndex != null
        ? planAudio
        : _seriesStartAudio(
            seriesKey: seriesKey,
            applies: profileTracks,
            version: version,
            isOriginal: isOriginal,
            planSelected: planAudio,
          );
    _playingFileIds[metadata.id] = fileId;
    final newSession = _sessions[sessionId] = _SiloPlaybackSession(
      sessionId: sessionId,
      installationId: decision['_installation_id'].toString(),
      itemId: metadata.id,
      item: extraFileId == null ? metadata : null,
      fileId: fileId,
      subtitleInventory: inventory is List ? inventory.whereType<Map>().toList() : const [],
      audioTracks: version['audio_tracks'] is List
          ? (version['audio_tracks'] as List).whereType<Map>().toList()
          : const [],
      selectedAudioIndex: selectedAudio,
      planAudioIndex: namedAudio,
      isOriginal: isOriginal,
      seriesKey: seriesKey,
    );
    newSession
      ..plan = plan
      ..playbackAttemptId = reanchoredFrom?.playbackAttemptId ?? decision['_playback_attempt_id']?.toString()
      ..qualityPreference =
          reanchoredFrom?.qualityPreference ?? SiloPlaybackCaps.qualityPreference(options.qualityPreset)
      ..bandwidthCapKbps = reanchoredFrom?.bandwidthCapKbps ?? options.qualityPreset.videoBitrateKbps
      ..reanchors =
          _serverFeatures.contains(SiloPlaybackCaps.seekReanchorFeature) ||
          (decision['server_features'] is List &&
              (decision['server_features'] as List).contains(SiloPlaybackCaps.seekReanchorFeature));
    if (reanchoredFrom != null && reanchored != null) {
      // The same session goes on: progress sequences keep counting.
      newSession
        ..sequence = reanchoredFrom.sequence
        ..lastReportedPosition = reanchoredFrom.lastReportedPosition
        ..attemptedPlanKeys.addAll(reanchoredFrom.attemptedPlanKeys);
    }
    final planKey = plan['plan_attempt_key']?.toString();
    if (planKey != null && planKey.isNotEmpty && !newSession.attemptedPlanKeys.contains(planKey)) {
      newSession.attemptedPlanKeys.add(planKey);
    }

    // Sidecars: the original file already carries its embedded subtitles,
    // so only external files and subtitles stored on the server (provider
    // downloads, AI results: source "downloaded") are added there. A remux or
    // transcode carries none, so every text track the server can deliver is
    // added.
    final sidecars = <PlaybackSubtitleSidecar>[];
    final sidecarIndexes = <int>{};
    final unplayableIndexes = <int>{};
    final storedTracks = <MediaSubtitleTrack>[];
    if (inventory is List) {
      for (final entry in inventory.whereType<Map>()) {
        // A track the server cannot show (Silo Android #776) is neither a
        // sidecar nor a picker row.
        if (SiloSubtitleRules.isUnplayable(entry)) {
          if ((entry['combined_index'] as num?)?.toInt() case final index?) unplayableIndexes.add(index);
          continue;
        }
        final url = entry['url']?.toString();
        if (entry['delivery'] != 'sidecar' || url == null || url.isEmpty) continue;
        final codec = entry['codec']?.toString().toLowerCase();
        if (SiloSubtitleRules.isBitmap(codec)) continue;
        final source = entry['source']?.toString();
        if (isOriginal && source != 'external' && source != 'downloaded') continue;
        final index = (entry['combined_index'] as num?)?.toInt();
        // A stored subtitle is not a track of the file: it gets its own row,
        // under an id that survives the reload that first lists it.
        final storedId = source == 'downloaded' ? SiloSubtitleRules.storedId(entry) : null;
        final storedTrackId = storedId == null ? null : SiloSubtitleRules.storedTrackId(storedId);
        final sourceStreamId = storedTrackId ?? (index == null ? null : SiloMappers.trackId(index));
        if (storedTrackId != null) {
          storedTracks.add(
            MediaSubtitleTrack(
              id: storedTrackId,
              codec: codec,
              language: entry['language']?.toString(),
              languageCode: entry['language']?.toString(),
              title: entry['label']?.toString(),
              selected: false,
              forced: entry['forced'] == true,
              hearingImpaired: entry['hearing_impaired'] == true,
              external: true,
              usesExternalDelivery: true,
            ),
          );
        } else if (index != null) {
          sidecarIndexes.add(index);
        }
        final shifted = SiloMappers.sidecarForTimeline(url, timelineOffset);
        sidecars.add(
          PlaybackSubtitleSidecar(
            sourceStreamId: sourceStreamId,
            track: SubtitleTrack.uri(
              _subtitleUrl(shifted.url),
              title: entry['label']?.toString(),
              language: entry['language']?.toString(),
              codec: shifted.codec ?? codec,
              isDefault: entry['default'] == true,
              isForced: entry['forced'] == true,
            ),
          ),
        );
      }
    }

    final videoUrl = _streamUrl(rawUrl);
    var mediaInfo = SiloMappers.sourceInfo(
      version,
      videoUrl: videoUrl,
      mediaIndex: versionIndex,
      ctx: _ctx,
      selectedAudioIndex: selectedAudio,
      sidecarSubtitleIndexes: sidecarIndexes,
      unplayableSubtitleIndexes: unplayableIndexes,
      extraSubtitleTracks: storedTracks,
    );
    if (timelineOffset > Duration.zero) mediaInfo = mediaInfo.copyWith(timelineOffset: timelineOffset);
    final seekWindow = SiloMappers.planSeekWindow(plan);
    if (seekWindow.windowEnd != null || !seekWindow.canSeekAnywhere) {
      mediaInfo = mediaInfo.copyWith(seekWindowEnd: seekWindow.windowEnd, canSeekAnywhere: seekWindow.canSeekAnywhere);
    }
    if (profileTracks && inventory is List) {
      mediaInfo = _applySubtitleStart(
        mediaInfo,
        _seriesStartSubtitle(
          seriesKey: seriesKey,
          watch: watch,
          candidates: _startSubtitleCandidates(inventory, isOriginal: isOriginal, sidecars: sidecars),
          audioLanguage: _audioLanguage(version, selectedAudio),
        ),
      );
    }

    appLogger.i(
      'Silo playback plan: delivery=$delivery reason=${plan['decision_reason']} '
      'quality=${SiloPlaybackCaps.qualityPreference(options.qualityPreset)} '
      'start=${plan['timeline'] is Map ? (plan['timeline'] as Map)['player_start_seconds'] : null} '
      'offset=${timelineOffset.inMilliseconds / 1000}',
    );

    return PlaybackInitializationResult(
      availableVersions: availableVersions,
      videoUrl: videoUrl,
      mediaInfo: mediaInfo,
      subtitleSidecars: sidecars,
      isTranscoding: !isOriginal,
      fallbackReason: isOriginal && SiloPlaybackCaps.refusedCappedPreset(options.qualityPreset, plan['source'])
          ? TranscodeFallbackReason.directPlayOnly
          : null,
      activeAudioStreamId: selectedAudio == null ? null : SiloMappers.trackId(selectedAudio),
      playSessionId: sessionId,
      playMethod: isOriginal ? 'DirectPlay' : (delivery.contains('transcode') ? 'Transcode' : 'DirectStream'),
      selectedMediaIndex: versionIndex,
      selectedMediaSourceId: fileId,
      episodeLabel: watch != null && metadata.kind == MediaKind.episode
          ? (airDate: SiloMappers.episodeAirDateLabel(watch))
          : null,
    );
  }

  /// The inventory rows an episode's start may pick: every row the server
  /// can show on an original file (the player demuxes the file itself), only
  /// the rows delivered as sidecars otherwise (nothing else reaches the
  /// player on a remux or transcode).
  static List<SiloSubtitleCandidate> _startSubtitleCandidates(
    List<dynamic> inventory, {
    required bool isOriginal,
    required List<PlaybackSubtitleSidecar> sidecars,
  }) {
    final sidecarIds = {for (final s in sidecars) ?s.sourceStreamId};
    final candidates = <SiloSubtitleCandidate>[];
    for (final row in inventory.whereType<Map>()) {
      if (SiloSubtitleRules.isUnplayable(row)) continue;
      final id = _SiloTrackPrefsMethods._inventoryTrackId(row);
      if (id == null) continue;
      if (!isOriginal && !sidecarIds.contains(id)) continue;
      candidates.add(SiloSubtitleCandidate.fromInventory(row, id: id));
    }
    return candidates;
  }

  static Object? _audioLanguage(Map<String, dynamic> version, int? ordinal) {
    final tracks = version['audio_tracks'];
    if (tracks is! List || tracks.isEmpty) return null;
    final rows = tracks.whereType<Map>().toList();
    if (ordinal != null && ordinal >= 0 && ordinal < rows.length) return rows[ordinal]['language'];
    return (rows.where((t) => t['default'] == true).firstOrNull ?? rows.firstOrNull)?['language'];
  }

  // ---------------------------------------------------------------------------
  // Downloads
  // ---------------------------------------------------------------------------

  static const _bitmapSubtitleCodecs = {'pgs', 'hdmv_pgs_subtitle', 'dvd_subtitle', 'vobsub', 'dvb_subtitle'};

  /// Download the original file of the chosen version.
  ///
  /// Plezy's downloader sends no headers, so the URL must authorise itself:
  /// `POST /api/v2/direct-download/links` mints exactly that (a short-lived,
  /// header-free link to the original file with Range support). The URL is
  /// signed, so the container rides in the fragment, where
  /// `downloadExtensionFromUrl` reads it and no request ever carries it.
  ///
  /// Embedded subtitles travel inside the original file. External subtitle
  /// files exist only as playback-session sidecars authorised by the
  /// short-lived access token, and they are fetched after the video, maybe
  /// hours later. So a version with any reports
  /// [DownloadResolution.externalSubtitlesResolved] false here, and the
  /// manager lists them through [resolveDownloadSubtitlesNow] right before it
  /// fetches them.
  @override
  Future<DownloadResolution> resolveDownload(MediaItem item, {int mediaIndex = 0, String? mediaSourceId}) async {
    final watch = await _watchDetail(item.id, forceRefresh: true);
    final versions = SiloMappers.watchVersions(watch);
    if (watch == null || versions.isEmpty) return const DownloadResolution(videoUrl: null);
    // Keep the watch detail for offline playback (markers, chapters, tracks).
    try {
      await cache.pin(ServerId(cacheServerId), _watchPath(item.id));
    } catch (_) {}
    final index = SiloMappers.selectVersionIndex(
      versions,
      watch,
      requestedIndex: mediaIndex,
      requestedFileId: mediaSourceId,
    );
    final version = versions[index];
    final fileId = version['file_id']?.toString();
    if (fileId == null || fileId.isEmpty) return const DownloadResolution(videoUrl: null);

    // A server with the managed registry gets the download registered
    // first; it may serve a prepared copy (another quality) instead.
    final managed = await _managedDownload(item, watch, fileId);
    var url = managed?.url ?? await _directDownloadUrl(fileId);
    final container = managed?.container ?? version['container']?.toString().trim().toLowerCase();
    if (container != null && container.isNotEmpty && !url.contains('#')) url = '$url#container=$container';

    return DownloadResolution(
      videoUrl: url,
      mediaSourceId: fileId,
      externalSubtitlesResolved: !_hasExternalSubtitles(version),
      headers: managed?.headers ?? const {},
    );
  }

  /// A completed download: records where the stored file's end credits start
  /// (Silo Android #1038), so a downloaded stop in them is sent as watched
  /// ([_downloadedReportPosition]). Read from `GET /watch/{id}?file_id=` (the
  /// server fills that file's on-demand markers), else from the watch detail
  /// pinned with the download. Best effort: without a readable answer nothing
  /// is recorded and the server's watched percentage decides, as before.
  Future<void> recordDownloadedFile(MediaItem item, {int mediaIndex = 0, String? mediaSourceId}) async {
    final scope = ServerId(cacheServerId);
    Map<String, dynamic>? pinned;
    String? fileId = mediaSourceId;
    if (fileId == null || fileId.isEmpty) {
      pinned = await SiloApiCache.instance.getWatchDetail(scope, item.id);
      final versions = SiloMappers.watchVersions(pinned);
      if (versions.isEmpty) return;
      fileId = versions[SiloMappers.selectVersionIndex(versions, pinned, requestedIndex: mediaIndex)]['file_id']
          ?.toString();
      if (fileId == null || fileId.isEmpty) return;
    }
    Map<String, dynamic>? watch;
    try {
      watch = await _watchDetail(item.id, forceRefresh: true, fileId: fileId);
    } catch (e) {
      appLogger.d('SiloClient: watch detail for a completed download unavailable', error: e.runtimeType);
    }
    if (SiloMappers.watchVersions(watch).every((v) => v['file_id']?.toString() != fileId)) {
      watch = pinned ?? await SiloApiCache.instance.getWatchDetail(scope, item.id);
    }
    if (SiloMappers.watchVersions(watch).every((v) => v['file_id']?.toString() != fileId)) return;
    final start = SiloEndCredits.fromWatchDetail(watch, fileId: fileId, item: item);
    await SiloApiCache.instance.putEndCredits(scope, item.id, SiloEndCreditsRecord(fileId: fileId, start: start));
    appLogger.d(
      start == null
          ? 'SiloClient: downloaded file has no end credits in its end window'
          : 'SiloClient: downloaded file ends its credits from ${start.inSeconds} s',
    );
  }

  /// The position a downloaded file's [position] is sent with (no session:
  /// `POST /sync/progress` names no file, so the server can only apply its
  /// watched percentage). At or past the stored end credits start
  /// ([recordDownloadedFile]) it is the full [duration], which the server
  /// stores as watched, as it would a streamed stop there.
  Future<Duration> _downloadedReportPosition(String itemId, Duration position, Duration? duration) async {
    if (duration == null || duration <= Duration.zero) return position;
    SiloEndCreditsRecord? record;
    try {
      record = await SiloApiCache.instance.getEndCredits(ServerId(cacheServerId), itemId);
    } catch (_) {
      return position;
    }
    final sent = SiloEndCredits.reportedPosition(
      position: position,
      duration: duration,
      endCreditsStart: record?.start,
    );
    if (sent != position) {
      appLogger.i(
        'SiloClient: downloaded playback stopped at ${_seconds(position).toStringAsFixed(0)} s, in the end credits '
        '(from ${record!.start!.inSeconds} s); sending it as played to the end',
      );
    }
    return sent;
  }

  static bool _hasExternalSubtitles(Map<String, dynamic> version) {
    final rawSubs = version['subtitle_tracks'];
    return rawSubs is List && rawSubs.whereType<Map>().any((track) => track['external'] == true);
  }

  /// A download's external subtitles, listed just before they are fetched:
  /// a direct-play session is opened only to list its sidecars (their URLs
  /// carry a freshly refreshed access token), and [DeferredSubtitleFetch.release]
  /// stops it once the files are in. Only a file whose watch detail lists
  /// external subtitles opens one (embedded tracks come with the file and
  /// stored ones are not sidecars of a download). The session starts and stops
  /// at the title's own resume point, so the server records no new view and
  /// Continue Watching does not change.
  Future<DeferredSubtitleFetch> resolveDownloadSubtitlesNow(
    MediaItem item, {
    int mediaIndex = 0,
    String? mediaSourceId,
  }) async {
    final watch = await _watchDetail(item.id, forceRefresh: true);
    final versions = SiloMappers.watchVersions(watch);
    if (watch == null || versions.isEmpty) return DeferredSubtitleFetch.none;
    final index = SiloMappers.selectVersionIndex(
      versions,
      watch,
      requestedIndex: mediaIndex,
      requestedFileId: mediaSourceId,
    );
    final version = versions[index];
    final fileId = version['file_id']?.toString();
    if (fileId == null || fileId.isEmpty || !_hasExternalSubtitles(version)) return DeferredSubtitleFetch.none;
    await _api.refreshTokensIfHalfSpent();
    final resume = _knownResumePosition(item, watch);
    final decision = await _startPlayback(
      fileId: fileId,
      preset: TranscodeQualityPreset.original,
      originalOnly: true,
      startPosition: resume,
    );
    final sessionId = decision['session_id']?.toString();
    Future<void> release() async {
      if (sessionId == null || sessionId.isEmpty) return;
      final session = _SiloPlaybackSession(
        sessionId: sessionId,
        installationId: decision['_installation_id'].toString(),
        itemId: item.id,
        fileId: fileId,
      );
      try {
        await _stopSession(session, position: resume, isPaused: true);
      } catch (e) {
        // It expires on the server anyway.
        appLogger.d('SiloClient: stopping the subtitle listing session failed', error: e.runtimeType);
      }
    }

    return DeferredSubtitleFetch(perPart: [_externalSubtitleSpecsOf(decision)], release: release);
  }

  /// Where the title stands on the server: the watch detail's own position
  /// (also under 30 s, which the resume mapping drops), else the item's resume
  /// point, else 0.
  static Duration _knownResumePosition(MediaItem item, Map<String, dynamic> watch) {
    final userData = watch['user_data'];
    final raw = watch['position_seconds'] ?? (userData is Map ? userData['position_seconds'] : null);
    final seconds = raw is num ? raw.toDouble() : double.tryParse(raw?.toString() ?? '');
    if (seconds != null && seconds >= 0) return Duration(milliseconds: (seconds * 1000).round());
    final offset = item.viewOffsetMs;
    return offset != null && offset > 0 ? Duration(milliseconds: offset) : Duration.zero;
  }

  /// A signed, header-free link to the original file. The account token is
  /// never put in a download URL: the downloader persists task URLs.
  Future<String> _directDownloadUrl(String fileId) async {
    final response = await _api.request('POST', '/api/v2/direct-download/links', body: {'file_id': fileId});
    if (response.statusCode == 404 || response.statusCode == 405 || response.statusCode == 501) {
      throw UnsupportedError('This Silo server does not offer direct downloads; update the server.');
    }
    throwIfHttpError(response);
    final url = response.data is Map ? (response.data as Map)['url']?.toString() : null;
    if (url == null || url.isEmpty) {
      throw MediaServerHttpException(
        type: MediaServerHttpErrorType.unknown,
        statusCode: response.statusCode,
        message: 'Direct-download link missing from the response',
      );
    }
    return _api.resolveUrl(url);
  }

  List<DownloadSubtitleSpec> _externalSubtitleSpecsOf(Map<String, dynamic> decision) {
    final plan = decision['playback_plan'];
    final subtitle = plan is Map ? plan['subtitle'] : null;
    final inventory = subtitle is Map ? subtitle['inventory'] : null;
    if (decision['outcome'] != 'playable' || inventory is! List) return const [];
    return [
      for (final entry in inventory.whereType<Map>())
        if (entry['source'] == 'external' &&
            entry['delivery'] == 'sidecar' &&
            (entry['url']?.toString() ?? '').isNotEmpty &&
            !SiloSubtitleRules.isUnplayable(entry) &&
            !_bitmapSubtitleCodecs.contains(entry['codec']?.toString().toLowerCase()))
          DownloadSubtitleSpec(
            id: SiloMappers.trackId((entry['combined_index'] as num?)?.toInt() ?? 0),
            url: _subtitleUrl(entry['url'].toString()),
            // Sidecar URLs name the delivered format (`.vtt` for external SRT).
            codec: _sidecarCodec(entry['url'].toString()) ?? entry['codec']?.toString(),
            language: entry['language']?.toString(),
            languageCode: entry['language']?.toString(),
            forced: entry['forced'] == true,
            displayTitle: entry['label']?.toString(),
          ),
    ];
  }

  static String? _sidecarCodec(String url) {
    final path = Uri.tryParse(url)?.path ?? '';
    final dot = path.lastIndexOf('.');
    if (dot < 0 || dot == path.length - 1) return null;
    final ext = path.substring(dot + 1).toLowerCase();
    return const {'vtt': 'webvtt', 'srt': 'srt', 'ass': 'ass', 'ssa': 'ssa'}[ext];
  }

  /// External players cannot send headers. A direct-download link authorises
  /// itself, supports Range and opens no playback session, which an external
  /// player could never report to or stop. Servers without those links (or a
  /// profile they refuse) fall back to an original-file session with
  /// `token=`; that session is not tracked here, since nothing reports on it,
  /// and the server expires it.
  @override
  Future<ExternalPlaybackTarget?> resolveExternalPlayback(
    MediaItem item, {
    int mediaIndex = 0,
    String? mediaSourceId,
    Duration? position,
  }) async {
    final watch = await _watchDetail(item.id, forceRefresh: true);
    final versions = SiloMappers.watchVersions(watch);
    if (versions.isEmpty) return null;
    final index = SiloMappers.selectVersionIndex(
      versions,
      watch,
      requestedIndex: mediaIndex,
      requestedFileId: mediaSourceId,
    );
    final fileId = versions[index]['file_id']?.toString();
    if (fileId == null) return null;
    try {
      return ExternalPlaybackTarget(url: await _directDownloadUrl(fileId));
    } on UnsupportedError {
      appLogger.d('SiloClient: no direct-download links; external player gets a session stream');
    } on MediaServerHttpException catch (e) {
      if (e.statusCode != 403) rethrow;
      appLogger.d('SiloClient: direct-download link refused; external player gets a session stream');
    }
    // The URL carries the access token and the external player keeps it for
    // the whole film: hand over one with as much life left as possible.
    await _api.refreshTokensIfHalfSpent();
    final decision = await _startPlayback(fileId: fileId, preset: TranscodeQualityPreset.original, originalOnly: true);
    final plan = decision['playback_plan'];
    final stream = plan is Map ? plan['stream'] : null;
    final url = stream is Map ? stream['url']?.toString() : null;
    if (url == null || url.isEmpty) return null;
    return ExternalPlaybackTarget(url: _subtitleUrl(url));
  }

  @override
  Future<PlaybackExtras> fetchPlaybackExtras(
    String itemId, {
    String? introPattern,
    String? creditsPattern,
    bool forceChapterFallback = false,
    bool forceRefresh = false,
  }) async {
    final fileId = _playingFileIds[itemId];
    Map<String, dynamic>? watch;
    try {
      watch = await _watchDetail(itemId, forceRefresh: forceRefresh, fileId: fileId);
    } catch (e) {
      appLogger.d('SiloClient: watch detail unavailable for markers', error: e.runtimeType);
    }
    return _extrasFrom(
      watch,
      fileId: fileId,
      introPattern: introPattern,
      creditsPattern: creditsPattern,
      forceChapterFallback: forceChapterFallback,
    );
  }

  @override
  Future<PlaybackExtras?> fetchPlaybackExtrasFromCacheOnly(
    String itemId, {
    String? introPattern,
    String? creditsPattern,
    bool forceChapterFallback = false,
  }) async {
    final fileId = _playingFileIds[itemId];
    final scope = ServerId(cacheServerId);
    final watch =
        (fileId == null ? null : await cache.get(scope, _watchFileKey(itemId, fileId))) ??
        await cache.get(scope, _watchPath(itemId));
    if (watch == null) return null;
    return _extrasFrom(
      watch,
      fileId: fileId,
      introPattern: introPattern,
      creditsPattern: creditsPattern,
      forceChapterFallback: forceChapterFallback,
    );
  }

  Future<PlaybackExtras> _extrasFrom(
    Map<String, dynamic>? watch, {
    String? fileId,
    String? introPattern,
    String? creditsPattern,
    bool forceChapterFallback = false,
  }) async => SiloMappers.playbackExtras(
    watch,
    _ctx,
    fileId: fileId,
    classifier: await ChapterMarkerClassifier.bundled,
    introPattern: introPattern,
    creditsPattern: creditsPattern,
    forceChapterFallback: forceChapterFallback,
  );

  @override
  Future<MediaSourceInfo?> fetchCachedMediaSourceInfo(
    String itemId, {
    int mediaIndex = 0,
    String? mediaSourceId,
    String? preferredVersionSignature,
    TranscodeQualityPreset? qualityPreset,
  }) async {
    final watch = await cache.get(ServerId(cacheServerId), _watchPath(itemId));
    final versions = SiloMappers.watchVersions(watch);
    if (versions.isEmpty) return null;
    final index = _selectVersionIndex(
      versions,
      watch,
      itemId: itemId,
      requestedIndex: mediaIndex,
      requestedFileId: mediaSourceId,
      preferredSignature: preferredVersionSignature,
      qualityPreset: qualityPreset,
    );
    return SiloMappers.sourceInfo(versions[index], videoUrl: '', mediaIndex: index, ctx: _ctx);
  }

  /// The version to play: the caller's (file id, signature, or an index
  /// other than the default 0), else Version Auto inside the last-played
  /// edition for [qualityPreset] ([SiloVersionSelector], Silo Android #899),
  /// so plain Play starts the file the item page shows. On a page opened in
  /// a library, Auto chooses among that library's files only
  /// ([SiloLibraryScope.narrowVersions]), as the page's Version menu does.
  int _selectVersionIndex(
    List<Map<String, dynamic>> versions,
    Map<String, dynamic>? watch, {
    required String itemId,
    required int requestedIndex,
    String? requestedFileId,
    String? preferredSignature,
    TranscodeQualityPreset? qualityPreset,
  }) {
    final explicit = requestedFileId != null || preferredSignature != null || requestedIndex != 0;
    if (explicit) {
      return SiloMappers.selectVersionIndex(
        versions,
        watch,
        requestedIndex: requestedIndex,
        requestedFileId: requestedFileId,
        preferredSignature: preferredSignature,
      );
    }
    final offered = SiloLibraryScope.narrowVersions(versions, _libraryScopes.fileIdsFor(itemId));
    final index = SiloVersionSelector.selectForWatch(
      watch,
      offered,
      capRank: SiloVersionSelector.capRank(qualityPreset),
    );
    if (index < 0) return 0;
    if (identical(offered, versions)) return index;
    // Back to the watch state's own order: every caller indexes that list.
    final picked = versions.indexOf(offered[index]);
    return picked < 0 ? 0 : picked;
  }

  /// The edition and version choices of [item] for the Play Version menu,
  /// from its watch detail (network, then cache). Null when it has no files.
  /// On a page opened in a library it offers only the files the page's
  /// scoped reads listed ([SiloLibraryScope.narrowVersions]); the watch
  /// state itself is never narrowed by the server.
  Future<SiloVersionMenu?> fetchVersionMenu(MediaItem item, {TranscodeQualityPreset? qualityPreset}) async {
    final watch = await _watchDetail(item.id);
    final versions = SiloLibraryScope.narrowVersions(
      SiloMappers.watchVersions(watch),
      _libraryScopes.fileIdsFor(item.id),
    );
    if (versions.isEmpty) return null;
    return SiloVersionMenu.fromWatch(watch, versions, capRank: SiloVersionSelector.capRank(qualityPreset));
  }

  @override
  Future<ScrubPreviewSource?> createScrubPreviewSource({
    required MediaItem item,
    required MediaSourceInfo mediaSource,
  }) => SiloTrickplayService.load(
    api: _api,
    itemId: item.id,
    fileId: mediaSource.mediaSourceId,
    watchDetail: () => _watchDetail(item.id),
  );

  @override
  double get watchedThreshold => 0.9;

  /// Session progress persists the resume point and scrobbles on the server
  /// (`progress_persistence: server`). Silo applies its own completion rule
  /// to the stop, so a stop past [watchedThreshold] also confirms the watched
  /// mark itself ([_confirmFinished]); the tracker issues no mark of its own.
  @override
  bool get marksWatchedOnPlaybackStopped => true;

  // ---------------------------------------------------------------------------
  // Progress reporting
  // ---------------------------------------------------------------------------

  static double _seconds(Duration position) => position.inMilliseconds / 1000.0;

  Future<void> _sendProgress(_SiloPlaybackSession session, Duration position, bool isPaused) async {
    if (session.stopped) return;
    session.sequence++;
    final response = await _api.request(
      'POST',
      '/api/v2/playback/${Uri.encodeComponent(session.sessionId)}/progress',
      body: {
        'installation_id': session.installationId,
        'sequence': session.sequence,
        'position': _seconds(position),
        'is_paused': isPaused,
      },
    );
    final status = response.statusCode;
    if (status == 404 || status == 410) {
      // The server ended or forgot the session; nothing more to report to it.
      session.stopped = true;
      _sessions.remove(session.sessionId);
      final end = SiloSessionEnd.of(status, response.data);
      if (end != null) {
        // An administrator stopped it, or it stayed paused too long: leave
        // playback and write nothing more.
        _endedSessions[session.sessionId] = end;
        appLogger.i('SiloClient: the server ended this playback session (410 ${end.problemCode}); leaving playback');
        throw _sessionEndedException(end, response.data);
      }
      return;
    }
    throwIfHttpError(response);
    session.lastReportedPosition = position;
  }

  PlaybackSessionTerminatedException _sessionEndedException(SiloSessionEnd end, Object? problem) =>
      PlaybackSessionTerminatedException(
        code: 410,
        reason: siloProblemDetail(problem) ?? end.problemCode,
        leavePlayback: true,
        leaveNotice: end.notice,
      );

  bool isPlaybackSessionLive(String playSessionId) {
    final session = _sessions[playSessionId];
    return session != null && !session.stopped && session.stopping == null;
  }

  /// One progress post before the player replaces [playSessionId] with a
  /// fresh session (a seek outside the open stream, a track or quality
  /// change, stream recovery, Retry). Plezilo restarts by starting a new
  /// session rather than replanning, and a stop of a session the server ended
  /// answers `200 replayed`, so without this the restart would undo the end:
  /// the contract asks such a client to post progress first and leave on 410
  /// (protocol v3 §6.3). It repeats the last sample the server took, paused,
  /// as the player is while it reloads. A session that never reported is not
  /// asked (the paused timeout only ends sessions that report); a 404 or a
  /// failed post lets the restart go on.
  Future<void> confirmPlaybackSessionBeforeRestart(String playSessionId) async {
    final ended = _endedSessions[playSessionId];
    if (ended != null) throw _sessionEndedException(ended, null);
    final session = _sessions[playSessionId];
    final position = session?.lastReportedPosition;
    if (session == null || session.stopped || session.stopping != null || position == null) return;
    try {
      await _sendProgress(session, position, true);
    } on PlaybackSessionTerminatedException {
      rethrow;
    } catch (e) {
      appLogger.d('SiloClient: progress before a restart failed; restarting anyway', error: e.runtimeType);
    }
  }

  /// Stops [session]. A failed stop keeps the session (same `stop_id`) so a
  /// later reload of the item retries it, up to [_maxStopAttempts] times.
  Future<void> _stopSession(_SiloPlaybackSession session, {required Duration? position, required bool isPaused}) {
    if (session.stopped) return Future.value();
    return session.stopping ??= () async {
      try {
        if (position != null) session.stopSequence ??= ++session.sequence;
        final response = await _api.request(
          'DELETE',
          '/api/v2/playback/${Uri.encodeComponent(session.sessionId)}',
          body: {
            'installation_id': session.installationId,
            'stop_id': session.stopId,
            if (position != null) ...{
              'sequence': session.stopSequence,
              'position': _seconds(position),
              'is_paused': isPaused,
            },
          },
        );
        final status = response.statusCode;
        if (status != 404 && status != 410) throwIfHttpError(response);
        // The server ended it: like a refused progress report, nothing more
        // is written for it (no watched mark either).
        final end = SiloSessionEnd.of(status, response.data);
        if (end != null) _endedSessions[session.sessionId] = end;
        session.stopped = true;
      } finally {
        if (session.stopped || ++session.stopAttempts >= _maxStopAttempts) {
          session.stopped = true;
          _sessions.remove(session.sessionId);
        }
        session.stopping = null;
      }
    }();
  }

  static const _maxStopAttempts = 3;

  @override
  Future<void> reportPlaybackStarted({
    required String itemId,
    required Duration position,
    Duration? duration,
    String? playSessionId,
    String? playMethod,
    String? liveStreamId,
    String? mediaSourceId,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
  }) async {
    final session = playSessionId == null ? null : _sessions[playSessionId];
    if (session == null) return;
    await _sendProgress(session, position, false);
  }

  @override
  Future<void> reportPlaybackProgress({
    required String itemId,
    required Duration position,
    required Duration duration,
    bool isPaused = false,
    String? playSessionId,
    String? playMethod,
    String? liveStreamId,
    String? mediaSourceId,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
  }) async {
    if (_endedSessions.containsKey(playSessionId)) return;
    final session = playSessionId == null ? null : _sessions[playSessionId];
    if (session == null) {
      // A downloaded file plays without a server session.
      await _syncProgress(itemId, position: position, duration: duration);
      return;
    }
    await _sendProgress(session, position, isPaused);
  }

  @override
  Future<void> reportPlaybackStopped({
    required String itemId,
    required Duration position,
    Duration? duration,
    String? playSessionId,
    String? liveStreamId,
    String? mediaSourceId,
    int? audioStreamIndex,
    int? subtitleStreamIndex,
    PlaybackReportMetadata report = const PlaybackReportMetadata.live(),
  }) async {
    if (_endedSessions.containsKey(playSessionId)) return;
    final session = playSessionId == null ? null : _sessions[playSessionId];
    if (session == null) {
      final total = duration;
      if (report.isOfflineReplay) {
        // Progress queued offline (Silo Android #847): sent with the time it
        // was played, so the server's newest-write-wins keeps progress made
        // since on another device, and its own watched threshold decides
        // completion (a finished offline play arrives at the full duration).
        // Stamping it with the send time let a stale queued position beat
        // newer progress and bring back a resume point.
        // A stop in the downloaded file's end credits goes up as the full
        // duration (Silo Android #1038); the local resume point keeps the
        // real position.
        final sent = await _downloadedReportPosition(itemId, position, total);
        await _syncProgress(itemId, position: sent, duration: total, updatedAt: report.recordedAt);
        return;
      }
      // A downloaded file played online: no session to stop. Past the watched
      // threshold, or in the file's end credits (Silo Android #1038), the item
      // is marked played, as a finished session is below; otherwise the
      // resume point is written.
      final sent = await _downloadedReportPosition(itemId, position, total);
      if (_isFinishedPlay(sent, total)) {
        await _api.send('POST', '/api/v2/watched/${Uri.encodeComponent(itemId)}');
      } else {
        await _syncProgress(itemId, position: position, duration: total);
      }
      return;
    }
    if (session.heldForReanchor) {
      // A seek's reload follows with a seek_reanchor replan of this session:
      // the stop report only records the position (the hold's timeout stops
      // it should no replan come).
      try {
        await _sendProgress(session, position, true);
      } on PlaybackSessionTerminatedException {
        _releaseHold(session);
        rethrow;
      } catch (e) {
        appLogger.d('SiloClient: progress of a held session failed', error: e.runtimeType);
      }
      return;
    }
    await _stopSession(session, position: position, isPaused: true);
    if (_endedSessions.containsKey(session.sessionId)) return;
    final item = session.item;
    if (item != null && _isFinishedPlay(position, duration)) await _confirmFinished(item, position, duration!);
  }

  /// Whether a play that ended at [position] of [duration] counts as watched
  /// by Plezilo's rule ([watchedThreshold]), the one its own watched check
  /// uses.
  bool _isFinishedPlay(Duration position, Duration? duration) =>
      duration != null &&
      duration > Duration.zero &&
      position.inMilliseconds >= duration.inMilliseconds * watchedThreshold;

  /// A session stopped past [watchedThreshold]: `POST /watched/{id}` so the
  /// server records it as watched too.
  ///
  /// The stop alone is not enough. Silo judges completion by its own rule
  /// (the scanned file's duration, the administrator's watched share, by
  /// default more than 90%), which can disagree with the player's clock, and
  /// a title already watched once keeps its played flag while a re-watch's
  /// resume point puts it back in Continue Watching. Either way Plezilo
  /// showed the title watched while the server kept a resume point near the
  /// end and left it in Continue Watching. The mark is a no-op on a title the
  /// stop completed (no second play is recorded); on one the server still
  /// holds in progress, or mid-re-watch, it records the play and clears the
  /// resume point (the contract of `POST /watched/{id}`). The acknowledged
  /// watched event then drops the card from Continue Watching and reloads
  /// the row. A failed mark is logged and leaves the stop as it was.
  Future<void> _confirmFinished(MediaItem item, Duration position, Duration duration) async {
    appLogger.i(
      'SiloClient: playback stopped at ${_seconds(position).toStringAsFixed(0)} s of '
      '${_seconds(duration).toStringAsFixed(0)} s; marking the title watched',
    );
    try {
      await _api.send('POST', '/api/v2/watched/${Uri.encodeComponent(item.id)}');
    } catch (e) {
      appLogger.w('SiloClient: watched mark after a finished playback failed', error: e);
      return;
    }
    WatchStateNotifier().notifyWatched(
      item: item,
      isNowWatched: true,
      cacheServerId: cacheServerId,
      serverAcknowledged: true,
    );
  }

  /// `POST /api/v2/sync/progress`: a resume point written without a playback
  /// session, stamped with the event time ([updatedAt], else now) so an
  /// offline write merges last-write-wins. A time ahead of this device's clock
  /// is sent as now.
  Future<void> _syncProgress(
    String itemId, {
    required Duration position,
    Duration? duration,
    DateTime? updatedAt,
  }) async {
    final now = DateTime.now();
    final eventTime = updatedAt == null || updatedAt.isAfter(now) ? now : updatedAt;
    final response = await _api.send(
      'POST',
      '/api/v2/sync/progress',
      body: {
        'items': [
          {
            'media_item_id': itemId,
            'position_ms': position.inMilliseconds < 0 ? 0 : position.inMilliseconds,
            'duration_ms': duration == null || duration.isNegative ? 0 : duration.inMilliseconds,
            'updated_at': eventTime.toUtc().toIso8601String(),
          },
        ],
      },
    );
    final data = response.data;
    final items = data is Map ? data['items'] : null;
    final first = items is List && items.isNotEmpty ? items.first : null;
    if (first is Map && first['status'] == 'failure') {
      final failure = first['failure'];
      throw MediaServerHttpException(
        type: MediaServerHttpErrorType.unknown,
        statusCode: failure is Map ? (failure['status'] as num?)?.toInt() : null,
        message: 'Silo progress sync failed',
      );
    }
  }
}
