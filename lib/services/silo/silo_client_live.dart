part of 'silo_client.dart';

/// Live TV on Silo (`/api/v2/tv`, silo-server `docs/tv-api.md`, Silo Android
/// #1598 / #1608):
/// - `GET /tv/capabilities`: shown while `state` is `available` and `allowed`.
/// - Two kinds of channels in one lineup. A *scheduled* one plays library files
///   on a timetable: `POST /tv/channels/{id}/tune` names the file and position
///   on air, and `/playback/start` plays it with `origin: tv` and
///   `progress_persistence: client`, so nothing is written to the profile. A
///   *live* one (tuner or playlist) answers `session_required`:
///   `POST /tv/channels/{id}/session`, read until `ready`, its `master_url`
///   (a bearer address: never logged), a heartbeat, `DELETE` at the end.
/// - Favourites are the server's (`PUT` / `DELETE /tv/favorites/{id}`).
/// Not used: parts (`quick_start`), the rewind window, `direct`, the On Now
/// rows on Home and the `tv` events.
class _SiloGuide {
  _SiloGuide(this.at, this.base);

  final DateTime at;
  final Future<({List<LiveTvProgram> programs, Set<String> channels})> base;

  /// Rows read one at a time for channels past the pages read.
  final Map<String, List<LiveTvProgram>> extra = {};
  final Set<String> asked = {};
}

/// What one client's Live TV remembers between calls.
class _SiloLiveState {
  /// One player shows one picture: the server ends its other sessions.
  final String playerId = const Uuid().v4();
  final ValueNotifier<int> guideFilled = ValueNotifier(0);
  final Map<String, _SiloGuide> guides = {};
  final List<String> recent = [];
  int? channelCount;
  bool hevc = false;
  bool longReads = false;

  /// The live session the player shows, for `replace_session_id`.
  String? sessionId;
}

extension _SiloLive on SiloClient {
  static const channelPageSize = 500;
  static const maxChannelPages = 40;

  /// The guide's limits per call: 6 hours, 50 channels.
  static const guideWindow = Duration(hours: 6);
  static const guidePageSize = 50;
  static const maxGuidePages = 40;
  static const guideTtl = Duration(seconds: 60);

  /// Lineups up to this size read the guide with summaries (description and
  /// artwork); for larger ones they cost too much.
  static const summaryChannels = 100;
  static const liveStartLimit = Duration(seconds: 45);

  Future<bool> _tvAvailable() async {
    final response = await _api.request('GET', '/api/v2/tv/capabilities');
    // A server from before Live TV, or built without it.
    if (const {404, 405, 501}.contains(response.statusCode)) return false;
    throwIfHttpError(response);
    final data = response.data;
    if (data is! Map) return false;
    _tv.hevc = data['live_hevc'] == true;
    _tv.longReads = data['live_quick_start'] == true;
    final on = data['state'] == 'available' && data['allowed'] == true;
    appLogger.i('[silo] live tv: state=${data['state']} allowed=${data['allowed']}');
    return on;
  }

  static String? _nonEmpty(Object? value) => value is String && value.trim().isNotEmpty ? value : null;

  LiveTvChannel? _tvChannel(Map<String, dynamic> json) {
    final id = _nonEmpty(json['id']);
    if (id == null) return null;
    final logo = _nonEmpty(json['logo_url']);
    return LiveTvChannel(
      key: id,
      identifier: id,
      title: _nonEmpty(json['name']) ?? _nonEmpty(json['number']) ?? id,
      callSign: _nonEmpty(json['callsign']),
      number: _nonEmpty(json['number']),
      thumb: logo == null ? null : _api.resolveUrl(logo),
      group: _nonEmpty(json['group']),
      serverId: serverId.value,
      serverName: serverName,
    );
  }

  Future<List<LiveTvChannel>> _tvChannels({bool favoritesOnly = false}) async {
    for (var attempt = 0; ; attempt++) {
      final out = <LiveTvChannel>[];
      String? cursor;
      var restart = false;
      for (var page = 0; page < maxChannelPages; page++) {
        final response = await _api.request(
          'GET',
          '/api/v2/tv/channels',
          query: {'limit': '$channelPageSize', if (favoritesOnly) 'favorites_only': 'true', 'cursor': ?cursor},
        );
        // The lineup changed between two pages: read it from the start again.
        if (cursor != null && response.statusCode == 400 && attempt < 2) {
          restart = true;
          break;
        }
        throwIfHttpError(response);
        final data = response.data;
        if (data is! Map<String, dynamic>) break;
        for (final row in _itemsOf(data)) {
          if (_tvChannel(row) case final channel?) out.add(channel);
        }
        final next = _nextTvCursor(data);
        if (next == null || next == cursor) break;
        cursor = next;
      }
      if (restart) continue;
      if (!favoritesOnly) _tv.channelCount = out.length;
      return out;
    }
  }

  static String? _nextTvCursor(Map<String, dynamic> data) {
    final page = data['page'];
    return page is Map && page['has_more'] == true ? _nonEmpty(page['next_cursor']) : null;
  }

  static int? _tvEpoch(Object? iso) {
    final parsed = iso is String ? DateTime.tryParse(iso) : null;
    return parsed == null ? null : parsed.millisecondsSinceEpoch ~/ 1000;
  }

  static String _rfc3339(DateTime time) =>
      DateTime.fromMillisecondsSinceEpoch(time.millisecondsSinceEpoch ~/ 1000 * 1000, isUtc: true).toIso8601String();

  /// The programmes of one guide page's rows.
  Iterable<(String, List<LiveTvProgram>)> _tvRows(Map<String, dynamic> data) sync* {
    final summaries = data['summaries'] is Map ? data['summaries'] as Map : const {};
    for (final row in _itemsOf(data)) {
      final channel = row['channel'];
      final channelId = channel is Map ? _nonEmpty(channel['id']) : null;
      if (channelId == null) continue;
      final cells = row['cells'] is List ? row['cells'] as List : const [];
      yield (channelId, [for (final cell in cells.whereType<Map>()) ?_tvProgram(channelId, cell, summaries)]);
    }
  }

  LiveTvProgram? _tvProgram(String channelId, Map<dynamic, dynamic> cell, Map<dynamic, dynamic> summaries) {
    if (cell['status'] == 'block' && cell['block'] is Map) {
      // A run of short programmes comes as one entry without titles.
      final block = cell['block'] as Map;
      final start = _tvEpoch(block['start_at']);
      final id = 'block:$channelId:$start';
      return LiveTvProgram(
        key: id,
        ratingKey: id,
        title: t.liveTv.shortPrograms(count: flexibleInt(block['program_count']) ?? 2),
        beginsAt: start,
        endsAt: _tvEpoch(block['end_at']),
        channelIdentifier: channelId,
        serverId: serverId.value,
        serverName: serverName,
      );
    }
    final program = cell['program'];
    if (cell['status'] != 'program' || program is! Map) return null;
    final id = _nonEmpty(program['id']);
    final title = _nonEmpty(program['title']);
    // Time without a listing carries the channel's name only.
    if (id == null || title == null || program['listing'] == 'none') return null;
    final summary = summaries[program['media_item_id']];
    final info = summary is Map ? summary : const {};
    final subtitle = _nonEmpty(program['subtitle']);
    final episode = flexibleInt(program['episode_number']);
    final image = _nonEmpty(info['backdrop_url']) ?? _nonEmpty(info['poster_url']) ?? _nonEmpty(program['image_url']);
    return LiveTvProgram(
      key: id,
      ratingKey: id,
      title: subtitle ?? title,
      grandparentTitle: subtitle == null ? null : title,
      summary: _nonEmpty(info['overview']) ?? _nonEmpty(program['description']),
      type: subtitle != null || episode != null ? 'episode' : 'movie',
      year: flexibleInt(program['year']) ?? flexibleInt(info['year']),
      beginsAt: _tvEpoch(program['start_at']),
      endsAt: _tvEpoch(program['end_at']),
      index: episode,
      parentIndex: flexibleInt(program['season_number']),
      thumb: image == null ? null : _api.resolveUrl(image),
      channelIdentifier: channelId,
      premiere: program['is_premiere'] == true || program['is_new'] == true,
      serverId: serverId.value,
      serverName: serverName,
    );
  }

  static String _guideKey(DateTime from, DateTime to) => '${from.millisecondsSinceEpoch}-${to.millisecondsSinceEpoch}';

  Future<List<LiveTvProgram>> _tvGuide(DateTime? from, DateTime? to) async {
    final start = from ?? DateTime.now();
    final end = to ?? start.add(guideWindow);
    final key = _guideKey(start, end);
    _tv.guides.removeWhere((_, guide) => DateTime.now().difference(guide.at) > guideTtl);
    // Read again soon after a row was filled in: the pages are not.
    final guide = _tv.guides[key] ??= _SiloGuide(DateTime.now(), _readTvGuide(start, end));
    final ({List<LiveTvProgram> programs, Set<String> channels}) base;
    try {
      base = await guide.base;
    } catch (_) {
      if (identical(_tv.guides[key], guide)) _tv.guides.remove(key);
      rethrow;
    }
    return [...base.programs, for (final row in guide.extra.values) ...row];
  }

  Iterable<(DateTime, DateTime)> _guideWindows(DateTime from, DateTime to) sync* {
    for (var start = from; start.isBefore(to); start = start.add(guideWindow)) {
      final end = start.add(guideWindow);
      yield (start, end.isBefore(to) ? end : to);
    }
  }

  Future<({List<LiveTvProgram> programs, Set<String> channels})> _readTvGuide(DateTime from, DateTime to) async {
    final programs = <String, LiveTvProgram>{};
    final channels = <String>{};
    final count = _tv.channelCount;
    final summary = count != null && count <= summaryChannels;
    final windows = _guideWindows(from, to).toList();
    final pagesEach = (maxGuidePages ~/ windows.length).clamp(1, maxGuidePages);
    var first = true;
    for (final (start, end) in windows) {
      String? cursor;
      for (var page = 0; page < pagesEach; page++) {
        final Map<String, dynamic> data;
        try {
          data = await _api.getJson(
            '/api/v2/tv/guide',
            query: {
              'start': _rfc3339(start),
              'end': _rfc3339(end),
              'limit': '$guidePageSize',
              if (summary) ...{'include': 'summary', 'backdrop_width': '640'},
              'cursor': ?cursor,
            },
          );
        } catch (e) {
          if (first) rethrow;
          // What was read is still a guide; the rest is asked for by row.
          appLogger.d('[silo] guide cut short', error: e.runtimeType);
          break;
        }
        first = false;
        for (final (channelId, row) in _tvRows(data)) {
          channels.add(channelId);
          // A programme across two windows comes in both.
          for (final program in row) {
            programs[program.key!] = program;
          }
        }
        final next = _nextTvCursor(data);
        if (next == null || next == cursor) break;
        cursor = next;
      }
    }
    appLogger.d('[silo] guide channels=${channels.length} programs=${programs.length}');
    return (programs: programs.values.toList(), channels: channels);
  }

  /// Fill the rows of channels on screen that the guide's pages did not reach
  /// (a lineup can hold tens of thousands).
  Future<void> _fillTvRows(List<String> channelKeys, DateTime from, DateTime to) async {
    final guide = _tv.guides[_guideKey(from, to)];
    if (guide == null) return;
    final Set<String> read;
    try {
      read = (await guide.base).channels;
    } catch (_) {
      return;
    }
    final missing = [
      for (final key in channelKeys)
        if (!read.contains(key) && guide.asked.add(key)) key,
    ];
    if (missing.isEmpty) return;
    var filled = false;
    final queue = missing.iterator;
    Future<void> worker() async {
      while (queue.moveNext()) {
        final channelId = queue.current;
        final row = <String, LiveTvProgram>{};
        try {
          for (final (start, end) in _guideWindows(from, to)) {
            final data = await _api.getJson(
              '/api/v2/tv/guide',
              query: {'start': _rfc3339(start), 'end': _rfc3339(end), 'channel_id': channelId},
            );
            for (final (_, programs) in _tvRows(data)) {
              for (final program in programs) {
                row[program.key!] = program;
              }
            }
          }
        } catch (e) {
          guide.asked.remove(channelId);
          appLogger.d('[silo] guide row failed', error: e.runtimeType);
          continue;
        }
        if (row.isEmpty) continue;
        guide.extra[channelId] = row.values.toList();
        filled = true;
      }
    }

    await Future.wait([for (var i = 0; i < 4; i++) worker()]);
    if (filled) _tv.guideFilled.value++;
  }

  // ---------------------------------------------------------------------------
  // Playing
  // ---------------------------------------------------------------------------

  Future<LiveTvPlaybackSession> _startTv(
    String channelKey,
    TranscodeQualityPreset quality, {
    bool hevc = true,
    Future<void> Function(Duration) wait = Future<void>.delayed,
  }) async {
    for (var attempt = 0; ; attempt++) {
      final response = await _api.request(
        'POST',
        '/api/v2/tv/channels/${Uri.encodeComponent(channelKey)}/tune',
        timeout: MediaServerTimeouts.tune,
      );
      if (response.statusCode >= 400) _tvRefused(response.statusCode, response.data);
      final tune = response.data is Map ? response.data as Map : const {};
      final answered = DateTime.now();
      switch (tune['status']) {
        case 'session_required':
          return _startTvLive(channelKey, quality, hevc: hevc, wait: wait);
        case 'on_air' when _nonEmpty(tune['file_id']) != null:
          final server = DateTime.tryParse(tune['server_time']?.toString() ?? '');
          final slotEnd = DateTime.tryParse(tune['slot_end_at']?.toString() ?? '');
          final left = server == null || slotEnd == null ? null : slotEnd.difference(server);
          if (left != null && left <= const Duration(seconds: 3) && attempt < 2) {
            // The programme is over but for a moment: take the next one.
            await wait((left.isNegative ? Duration.zero : left) + const Duration(milliseconds: 500));
            continue;
          }
          return _startTvFile(channelKey, quality, tune, answered);
        default:
          final retry = flexibleInt(tune['retry_after_seconds']);
          if (retry != null && retry <= 10 && attempt < 2) {
            await wait(Duration(seconds: retry.clamp(1, 10)));
            continue;
          }
          throw PlaybackException(t.liveTv.tofaChannelOffAir, reason: PlaybackFailureReason.noPlayableSource);
      }
    }
  }

  static Never _tvRefused(int status, Object? problem, {String? type, String? code}) {
    final kind = type ?? siloProblemCode(problem);
    String? reason = code;
    if (reason == null && problem is Map && problem['errors'] is List) {
      final first = (problem['errors'] as List).whereType<Map>().firstOrNull;
      reason = first?['code']?.toString();
    }
    appLogger.w('[silo] live channel refused status=$status type=${kind ?? '-'} reason=${reason ?? '-'}');
    throw PlaybackException(
      _tvMessage(kind, reason),
      reason: status == 403
          ? PlaybackFailureReason.playbackNotAllowed
          : kind == 'tv_unsupported_source'
          ? PlaybackFailureReason.noPlayableSource
          : PlaybackFailureReason.serverUnavailable,
    );
  }

  static String _tvMessage(String? type, String? reason) => switch ((type, reason)) {
    ('tv_stream_limit_reached', 'conversion_off' || 'conversion_limit' || 'conversion_too_slow') =>
      t.liveTv.siloChannelConversion,
    ('tv_stream_limit_reached', _) || (_, 'outranked') => t.liveTv.siloChannelLimit,
    ('tv_stream_stopped', _) || (_, 'stopped_by_admin') => t.liveTv.siloChannelStopped,
    _ => t.liveTv.tofaChannelUnavailable,
  };

  Future<LiveTvPlaybackSession> _startTvLive(
    String channelKey,
    TranscodeQualityPreset quality, {
    required bool hevc,
    required Future<void> Function(Duration) wait,
  }) async {
    final kbps = quality.videoBitrateKbps;
    final takesHevc = hevc && _tv.hevc && SiloPlaybackCaps.videoCodecs().contains('hevc');
    final attemptId = const Uuid().v4();
    Map<String, Object?> body(String installationId) => {
      'installation_id': installationId,
      'player_instance_id': _tv.playerId,
      'attempt_id': attemptId,
      'replace_session_id': ?_tv.sessionId,
      'client_capabilities': {
        if (takesHevc) ...{
          'video_codecs': ['hevc'],
          'max_width': 3840,
          'max_height': 2160,
          'dynamic_ranges': ['hdr10', 'hlg'],
          'max_bitrate': ?(kbps == null ? null : kbps * 1000),
        },
      },
    };
    final path = '/api/v2/tv/channels/${Uri.encodeComponent(channelKey)}/session';
    Future<MediaServerResponse> send(String installationId) async {
      final sent = body(installationId);
      try {
        return await _api.request('POST', path, body: sent, timeout: MediaServerTimeouts.tune);
      } on MediaServerHttpException catch (e) {
        if (e.statusCode != null || e.isCancellation) rethrow;
        // A lost answer: the same attempt opens nothing twice.
        return _api.request('POST', path, body: sent, timeout: MediaServerTimeouts.tune);
      }
    }

    var response = await send(await _ensureInstallationId());
    if (response.statusCode == 409 && siloProblemCode(response.data) == 'installation_changed') {
      response = await send(await _ensureInstallationId(refresh: true));
    }
    if (response.statusCode >= 400) _tvRefused(response.statusCode, response.data);
    var data = response.data;
    final id = data is Map ? _nonEmpty(data['id']) : null;
    if (data is! Map || id == null) {
      throw PlaybackException(t.messages.playbackDataInvalid, reason: PlaybackFailureReason.invalidPlaybackData);
    }
    final deadline = DateTime.now().add(liveStartLimit);
    try {
      while (data is Map && data['state'] == 'starting') {
        if (DateTime.now().isAfter(deadline)) {
          throw PlaybackException(t.liveTv.tofaChannelUnavailable, reason: PlaybackFailureReason.serverUnavailable);
        }
        if (!_tv.longReads) await wait(const Duration(seconds: 1));
        final read = await _api.request(
          'GET',
          '/api/v2/tv/sessions/${Uri.encodeComponent(id)}',
          query: {if (_tv.longReads) 'wait_seconds': '10'},
          timeout: MediaServerTimeouts.tune,
        );
        if (_tv.longReads && read.statusCode == 422) {
          _tv.longReads = false;
          continue;
        }
        if (read.statusCode >= 400) _tvRefused(read.statusCode, read.data);
        data = read.data;
      }
      if (data is Map && data['state'] == 'ended') {
        final refusal = data['refusal'];
        if (refusal is Map) {
          _tvRefused(0, null, type: refusal['type']?.toString(), code: refusal['code']?.toString() ?? '');
        }
        _tvRefused(0, null, type: 'ended', code: data['end_reason']?.toString() ?? '');
      }
      final url = data is Map ? _nonEmpty(data['master_url']) : null;
      if (url == null) {
        throw PlaybackException(t.messages.playbackDataInvalid, reason: PlaybackFailureReason.invalidPlaybackData);
      }
      final interval = flexibleInt((data as Map)['heartbeat_interval_seconds']) ?? 15;
      appLogger.i('[silo] live channel ready hevc_declared=$takesHevc');
      _tv.sessionId = id;
      // The path carries the session's grant.
      LogRedactionManager.registerStreamUrl(_api.resolveUrl(url));
      LogRedactionManager.registerRotatingToken(RegExp('/live/s/([^/]+)/').firstMatch(url)?.group(1));
      return _SiloTvLiveSession(
        this,
        channelKey,
        quality,
        id: id,
        url: _api.resolveUrl(url),
        interval: Duration(seconds: interval.clamp(5, 40)),
        hevc: takesHevc,
      );
    } catch (_) {
      unawaited(_stopTvLive(id));
      rethrow;
    }
  }

  Future<void> _stopTvLive(String id) async {
    if (_tv.sessionId == id) _tv.sessionId = null;
    try {
      await _api.request('DELETE', '/api/v2/tv/sessions/${Uri.encodeComponent(id)}');
    } catch (e) {
      appLogger.d('[silo] live session stop failed', error: e.runtimeType);
    }
  }

  Future<LiveTvPlaybackSession> _startTvFile(
    String channelKey,
    TranscodeQualityPreset quality,
    Map<dynamic, dynamic> tune,
    DateTime answered,
  ) async {
    final fileId = tune['file_id'].toString();
    final from = tune['start_position_seconds'];
    final position =
        Duration(milliseconds: from is num && from.isFinite && from > 0 ? (from * 1000).round() : 0) +
        DateTime.now().difference(answered);
    final Map<String, dynamic> decision;
    try {
      decision = await _startPlayback(
        fileId: fileId,
        preset: quality,
        startPosition: position,
        shapeBody: (body) => {...body, 'origin': 'tv', 'progress_persistence': 'client'},
      );
    } catch (error, stackTrace) {
      if (error is PlaybackException) rethrow;
      Error.throwWithStackTrace(classifyPlaybackFailure(error), stackTrace);
    }
    final plan = decision['playback_plan'];
    final stream = plan is Map ? plan['stream'] : null;
    final url = stream is Map ? _nonEmpty(stream['url']) : null;
    final sessionId = (decision['session_id'] ?? (plan is Map ? plan['session_id'] : null))?.toString();
    if (decision['outcome'] != 'playable' || url == null || sessionId == null) {
      final terminal = decision['terminal'];
      throw PlaybackException(
        (terminal is Map ? _nonEmpty(terminal['message']) : null) ?? t.messages.playbackFailed,
        reason: PlaybackFailureReason.noPlayableSource,
      );
    }
    final session = _sessions[sessionId] = _SiloPlaybackSession(
      sessionId: sessionId,
      installationId: decision['_installation_id'].toString(),
      itemId: 'tv:$channelKey',
      fileId: fileId,
    );
    // The server moves the position when it plays another version; a stream
    // that starts part-way in counts from there.
    final timeline = (plan as Map)['timeline'];
    final moved = timeline is Map ? timeline['source_start_seconds'] : null;
    final source = moved is num && moved.isFinite && moved >= 0
        ? Duration(milliseconds: (moved * 1000).round())
        : position;
    final start = source - SiloMappers.planTimelineOffset(plan);
    appLogger.i('[silo] scheduled channel delivery=${plan['delivery']} start=${source.inSeconds}s');
    final program = tune['program'];
    final begins = program is Map ? _tvEpoch(program['start_at']) : null;
    final ends = program is Map ? _tvEpoch(program['end_at']) : null;
    return _SiloTvFileSession(
      this,
      channelKey,
      quality,
      url: _streamUrl(url),
      session: session,
      source: source,
      start: start.isNegative ? Duration.zero : start,
      program: LiveProgramInfo(
        id: program is Map ? _nonEmpty(program['id']) : null,
        beginsAt: begins,
        durationMs: begins == null || ends == null ? null : (ends - begins) * 1000,
      ),
    );
  }
}

/// The parts both kinds of channel share: no rewinding, no server subtitles.
abstract class _SiloTvSession implements LiveTvPlaybackSession, LiveTvRetunesAtEnd {
  _SiloTvSession(this._client, this._channelKey, this._quality, {required this.url});

  final SiloClient _client;
  final String _channelKey;
  final TranscodeQualityPreset _quality;
  final String url;

  @override
  LiveTvBackgroundPolicy get backgroundPolicy => LiveTvBackgroundPolicy.stopAndExit;

  @override
  CaptureBuffer? get captureBuffer => null;

  @override
  List<MediaSubtitleTrack> get subtitleTracks => const [];

  @override
  bool get canTimeShift => false;

  @override
  Future<String?> streamUrlAt({int? offsetSeconds, MediaSubtitleTrack? subtitleTrack}) async =>
      offsetSeconds == null && subtitleTrack == null ? url : null;
}

/// A live channel: kept by a heartbeat, whatever the player reports.
class _SiloTvLiveSession extends _SiloTvSession {
  _SiloTvLiveSession(
    super.client,
    super.channelKey,
    super.quality, {
    required this.id,
    required super.url,
    required Duration interval,
    required this.hevc,
  }) {
    _timer = Timer.periodic(interval, (_) => unawaited(_beat()));
  }

  final String id;
  final bool hevc;
  Timer? _timer;
  bool _paused = false;
  bool _ended = false;

  @override
  LiveProgramInfo get program => LiveProgramInfo.none;

  Future<void> _beat() async {
    if (_ended) return;
    try {
      final response = await _client._api.request(
        'POST',
        '/api/v2/tv/sessions/${Uri.encodeComponent(id)}/heartbeat',
        body: {'is_paused': _paused},
      );
      if (response.statusCode == 404 || response.statusCode == 410) {
        // The player finds out from its next fetch and tunes again.
        appLogger.i('[silo] live session ended on the server');
        _timer?.cancel();
      }
    } catch (e) {
      appLogger.d('[silo] live heartbeat failed', error: e.runtimeType);
    }
  }

  @override
  Future<LiveTimelineUpdate?> reportTimeline({
    required String state,
    required int positionMs,
    required int durationMs,
  }) async {
    if (state == 'stopped') {
      await discard();
      return null;
    }
    final paused = state == 'paused';
    if (paused != _paused) {
      _paused = paused;
      await _beat();
    }
    return null;
  }

  @override
  Future<void> discard() async {
    if (_ended) return;
    _ended = true;
    _timer?.cancel();
    await _client._stopTvLive(id);
  }

  /// A session still running is opened again (the stream changed its shape);
  /// one the server ended for good says why; anything else starts anew, without
  /// HEVC once that failed.
  @override
  Future<LiveTvPlaybackSession?> recover({required bool directStream, required bool directStreamAudio}) async {
    if (!_ended && (directStream || !hevc)) {
      try {
        final read = await _client._api.request('GET', '/api/v2/tv/sessions/${Uri.encodeComponent(id)}');
        final data = read.data;
        if (read.statusCode == 200 && data is Map) {
          if (data['state'] == 'ready' && directStream) return this;
          final reason = data['state'] == 'ended' ? data['end_reason']?.toString() : null;
          if (_finalReasons.contains(reason)) _SiloLive._tvRefused(410, null, type: 'ended', code: reason);
        }
      } on PlaybackException {
        rethrow;
      } catch (e) {
        appLogger.d('[silo] live session read failed', error: e.runtimeType);
      }
    }
    final next = await _client._startTv(_channelKey, _quality, hevc: hevc && directStream);
    unawaited(discard());
    return next;
  }

  /// Ends the player must not answer with a start of its own.
  static const _finalReasons = {
    'access_changed',
    'profile_changed',
    'signed_out',
    'stopped_by_admin',
    'outranked',
    'repeating_clip',
    'unsupported_source',
  };
}

/// A scheduled channel: the library file on air, from where the channel is.
class _SiloTvFileSession extends _SiloTvSession implements LiveTvFileStream, LiveTvStreamHeaders {
  _SiloTvFileSession(
    super.client,
    super.channelKey,
    super.quality, {
    required super.url,
    required this.session,
    required this.source,
    required this.start,
    required this.program,
  });

  final _SiloPlaybackSession session;

  /// Where the channel was in the file when it was tuned, for progress.
  final Duration source;
  final Duration start;

  @override
  final LiveProgramInfo program;

  @override
  Duration get startPosition => start;

  @override
  Map<String, String> get streamHeaders => _client.streamHeaders;

  @override
  Future<LiveTimelineUpdate?> reportTimeline({
    required String state,
    required int positionMs,
    required int durationMs,
  }) async {
    final position = source + Duration(milliseconds: positionMs);
    if (state == 'stopped') {
      await _end(position);
    } else {
      await _client._sendProgress(session, position, state == 'paused');
    }
    return null;
  }

  Future<void> _end(Duration? position) async {
    try {
      await _client._stopSession(session, position: position, isPaused: true);
    } catch (e) {
      appLogger.d('[silo] scheduled channel stop failed', error: e.runtimeType);
    }
  }

  @override
  Future<void> discard() => _end(null);

  /// The programme ended, or its stream broke: what the channel shows now.
  @override
  Future<LiveTvPlaybackSession?> recover({required bool directStream, required bool directStreamAudio}) async {
    await _end(null);
    return _client._startTv(_channelKey, _quality);
  }
}

class _SiloLiveTvSupport implements LiveTvSupport, LiveTvChannelGroups, LiveTvGuideOnDemand {
  _SiloLiveTvSupport(this._client);

  final SiloClient _client;

  @override
  LiveTvDvrSupport? get dvr => null;

  @override
  Future<bool> isAvailable() => _client._tvAvailable();

  @override
  Future<List<LiveTvChannel>> fetchChannels({String? lineup}) => _client._tvChannels();

  @override
  Future<List<LiveTvProgram>> fetchSchedule({DateTime? from, DateTime? to}) => _client._tvGuide(from, to);

  @override
  Future<LiveTvPlaybackSession?> startPlayback(
    String channelKey, {
    String? dvrKey,
    TranscodeQualityPreset quality = TranscodeQualityPreset.original,
  }) async {
    final session = await _client._startTv(channelKey, quality);
    await markChannelWatched(channelKey);
    return session;
  }

  /// The channels carry their own group.
  @override
  Future<List<String>> fetchGroups() async => const [];

  @override
  Future<List<String>> fetchRecentChannelKeys() async => List.of(_client._tv.recent);

  @override
  Future<void> markChannelWatched(String channelKey) async {
    final recent = _client._tv.recent
      ..remove(channelKey)
      ..insert(0, channelKey);
    if (recent.length > 20) recent.removeLast();
  }

  @override
  void channelsShown(List<String> channelKeys, {required DateTime from, required DateTime to}) =>
      unawaited(_client._fillTvRows(channelKeys, from, to));

  @override
  Listenable get guideFilled => _client._tv.guideFilled;

  @override
  Future<String> buildFavoriteChannelSource({String? lineup}) async => 'server://${_client.serverId.value}/silo';

  @override
  String get favoriteStoreKey => 'silo:${_client.connection.id}';

  @override
  FavoriteChannelPersistenceMode get favoritePersistenceMode => FavoriteChannelPersistenceMode.serverSlice;

  @override
  Future<List<FavoriteChannel>> fetchFavoriteChannels({bool migrate = true, void Function()? checkCurrent}) async {
    final channels = await _client._tvChannels(favoritesOnly: true);
    checkCurrent?.call();
    final source = await buildFavoriteChannelSource();
    return [for (final channel in channels) FavoriteChannel.fromLiveTvChannel(channel, source)];
  }

  @override
  Future<void> setFavoriteChannels(List<FavoriteChannel> channels, {void Function()? checkCurrent}) async {
    final current = {for (final c in await fetchFavoriteChannels(checkCurrent: checkCurrent)) c.id};
    final wanted = {for (final c in channels) c.id};
    Object? firstError;
    StackTrace? firstStack;
    for (final (id, on) in [
      for (final id in wanted.difference(current)) (id, true),
      for (final id in current.difference(wanted)) (id, false),
    ]) {
      checkCurrent?.call();
      try {
        await _client._api.send(on ? 'PUT' : 'DELETE', '/api/v2/tv/favorites/${Uri.encodeComponent(id)}');
      } catch (e, st) {
        firstError ??= e;
        firstStack ??= st;
      }
    }
    if (firstError != null) Error.throwWithStackTrace(firstError, firstStack!);
  }
}
