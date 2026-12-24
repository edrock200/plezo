import '../../i18n/strings.g.dart';
import '../../media/chapter_marker_classifier.dart';
import '../../media/media_backend.dart';
import '../../media/media_item.dart';
import '../../media/media_kind.dart';
import '../../media/media_library.dart';
import '../../media/media_part.dart';
import '../../media/media_rating.dart';
import '../../media/media_role.dart';
import '../../media/media_source_info.dart';
import '../../media/media_stream.dart';
import '../../media/media_version.dart';
import '../../media/remote_trailer.dart';
import '../../utils/json_utils.dart';
import 'silo_audiobook.dart';
import 'silo_subtitles.dart';
import 'silo_version_selector.dart';

/// Everything a mapping needs from the client: who the items belong to and
/// how to make a server URL absolute.
class SiloMappingContext {
  final String serverId;
  final String? serverName;
  final String Function(String url) resolveUrl;

  const SiloMappingContext({required this.serverId, required this.serverName, required this.resolveUrl});
}

/// The coarse media family of a Silo library's free-text `type`, matched the
/// way Silo's own clients do (case-insensitively).
enum SiloLibraryFamily { video, audio, reading, unknown }

/// Pure JSON → neutral-model mapping for Silo `/api/v2` payloads.
abstract final class SiloMappers {
  /// Where a playback plan's stream time 0 sits on the source timeline
  /// (`timeline.timeline_offset_seconds`). Silo sets it when a remux, or a
  /// transcode served from a growing playlist, starts part-way in: the copy's
  /// keyframe origin or the transcode's segment boundary at or before
  /// `start_position`, with `player_start_seconds` = start − offset. Direct
  /// play and transcodes with a complete playlist keep the source's clock
  /// (0). Anything unreadable, negative or past a year counts as 0.
  static Duration planTimelineOffset(Object? plan) {
    final timeline = plan is Map ? plan['timeline'] : null;
    final value = timeline is Map ? timeline['timeline_offset_seconds'] : null;
    if (value is! num) return Duration.zero;
    final seconds = value.toDouble();
    if (!seconds.isFinite || seconds <= 0 || seconds > 31536000) return Duration.zero;
    return Duration(microseconds: (seconds * Duration.microsecondsPerSecond).round());
  }

  /// How far the plan's stream can be sought (`timeline`): the window's end
  /// in source time (null when the server names none) and whether it can be
  /// sought anywhere (only an explicit `false` says no).
  static ({Duration? windowEnd, bool canSeekAnywhere}) planSeekWindow(Object? plan) {
    final timeline = plan is Map ? plan['timeline'] : null;
    if (timeline is! Map) return (windowEnd: null, canSeekAnywhere: true);
    final end = timeline['seek_window_end_seconds'];
    Duration? windowEnd;
    if (end is num && end.isFinite && end > 0 && end < 31536000) {
      windowEnd = Duration(microseconds: (end.toDouble() * Duration.microsecondsPerSecond).round());
    }
    return (windowEnd: windowEnd, canSeekAnywhere: timeline['can_seek_anywhere'] != false);
  }

  /// A text sidecar of a plan whose stream starts [offset] into the source.
  /// Sidecar cues are in source time while the player lays them on the
  /// stream's clock, so they are asked for as WebVTT shifted by −[offset]
  /// (`timestamp_offset`, which the server applies to `.vtt` only; Silo's
  /// Cast sender does the same). An ASS/SSA/SRT track loses its styling in
  /// that case. [url] unchanged, and [codec] null, when [offset] is zero.
  static ({String url, String? codec}) sidecarForTimeline(String url, Duration offset) {
    if (offset <= Duration.zero) return (url: url, codec: null);
    final uri = Uri.tryParse(url);
    if (uri == null) return (url: url, codec: null);
    final path = uri.path;
    final slash = path.lastIndexOf('/');
    final dot = path.lastIndexOf('.');
    final vttPath = dot > slash ? '${path.substring(0, dot)}.vtt' : path;
    final seconds = -offset.inMicroseconds / Duration.microsecondsPerSecond;
    final query = [
      for (final part in uri.query.split('&'))
        if (part.isNotEmpty && part.split('=').first != 'timestamp_offset') part,
      'timestamp_offset=$seconds',
    ].join('&');
    return (url: uri.replace(path: vttPath, query: query).toString(), codec: 'webvtt');
  }

  /// Prefix of the synthetic season ids used where Silo names a season only
  /// by series and number (episode cards). The real season `content_id` is
  /// used wherever the server gives one.
  static const seasonIdPrefix = 'silo-season:';

  /// A season's name in the app's language: "Specials" for season 0, else "Season N".
  static String seasonLabel(int seasonNumber) =>
      seasonNumber == 0 ? t.common.specials : t.common.seasonNumber(number: seasonNumber);

  static String syntheticSeasonId(String seriesId, int seasonNumber) => '$seasonIdPrefix$seasonNumber:$seriesId';

  /// Parse a [syntheticSeasonId]; `null` for any other id.
  static ({String seriesId, int seasonNumber})? parseSyntheticSeasonId(String id) {
    if (!id.startsWith(seasonIdPrefix)) return null;
    final rest = id.substring(seasonIdPrefix.length);
    final colon = rest.indexOf(':');
    if (colon <= 0) return null;
    final number = int.tryParse(rest.substring(0, colon));
    final seriesId = rest.substring(colon + 1);
    if (number == null || seriesId.isEmpty) return null;
    return (seriesId: seriesId, seasonNumber: number);
  }

  static SiloLibraryFamily libraryFamily(String? type) {
    final value = (type ?? '').trim().toLowerCase();
    const video = {'movie', 'movies', 'series', 'show', 'shows', 'tv', 'tvshows', 'video', 'videos', 'mixed'};
    const audio = {
      'music',
      'album',
      'albums',
      'artist',
      'artists',
      'audio',
      'audiobook',
      'audiobooks',
      'podcast',
      'podcasts',
    };
    const reading = {'ebook', 'ebooks', 'book', 'books', 'comic', 'comics', 'manga', 'reading'};
    if (video.contains(value)) return SiloLibraryFamily.video;
    if (audio.contains(value)) return SiloLibraryFamily.audio;
    if (reading.contains(value)) return SiloLibraryFamily.reading;
    return SiloLibraryFamily.unknown;
  }

  /// Audiobook library types (Silo's `isAudiobookLikeLibraryType`).
  static bool isAudiobookLibraryType(String? type) =>
      const {'audiobook', 'audiobooks'}.contains((type ?? '').trim().toLowerCase());

  /// Whether Plezy lists a library of this `type`: video libraries and
  /// audiobooks. Music has no item types in Silo's v2 contract, and e-books,
  /// comics, manga and podcasts have no Plezy surface, so those stay hidden.
  static bool isShownLibraryType(String? type) =>
      libraryFamily(type) == SiloLibraryFamily.video || isAudiobookLibraryType(type);

  static MediaKind libraryKind(String? type) {
    final value = (type ?? '').trim().toLowerCase();
    if (const {'movie', 'movies'}.contains(value)) return MediaKind.movie;
    // Silo has no music albums: on Silo an "album" is an audiobook.
    if (isAudiobookLibraryType(value)) return MediaKind.album;
    if (const {'series', 'show', 'shows', 'tv', 'tvshows'}.contains(value)) return MediaKind.show;
    // `video` and `mixed` hold movies and shows side by side.
    return MediaKind.unknown;
  }

  static MediaLibrary? library(Map<String, dynamic> json, SiloMappingContext ctx) {
    final id = json['id']?.toString();
    if (id == null || id.isEmpty) return null;
    final kind = libraryKind(json['type'] as String?);
    return MediaLibrary(
      id: id,
      backend: MediaBackend.silo,
      title: (json['name'] as String?) ?? id,
      kind: kind,
      defaultBrowseKinds: switch (kind) {
        MediaKind.movie => const [MediaKind.movie],
        MediaKind.show => const [MediaKind.show],
        MediaKind.album => const [MediaKind.album],
        _ => const [MediaKind.movie, MediaKind.show],
      },
      serverId: ctx.serverId,
      serverName: ctx.serverName,
    );
  }

  static MediaKind itemKind(String? type) => switch ((type ?? '').toLowerCase()) {
    'movie' || 'video' => MediaKind.movie,
    'series' || 'show' => MediaKind.show,
    'season' => MediaKind.season,
    'episode' => MediaKind.episode,
    'collection' => MediaKind.collection,
    // A book is Plezy's album (a container of audio); its page is Silo's
    // audiobook screen, not the music album screen.
    'audiobook' => MediaKind.album,
    _ => MediaKind.unknown,
  };

  /// Silo's catalog `type` filter value for a neutral kind.
  static String? catalogType(MediaKind? kind) => switch (kind) {
    MediaKind.movie => 'movie',
    MediaKind.show => 'series',
    MediaKind.episode => 'episode',
    MediaKind.album => 'audiobook',
    _ => null,
  };

  static String? _string(Object? value) {
    if (value is String) {
      final trimmed = value.trim();
      return trimmed.isEmpty ? null : trimmed;
    }
    if (value is num) return value.toString();
    return null;
  }

  static String? _url(Object? value, SiloMappingContext ctx) {
    final url = _string(value);
    return url == null ? null : ctx.resolveUrl(url);
  }

  static Map<String, dynamic>? _map(Object? value) => value is Map<String, dynamic> ? value : null;

  static List<String>? _strings(Object? value) {
    if (value is! List) return null;
    final out = value.map(_string).nonNulls.toList();
    return out.isEmpty ? null : out;
  }

  static double? _double(Object? value) {
    if (value is num && value.isFinite) return value.toDouble();
    if (value is String) return double.tryParse(value);
    return null;
  }

  static int? _epochSeconds(Object? iso) {
    final text = _string(iso);
    if (text == null) return null;
    final parsed = DateTime.tryParse(text);
    return parsed == null ? null : parsed.millisecondsSinceEpoch ~/ 1000;
  }

  static int? _secondsToMs(Object? seconds) {
    final value = _double(seconds);
    return value == null || value < 0 ? null : (value * 1000).round();
  }

  /// [_secondsToMs] for a length, where Silo's 0 means unknown.
  static int? _lengthMs(Object? seconds) {
    final ms = _secondsToMs(seconds);
    return ms == null || ms <= 0 ? null : ms;
  }

  static List<MediaRatingSource>? _ratings(Map<String, dynamic> json) {
    final out = <MediaRatingSource>[];
    final imdb = _double(json['rating_imdb']);
    if (imdb != null && imdb > 0) out.add(MediaRatingSource(source: 'imdb', value: imdb));
    final tmdb = _double(json['rating_tmdb']);
    if (tmdb != null && tmdb > 0) out.add(MediaRatingSource(source: 'tmdb', value: tmdb));
    final critic = _double(json['rating_rt_critic']);
    if (critic != null && critic > 0) {
      out.add(MediaRatingSource(source: 'rottenTomatoesCritic', value: critic > 10 ? critic / 10 : critic));
    }
    final audience = _double(json['rating_rt_audience']);
    if (audience != null && audience > 0) {
      out.add(MediaRatingSource(source: 'rottenTomatoesAudience', value: audience > 10 ? audience / 10 : audience));
    }
    if (out.isEmpty) {
      // Detail responses carry `ratings: [{source, score}]` instead.
      final list = json['ratings'];
      if (list is List) {
        for (final entry in list.whereType<Map>()) {
          final source = (_string(entry['source']) ?? '').toLowerCase();
          final score = _double(entry['score']);
          if (score == null || score <= 0) continue;
          switch (source) {
            case 'imdb':
              out.add(MediaRatingSource(source: 'imdb', value: score > 10 ? score / 10 : score));
            case 'tmdb':
              out.add(MediaRatingSource(source: 'tmdb', value: score > 10 ? score / 10 : score));
            case 'rt_critic' || 'rotten_tomatoes' || 'rottentomatoes':
              out.add(MediaRatingSource(source: 'rottenTomatoesCritic', value: score > 10 ? score / 10 : score));
            case 'rt_audience':
              out.add(MediaRatingSource(source: 'rottenTomatoesAudience', value: score > 10 ? score / 10 : score));
          }
        }
      }
    }
    return out.isEmpty ? null : out;
  }

  static List<MediaRole>? _cast(Object? list, SiloMappingContext ctx) {
    if (list is! List) return null;
    final out = <MediaRole>[];
    for (final entry in list.whereType<Map>()) {
      final name = _string(entry['name']);
      if (name == null) continue;
      out.add(
        MediaRole(
          id: _string(entry['person_id']),
          tag: name,
          role: _string(entry['character']),
          thumbPath: _url(entry['photo_url'], ctx),
        ),
      );
    }
    return out.isEmpty ? null : out;
  }

  static List<String>? _crew(Object? list, bool Function(String job) matches) {
    if (list is! List) return null;
    final out = <String>[
      for (final entry in list.whereType<Map>())
        if (matches((_string(entry['job']) ?? '').toLowerCase())) ?_string(entry['name']),
    ];
    return out.isEmpty ? null : out;
  }

  /// Video height of a Silo resolution label (`1080p`, `4K`, `2160p`, `SD`).
  static int? resolutionHeight(Object? resolution) {
    final text = (_string(resolution) ?? '').toLowerCase();
    if (text.isEmpty) return null;
    if (text == '4k' || text == 'uhd') return 2160;
    if (text == '8k') return 4320;
    if (text == 'sd') return 480;
    if (text == 'hd') return 720;
    return int.tryParse(text.replaceAll(RegExp(r'[^0-9]'), ''));
  }

  static String? _resolutionLabel(Object? resolution) {
    final height = resolutionHeight(resolution);
    if (height == null) return null;
    if (height >= 2000) return '4k';
    if (height < 576) return 'sd';
    return '$height';
  }

  /// The number the playback plan and the subtitle inventory give each
  /// `subtitle_tracks` row (`combined_index`): the external files first, in
  /// list order, then the embedded tracks after them. The row's own `index`
  /// is the stream's place in the container (video and audio included), so
  /// it names another track there.
  static List<int> combinedSubtitleIndexes(List<Map> tracks) {
    var external = 0;
    var embedded = tracks.where((t) => t['external'] == true).length;
    return [for (final track in tracks) track['external'] == true ? external++ : embedded++];
  }

  /// The file's picture, for the HDR / Dolby Vision labels (Silo Android
  /// #1329). The version's own `hdr` flag stands in for a track without one.
  static MediaStream? _videoStream(Map<String, dynamic> version, String fileId) {
    final tracks = version['video_tracks'];
    final track = (tracks is List ? tracks.whereType<Map>().firstOrNull : null) ?? const {};
    final range = [
      track['video_range_type'],
      track['hdr_format'],
      track['dolby_vision'],
    ].whereType<String>().join(' ').toLowerCase();
    final profile = flexibleInt(track['dv_profile']);
    final dolbyVision =
        (profile != null && profile > 0) ||
        track['dolby_vision'] == true ||
        range.contains('dolby') ||
        range.contains('dovi') ||
        range.split(RegExp('[^a-z0-9]+')).contains('dv');
    final hdr =
        dolbyVision ||
        track['hdr'] == true ||
        version['hdr'] == true ||
        range.contains('hdr') ||
        range.contains('hlg') ||
        range.contains('pq');
    if (!hdr) return null;
    return MediaStream(
      id: 'file:$fileId:video:0',
      kind: MediaStreamKind.video,
      index: 0,
      codec: _string(track['codec']) ?? _string(version['codec_video']),
      hdr: hdr,
      dolbyVision: dolbyVision,
      dolbyVisionProfile: profile,
    );
  }

  static List<MediaStream> _streams(Map<String, dynamic> version) {
    final out = <MediaStream>[];
    final fileId = _string(version['file_id']) ?? '';
    if (_videoStream(version, fileId) case final video?) out.add(video);
    final audio = version['audio_tracks'];
    if (audio is List) {
      var position = 0;
      for (final track in audio.whereType<Map>()) {
        final index = position;
        out.add(
          MediaStream(
            id: 'file:$fileId:audio:$index',
            kind: MediaStreamKind.audio,
            index: index,
            codec: _string(track['codec']),
            language: _string(track['language']),
            languageCode: _string(track['language']),
            title: _string(track['title']),
            channels: flexibleInt(track['channels']),
            isDefault: track['default'] == true,
          ),
        );
        position++;
      }
    }
    final subs = version['subtitle_tracks'];
    if (subs is List) {
      final tracks = subs.whereType<Map>().toList();
      final indexes = combinedSubtitleIndexes(tracks);
      for (final (position, track) in tracks.indexed) {
        final index = indexes[position];
        // A track the server cannot show is never offered (Silo Android #776).
        if (SiloSubtitleRules.isUnplayable(track)) continue;
        out.add(
          MediaStream(
            id: 'file:$fileId:subtitle:$index',
            kind: MediaStreamKind.subtitle,
            index: index,
            codec: _string(track['codec']),
            language: _string(track['language']),
            languageCode: _string(track['language']),
            title: _string(track['title']),
            isDefault: track['default'] == true,
            forced: track['forced'] == true,
          ),
        );
      }
    }
    return out;
  }

  /// One playable file (`versions[]` on detail, `files[]` on episode rows).
  static MediaVersion? version(Map<String, dynamic> json) {
    final fileId = _string(json['file_id']);
    if (fileId == null) return null;
    final edition = siloEditionLabel(_string(json['edition_raw']), _string(json['edition_key']));
    return MediaVersion(
      id: fileId,
      height: resolutionHeight(json['resolution']),
      videoResolution: _resolutionLabel(json['resolution']),
      videoCodec: _string(json['codec_video']),
      bitrate: flexibleInt(json['bitrate']),
      container: _string(json['container']),
      name: edition,
      parts: [
        MediaPart(
          id: fileId,
          container: _string(json['container']),
          sizeBytes: flexibleInt(json['file_size']),
          durationMs: _lengthMs(json['duration'] ?? json['duration_seconds']),
          accessible: json['unreadable'] == true ? false : null,
          streams: _streams(json),
        ),
      ],
    );
  }

  static List<MediaVersion>? _versions(Map<String, dynamic> json) {
    final raw = json['versions'] ?? json['files'];
    if (raw is! List) return null;
    return raw.whereType<Map<String, dynamic>>().map(version).nonNulls.toList();
  }

  /// An item's length, as Silo's apps show it (`selectedMediaRuntimeMinutes`):
  /// a measured length when the payload has one, then the first file's
  /// measured `duration`, then the catalog `runtime` (minutes). Zero means
  /// unknown on every field (v2 sends `runtime: 0` and `duration: 0` for a
  /// title or file without one), so null when nothing is positive.
  static int? itemDurationMs(Map<String, dynamic> json) {
    final versions = json['versions'] ?? json['files'];
    final firstVersion = versions is List ? versions.whereType<Map<String, dynamic>>().firstOrNull : null;
    final runtimeMinutes = flexibleInt(json['runtime']);
    return _lengthMs(json['duration_seconds']) ??
        _lengthMs(_map(json['user_data'])?['duration_seconds']) ??
        _lengthMs(_map(json['audiobook'])?['total_duration_seconds']) ??
        _lengthMs(firstVersion?['duration'] ?? firstVersion?['duration_seconds']) ??
        _lengthMs(runtimeMinutes == null ? null : runtimeMinutes * 60);
  }

  /// The resume point of a stored position, as Silo's TV app decides it
  /// (`resumePositionSeconds`): nothing in the first 30 s or the last 5 s.
  /// A played item keeps its position, so a re-watch stopped midway resumes.
  /// Unlike the TV app an unknown duration does not drop the position.
  static int? resumeOffsetMs(double? positionSeconds, int? durationMs) {
    if (positionSeconds == null || positionSeconds <= 30) return null;
    final positionMs = (positionSeconds * 1000).round();
    if (durationMs != null && durationMs > 0 && positionMs >= durationMs - 5000) return null;
    return positionMs;
  }

  /// The `episode_labels` value of a series whose episodes are labeled by
  /// air date (Silo Android #1035): Sportarr numbers a league's events
  /// `S<year>E<n>`, so a game would read "S2026E296".
  static const episodeLabelsAirDate = 'air_date';

  /// The air date that labels an episode in place of its code: the payload's
  /// `air_date` as `YYYY-MM-DD` when its series is marked `episode_labels:
  /// air_date` (cards, item detail and `/watch` carry both), else null. An
  /// undated episode, or a date the month doesn't have (2026-02-30), keeps
  /// its numbers, as in Silo's apps (`EpisodeLabel.airDate`).
  static String? episodeAirDateLabel(Map<String, dynamic>? json) {
    if (json == null || _string(json['episode_labels']) != episodeLabelsAirDate) return null;
    return calendarDate(json['air_date']);
  }

  /// [value] (`YYYY-MM-DD`, or a timestamp's date part) as a valid
  /// `YYYY-MM-DD` calendar date, else null.
  static String? calendarDate(Object? value) {
    final raw = _string(value)?.trim();
    if (raw == null) return null;
    final parts = raw.split('T').first.split(' ').first.split('-');
    if (parts.length != 3) return null;
    final year = int.tryParse(parts[0]);
    final month = int.tryParse(parts[1]);
    final day = int.tryParse(parts[2]);
    if (year == null || month == null || day == null) return null;
    if (year < 1 || year > 9999 || month < 1 || month > 12 || day < 1) return null;
    // Day 0 of the next month is this month's last day.
    if (day > DateTime.utc(year, month + 1, 0).day) return null;
    String pad(int n, int width) => n.toString().padLeft(width, '0');
    return '${pad(year, 4)}-${pad(month, 2)}-${pad(day, 2)}';
  }

  /// Map a Silo card or detail object. Returns `null` for rows without an
  /// id or of a type Plezy cannot show (music, podcasts and reading media).
  /// An audiobook maps to a [MediaKind.album] whose `raw['type']` is
  /// `audiobook` ([isAudiobook]).
  static MediaItem? item(Map<String, dynamic> json, SiloMappingContext ctx, {String? libraryId, String? libraryTitle}) {
    // A box set card (Silo Android #646). Library browse no longer asks for
    // them (`group=box_set`, dropped in #796), but a list may still carry one.
    if (_string(json['type']) == boxSetType) {
      final boxSetJson = _map(json['box_set']);
      return boxSetJson == null ? null : boxSet(boxSetJson, ctx, libraryTitle: libraryTitle);
    }
    final id = _string(json['content_id']) ?? _string(json['id']);
    if (id == null) return null;
    final kind = itemKind(_string(json['type']) ?? (json.containsKey('episode_number') ? 'episode' : null));
    if (kind == MediaKind.unknown) return null;

    final userState = _map(json['user_state']);
    final userData = _map(json['user_data']);
    final played = userState?['played'] == true || userData?['played'] == true;
    final positionSeconds = _double(json['position_seconds']) ?? _double(userData?['position_seconds']);
    final durationMs = itemDurationMs(json);

    final seasonNumber = flexibleInt(json['season_number']);
    final episodeNumber = flexibleInt(json['episode_number']);
    final seriesId = _string(json['series_id']);
    final seriesTitle = _string(json['series_title']);
    final poster = _url(json['poster_url'], ctx);
    final still = _url(json['still_url'], ctx);
    final backdrop = _url(json['backdrop_url'], ctx);
    final logo = _url(json['logo_url'], ctx);
    // Servers with `episode_parent_artwork` put the series' and season's own
    // artwork on episode cards and details. It is never an episode still, so
    // heroes and spoiler-protected surfaces can show it; older servers omit
    // these fields and keep `poster_url`/`backdrop_url`.
    final seriesPoster = _url(json['series_poster_url'], ctx);
    final seriesBackdrop = _url(json['series_backdrop_url'], ctx);
    final seasonPoster = _url(json['season_poster_url'], ctx);

    // `user_data` is Silo's watch rollup. On a season or series its
    // `watched_count` / `unplayed_count` count episodes; a series detail has
    // no `episode_count`, so the two together give the total. On a movie or
    // episode the server always sends `watched_count: 0` (it is not a play
    // count), so only `played` says whether a leaf is watched.
    final isContainer = kind == MediaKind.show || kind == MediaKind.season;
    final watchedLeaves = isContainer ? flexibleInt(userData?['watched_count']) : null;
    final unplayed = isContainer ? flexibleInt(userData?['unplayed_count']) : null;
    final episodeCount =
        flexibleInt(json['episode_count']) ??
        (watchedLeaves != null && unplayed != null ? watchedLeaves + unplayed : null);
    final int? viewedLeaf;
    if (!isContainer || episodeCount == null) {
      viewedLeaf = null;
    } else if (unplayed != null) {
      viewedLeaf = (episodeCount - unplayed).clamp(0, episodeCount);
    } else if (watchedLeaves != null) {
      viewedLeaf = watchedLeaves.clamp(0, episodeCount);
    } else {
      viewedLeaf = played ? episodeCount : null;
    }

    String? title = _string(json['title']);
    String? parentId;
    String? parentTitle;
    int? parentIndex;
    int? index;
    String? grandparentId;
    String? grandparentTitle;
    String? thumbPath = poster;
    String? parentThumbPath;
    String? grandparentThumbPath;
    String? grandparentArtPath;
    List<String>? grandparentBackdropPaths;

    switch (kind) {
      case MediaKind.episode:
        title = _string(json['episode_title']) ?? title;
        index = episodeNumber;
        parentIndex = seasonNumber;
        grandparentId = seriesId;
        grandparentTitle = seriesTitle;
        if (seriesId != null && seasonNumber != null) {
          parentId = _string(json['season_id']) ?? syntheticSeasonId(seriesId, seasonNumber);
        }
        parentTitle = seasonNumber == null ? null : seasonLabel(seasonNumber);
        thumbPath = still ?? poster;
        grandparentThumbPath = seriesPoster ?? poster;
        parentThumbPath = seasonPoster ?? seriesPoster ?? poster;
        grandparentArtPath = seriesBackdrop ?? backdrop;
        if (seriesBackdrop != null) grandparentBackdropPaths = [seriesBackdrop];
      case MediaKind.season:
        index = seasonNumber;
        parentId = seriesId;
        parentTitle = seriesTitle;
        parentThumbPath = poster;
        // "Season N" in the app's language, whatever title the metadata provider gave the season
        // (Silo Android #1242, silo-roku #174); a flagged specials season is "Specials".
        if (json['is_specials'] == true) {
          title = t.common.specials;
        } else if (seasonNumber != null) {
          title = seasonLabel(seasonNumber);
        }
      case MediaKind.album:
        // An audiobook: its authors stand where an album's artist does
        // (card subtitles, `albumArtistTitle`).
        final book = _map(json['audiobook']);
        final authors = SiloAudiobookPeople.names(book?['authors'] ?? json['authors']);
        if (authors.isNotEmpty) parentTitle = authors.join(', ');
        // Without the series locator the server baked in (Silo Android #975).
        // Cards carry no series, so they lose only a trailing "(N of M)";
        // a detail also loses a leading "<Series> N -".
        final series = _map(book?['series']);
        if (title != null) title = SiloAudiobookTitle.clean(title, _string(series?['name']));
      default:
        break;
    }

    final genres = _strings(json['genres']);
    final studios = _strings(json['studios']) ?? _strings(json['networks']);
    final ratings = _ratings(json);

    return MediaItem.silo(
      id: id,
      kind: kind,
      title: title,
      titleSort: _string(json['sort_title']),
      summary: _string(json['overview']),
      tagline: _string(json['tagline']),
      originalTitle: _string(json['original_title']),
      studio: studios?.first,
      year: flexibleInt(json['year']),
      // Silo's apps date an episode by `air_date`, then `release_date`.
      originallyAvailableAt: kind == MediaKind.episode
          ? _string(json['air_date']) ?? _string(json['release_date'])
          : _string(json['release_date']) ?? _string(json['first_air_date']) ?? _string(json['air_date']),
      contentRating: _string(json['content_rating']),
      parentId: parentId,
      parentTitle: parentTitle,
      parentThumbPath: parentThumbPath,
      parentIndex: parentIndex,
      index: index,
      grandparentId: grandparentId,
      grandparentTitle: grandparentTitle,
      grandparentThumbPath: grandparentThumbPath,
      grandparentArtPath: grandparentArtPath,
      grandparentBackdropPaths: grandparentBackdropPaths,
      thumbPath: thumbPath,
      artPath: backdrop,
      backdropPaths: backdrop == null ? null : [backdrop],
      clearLogoPath: logo,
      durationMs: durationMs,
      viewOffsetMs: resumeOffsetMs(positionSeconds, durationMs),
      viewCount: played ? 1 : 0,
      lastViewedAt: _epochSeconds(json['progress_updated_at']) ?? _epochSeconds(userData?['last_played_at']),
      leafCount: kind == MediaKind.show || kind == MediaKind.season ? episodeCount : null,
      viewedLeafCount: viewedLeaf,
      childCount: flexibleInt(json['season_count']),
      addedAt: _epochSeconds(json['added_at']),
      rating: ratings?.first.value,
      userRating: _double(json['user_rating']) == null ? null : _double(json['user_rating'])! * 2,
      ratings: ratings,
      isFavorite: userState?['is_favorite'] == true,
      genres: genres,
      directors: _crew(json['crew'], (job) => job == 'director'),
      writers: _crew(json['crew'], (job) => job == 'writer' || job == 'screenplay'),
      producers: _crew(json['crew'], (job) => job == 'producer'),
      countries: _strings(json['countries']),
      roles: _cast(json['cast'], ctx),
      mediaVersions: _versions(json),
      libraryId: libraryId ?? _string(json['library_id']),
      libraryTitle: libraryTitle,
      serverId: ctx.serverId,
      serverName: ctx.serverName,
      airDateLabel: kind == MediaKind.episode ? episodeAirDateLabel(json) : null,
      raw: json,
    );
  }

  /// Whether [item] is a Silo audiobook (opens Silo's audiobook screen).
  static bool isAudiobook(MediaItem item) =>
      item.backend == MediaBackend.silo && item.kind == MediaKind.album && isSiloAudiobookType(item.raw?['type']);

  /// Whether every one of [items] is a Silo audiobook, so a grid or row of
  /// them squares every card (Silo Android #974 `areAllAudiobooks`). False
  /// when empty.
  static bool areAllAudiobooks(Iterable<MediaItem?> items) {
    var any = false;
    for (final item in items) {
      if (item == null) continue;
      if (!isAudiobook(item)) return false;
      any = true;
    }
    return any;
  }

  /// Whether [library] is a Silo audiobook library: its browse grid, list and
  /// loading placeholders are square, like the covers (Silo Android #974).
  static bool isAudiobookLibrary(MediaLibrary library) =>
      library.backend == MediaBackend.silo && library.kind == MediaKind.album;

  static List<MediaItem> items(
    Iterable<Object?> list,
    SiloMappingContext ctx, {
    String? libraryId,
    String? libraryTitle,
  }) => list
      .whereType<Map<String, dynamic>>()
      .map((json) => item(json, ctx, libraryId: libraryId, libraryTitle: libraryTitle))
      .nonNulls
      .toList();

  // ---------------------------------------------------------------------------
  // Movie box sets (Silo Android #646)
  // ---------------------------------------------------------------------------

  /// `type` of a box set card in a `group=box_set` browse, and that `group`.
  static const boxSetType = 'box_set';

  /// Prefix of the ids Plezy gives box sets:
  /// `silo-boxset:<library id>:<box set id>`. A box set (a TMDB collection) is library-scoped, and search can
  /// return one collection from two libraries, so the id names both.
  static const boxSetPrefix = 'silo-boxset:';

  static String boxSetId(String libraryId, String boxSetId) => '$boxSetPrefix$libraryId:$boxSetId';

  /// Parse a [boxSetId]; `null` for any other id.
  static ({String libraryId, String boxSetId})? parseBoxSetId(String id) {
    if (!id.startsWith(boxSetPrefix)) return null;
    final rest = id.substring(boxSetPrefix.length);
    final colon = rest.indexOf(':');
    if (colon <= 0 || colon == rest.length - 1) return null;
    return (libraryId: rest.substring(0, colon), boxSetId: rest.substring(colon + 1));
  }

  static bool isBoxSet(MediaItem item) => item.backend == MediaBackend.silo && item.id.startsWith(boxSetPrefix);

  /// A box set (`box_set` of a browse card, a box set search row, or the box
  /// set read itself) as a collection, so the library grid, search and the
  /// collection screen show it. `movie_count` / `played_count` become the
  /// leaf counts, which give the card its watched share.
  static MediaItem? boxSet(Map<String, dynamic> json, SiloMappingContext ctx, {String? libraryTitle}) {
    final id = _string(json['id']);
    final libraryId = _string(json['library_id']);
    if (id == null || libraryId == null) return null;
    final movies = flexibleInt(json['movie_count']);
    final played = flexibleInt(json['played_count']);
    final backdrop = _url(json['backdrop_url'], ctx);
    return MediaItem.silo(
      id: boxSetId(libraryId, id),
      kind: MediaKind.collection,
      title: _string(json['title']),
      summary: _string(json['overview']),
      year: flexibleInt(json['first_year']),
      thumbPath: _url(json['poster_url'], ctx),
      artPath: backdrop,
      backdropPaths: backdrop == null ? null : [backdrop],
      leafCount: movies,
      childCount: movies,
      viewedLeafCount: movies == null || played == null ? null : played.clamp(0, movies),
      libraryId: libraryId,
      libraryTitle: libraryTitle,
      serverId: ctx.serverId,
      serverName: ctx.serverName,
      raw: json,
    );
  }

  /// The movie a box set's Play starts, as Silo's `boxSetNextMovie` picks
  /// it: the first in release order the profile has not watched (one in
  /// progress counts as not watched), else the first.
  static int boxSetStartIndex(List<MediaItem> movies) {
    final next = movies.indexWhere((movie) => !movie.isWatched);
    return next < 0 ? 0 : next;
  }

  // ---------------------------------------------------------------------------
  // Extras and remote trailers (item detail `extras[]` / `videos[]`)
  // ---------------------------------------------------------------------------

  /// Raw key that marks a [MediaItem] mapped from an item's `extras[]`.
  static const extraMarkerKey = 'plezy_silo_extra';

  /// Whether [item] is a local extra mapped by [extras].
  static bool isExtra(MediaItem item) => item.backend == MediaBackend.silo && item.raw?[extraMarkerKey] == true;

  /// The file an extra plays: Silo's apps start an extra's playback with
  /// its `content_id` and this `file_id`.
  static String? extraFileId(MediaItem item) => isExtra(item) ? _string(item.raw?['file_id']) : null;

  /// The extra's `kind` (`trailer`, `featurette`, …); null for other items.
  static String? extraKind(MediaItem item) => isExtra(item) ? _string(item.raw?['kind']) : null;

  /// Local extras files of an item detail, in server order, as playable
  /// clips. Rows without a `content_id` are skipped; a repeated id keeps
  /// its first row.
  static List<MediaItem> extras(Map<String, dynamic>? detail, SiloMappingContext ctx) {
    final list = detail?['extras'];
    if (list is! List) return const [];
    final seen = <String>{};
    final out = <MediaItem>[];
    for (final json in list.whereType<Map<String, dynamic>>()) {
      final id = _string(json['content_id']);
      if (id == null || !seen.add(id)) continue;
      final kind = _string(json['kind']) ?? 'extra';
      out.add(
        MediaItem.silo(
          id: id,
          kind: MediaKind.clip,
          title: _string(json['title']) ?? extraKindLabel(kind),
          thumbPath: _url(json['still_url'], ctx),
          durationMs: _lengthMs(json['duration_seconds']),
          serverId: ctx.serverId,
          serverName: ctx.serverName,
          raw: {...json, extraMarkerKey: true},
        ),
      );
    }
    return out;
  }

  /// Remote videos of an item detail that Plezy can open: YouTube only (the
  /// one site Silo's apps open), with a non-blank key, de-duplicated, in
  /// server order.
  static List<RemoteTrailer> remoteTrailers(Map<String, dynamic>? detail) {
    final list = detail?['videos'];
    if (list is! List) return const [];
    final seen = <String>{};
    final out = <RemoteTrailer>[];
    for (final json in list.whereType<Map<String, dynamic>>()) {
      final site = _string(json['site']);
      final key = _string(json['site_key']);
      if (site == null || key == null || site.toLowerCase() != 'youtube') continue;
      if (!seen.add(key)) continue;
      out.add(
        RemoteTrailer(
          site: site,
          key: key,
          kind: _string(json['kind']) ?? 'trailer',
          name: _string(json['name']),
          isOfficial: json['is_official'] == true,
          language: _string(json['language']),
        ),
      );
    }
    return out;
  }

  /// Chapters of a detail or watch version, in milliseconds.
  static List<MediaChapter> chapters(Object? list, SiloMappingContext ctx) {
    if (list is! List) return [];
    final out = <MediaChapter>[];
    var position = 0;
    for (final entry in list.whereType<Map>()) {
      final start = _secondsToMs(entry['start_seconds']);
      out.add(
        MediaChapter(
          id: flexibleInt(entry['index']) ?? position,
          index: flexibleInt(entry['index']) ?? position,
          startTimeOffset: start,
          endTimeOffset: _secondsToMs(entry['end_seconds']),
          title: _string(entry['title']),
          thumb: _url(entry['thumbnail_url'], ctx),
        ),
      );
      position++;
    }
    return out;
  }

  /// The marker kinds Silo sends (`marker_segments[].kind`).
  static const _markerKinds = {'intro', 'credits', 'recap', 'preview'};

  /// Skip markers from a watch-detail version's `marker_segments`, falling
  /// back to the item-level `intro`/`credits`/`recap` objects (`{start,end}`
  /// on catalog detail, `{start_seconds,end_seconds}` on watch detail).
  ///
  /// `marker_segments` lists every occurrence of a kind (two credits ranges
  /// around a mid-credits scene, Silo Android #694); the singular fields
  /// hold only the first. Each occurrence becomes its own marker, so the
  /// skip button shows in each range and seeks to that range's end, and only
  /// a credits range that reaches the end of the file offers the next
  /// episode. Markers come back in source-time order (start, then end), as
  /// Silo's `MarkerTimeline` orders them; unknown kinds and empty or
  /// negative ranges are dropped.
  static List<MediaMarker> markers(Map<String, dynamic>? item, Map<String, dynamic>? version) {
    final regions = <({String kind, int start, int end})>[];
    void add(String? kind, Object? start, Object? end) {
      final startMs = _secondsToMs(start);
      final endMs = _secondsToMs(end);
      if (kind == null || !_markerKinds.contains(kind) || startMs == null || endMs == null || endMs <= startMs) return;
      regions.add((kind: kind, start: startMs, end: endMs));
    }

    final segments = version?['marker_segments'];
    if (segments is List && segments.isNotEmpty) {
      for (final segment in segments.whereType<Map>()) {
        add(_string(segment['kind'])?.toLowerCase(), segment['start_seconds'], segment['end_seconds']);
      }
    } else {
      for (final source in [version, item].nonNulls) {
        for (final kind in _markerKinds) {
          final marker = source[kind];
          if (marker is Map) {
            add(kind, marker['start_seconds'] ?? marker['start'], marker['end_seconds'] ?? marker['end']);
          }
        }
        if (regions.isNotEmpty) break;
      }
    }
    regions.sort((a, b) => a.start != b.start ? a.start.compareTo(b.start) : a.end.compareTo(b.end));
    return [
      for (var i = 0; i < regions.length; i++)
        MediaMarker(id: i, type: regions[i].kind, startTimeOffset: regions[i].start, endTimeOffset: regions[i].end),
    ];
  }

  // ---------------------------------------------------------------------------
  // Watch detail (`GET /api/v2/watch/{id}`)
  // ---------------------------------------------------------------------------

  static List<Map<String, dynamic>> watchVersions(Map<String, dynamic>? watch) {
    final list = watch?['versions'];
    return list is List ? list.whereType<Map<String, dynamic>>().toList() : const [];
  }

  /// The caller's version (by file id, signature, then index), else the
  /// last one played, else the first.
  static int selectVersionIndex(
    List<Map<String, dynamic>> versions,
    Map<String, dynamic>? watch, {
    int? requestedIndex,
    String? requestedFileId,
    String? preferredSignature,
  }) {
    if (versions.isEmpty) return -1;
    if (requestedFileId != null) {
      final byId = versions.indexWhere((v) => v['file_id']?.toString() == requestedFileId);
      if (byId >= 0) return byId;
    }
    if (preferredSignature != null) {
      final mapped = versions.map(version).toList();
      for (var i = 0; i < mapped.length; i++) {
        if (mapped[i]?.signature == preferredSignature) return i;
      }
    }
    if (requestedIndex != null && requestedIndex >= 0 && requestedIndex < versions.length) return requestedIndex;
    final userData = watch?['user_data'];
    final last = userData is Map ? userData['last_file_id']?.toString() : null;
    if (last != null) {
      final byLast = versions.indexWhere((v) => v['file_id']?.toString() == last);
      if (byLast >= 0) return byLast;
    }
    return 0;
  }

  /// Audio/subtitle track ids are Silo's per-type index + 1, so no track has
  /// id 0.
  static int trackId(int index) => index + 1;

  static MediaSourceInfo sourceInfo(
    Map<String, dynamic> version, {
    required String videoUrl,
    required int mediaIndex,
    required SiloMappingContext ctx,
    int? selectedAudioIndex,
    Set<int> sidecarSubtitleIndexes = const {},
    Set<int> unplayableSubtitleIndexes = const {},
    List<MediaSubtitleTrack> extraSubtitleTracks = const [],
  }) {
    final audio = <MediaAudioTrack>[];
    final rawAudio = version['audio_tracks'];
    if (rawAudio is List) {
      var position = 0;
      for (final track in rawAudio.whereType<Map>()) {
        // The plan counts audio by place in the list; `index` is the container's.
        final index = position;
        final isDefault = track['default'] == true;
        audio.add(
          MediaAudioTrack(
            id: trackId(index),
            index: index,
            codec: track['codec']?.toString(),
            language: track['language']?.toString(),
            languageCode: track['language']?.toString(),
            title: track['title']?.toString(),
            channels: (track['channels'] as num?)?.toInt(),
            selected: selectedAudioIndex == null ? isDefault : selectedAudioIndex == index,
            isDefault: isDefault,
          ),
        );
        position++;
      }
    }
    final subs = <MediaSubtitleTrack>[];
    final rawSubs = version['subtitle_tracks'];
    if (rawSubs is List) {
      final tracks = rawSubs.whereType<Map>().toList();
      final indexes = combinedSubtitleIndexes(tracks);
      for (final (position, track) in tracks.indexed) {
        final index = indexes[position];
        // Silo Android #776: a track no route can show (the playback
        // inventory's `unplayable`, or an embedded track without a codec) is
        // left out, so no picker offers it and automatic selection never
        // lands on it. The player's list has no disabled rows; the other
        // rows keep their ids (index + 1), so nothing shifts.
        if (unplayableSubtitleIndexes.contains(index) || SiloSubtitleRules.isUnplayable(track)) continue;
        subs.add(
          MediaSubtitleTrack(
            id: trackId(index),
            index: index,
            codec: track['codec']?.toString(),
            language: track['language']?.toString(),
            languageCode: track['language']?.toString(),
            title: track['title']?.toString(),
            selected: false,
            forced: track['forced'] == true,
            hearingImpaired: track['hearing_impaired'] == true,
            external: track['external'] == true,
            usesExternalDelivery: sidecarSubtitleIndexes.contains(index),
          ),
        );
      }
    }
    // Subtitles stored on the server for this file (provider downloads, AI
    // results) come from the playback inventory, after the file's own.
    subs.addAll(extraSubtitleTracks);
    final defaultAudio = audio.where((a) => a.isDefault).firstOrNull;
    return MediaSourceInfo(
      videoUrl: videoUrl,
      audioTracks: audio,
      subtitleTracks: subs,
      chapters: MediaChapter.backfillEndOffsets(
        chapters(version['chapters'], ctx),
        runtimeMs: _lengthMs(version['duration'] ?? version['duration_seconds']),
      ),
      mediaSourceId: version['file_id']?.toString(),
      mediaIndex: mediaIndex,
      defaultAudioStreamIndex: defaultAudio?.id,
    );
  }

  /// Chapters and skip markers of the version [selectVersionIndex] picks
  /// from a watch-detail payload: [fileId] (the file being played) when set.
  static PlaybackExtras playbackExtras(
    Map<String, dynamic>? watch,
    SiloMappingContext ctx, {
    required ChapterMarkerClassifier classifier,
    String? fileId,
    String? introPattern,
    String? creditsPattern,
    bool forceChapterFallback = false,
  }) {
    final versions = watchVersions(watch);
    final selected = versions.isEmpty ? null : versions[selectVersionIndex(versions, watch, requestedFileId: fileId)];
    final chapterList = selected == null ? <MediaChapter>[] : chapters(selected['chapters'], ctx);
    return PlaybackExtras.withChapterFallback(
      chapters: MediaChapter.backfillEndOffsets(chapterList),
      markers: markers(watch, selected),
      introPatternStr: introPattern,
      creditsPatternStr: creditsPattern,
      forceChapterFallback: forceChapterFallback,
      classifier: classifier,
    );
  }
}
