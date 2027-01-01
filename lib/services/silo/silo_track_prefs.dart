import '../../utils/language_codes.dart';
import '../../utils/track_label_builder.dart';
import 'silo_subtitles.dart';

/// Audio and subtitle choices Silo remembers for a whole series (Silo Android
/// #680: `SeriesAudioChoice.kt`, `SeriesSubtitleChoice.kt`,
/// `AutoSubtitleResolver.kt`; Siku's `SeriesChoice.brs`):
///
/// * `PUT /api/v2/audio-prefs/{series_id}`
///   `{audio_track_index, audio_language?, track_signature?}`
/// * `PUT /api/v2/subtitle-prefs/{series_id}`
///   `{subtitle_language, subtitle_track_index, subtitle_mode, track_signature?}`
///
/// The server folds the choice into every later watch detail: the version's
/// `effective_audio_track_index` and the detail's `effective_subtitle_language`
/// / `_mode` / `_track_signature` / `effective_show_forced_subtitles` (which
/// also carry the profile's defaults when the series has no choice).
///
/// Plezilo applies them to Silo **movies and episodes** (not extras), as Silo's
/// apps do. A choice is kept under the episode's series, or under the movie
/// itself (the same routes, with the movie's content id: Silo Android's
/// `seriesTrackChoiceKey`, Silo's Roku app 3ae62aa `playback.trackPrefs.key`).
/// Plezilo writes only a viewer's own pick in the player, once the playback
/// plays it.
class SiloTrackPrefs {
  const SiloTrackPrefs._();

  /// The key a watch detail's choices are remembered under: an episode's
  /// series, else the item's own `content_id` (a movie, or an episode the
  /// server names no series for). Null for anything else (extras) and when
  /// neither is known.
  static String? seriesKey(Map<String, dynamic>? watch) {
    if (watch == null) return null;
    final type = watch['type']?.toString().toLowerCase();
    if (type != null && type != 'episode' && type != 'movie') return null;
    final series = type == 'movie' ? '' : (watch['series_id']?.toString().trim() ?? '');
    if (series.isNotEmpty) return series;
    final content = watch['content_id']?.toString().trim() ?? '';
    return content.isEmpty ? null : content;
  }

  static String audioPath(String seriesKey) => '/api/v2/audio-prefs/${Uri.encodeComponent(seriesKey)}';
  static String subtitlePath(String seriesKey) => '/api/v2/subtitle-prefs/${Uri.encodeComponent(seriesKey)}';

  // ---------------------------------------------------------------------------
  // Bodies
  // ---------------------------------------------------------------------------

  static final _serverLanguage = RegExp(r'^[A-Za-z]{2,3}(?:[-_][0-9A-Za-z]{1,8})*$');

  /// A track language as `audio_language` / `subtitle_language` accept it: a
  /// BCP 47 tag or ISO 639 code as recorded, an English language name older
  /// files carry ("English") as its code, and null for unknown (`und`) or
  /// anything else, which the server would refuse with a 422.
  static String? serverLanguageTag(Object? language) {
    final value = language?.toString().trim() ?? '';
    if (value.isEmpty || value.toLowerCase() == 'und') return null;
    if (_serverLanguage.hasMatch(value)) return value;
    final lower = value.toLowerCase();
    for (final entry in LanguageCodes.getAllLanguages()) {
      if (entry.name.toLowerCase() == lower) return entry.code;
    }
    return null;
  }

  static String? _clean(Object? value) {
    final text = value?.toString().trim() ?? '';
    return text.isEmpty ? null : text;
  }

  /// The body for the audio track at [ordinal] of a version's
  /// `audio_tracks` ([track] is that raw row). The signature is built from
  /// the catalog row because the server matches title, embedded title, codec
  /// and layout exactly; `default` is not part of the match and not sent.
  static Map<String, Object?> audioBody(Map<dynamic, dynamic> track, int ordinal) {
    final signature = <String, Object?>{
      'language': ?_clean(track['language']),
      'title': ?_clean(track['title']),
      'embedded_title': ?_clean(track['embedded_title']),
      'codec': ?_clean(track['codec']),
      'layout': ?_clean(track['layout'] ?? track['channel_layout']),
      if ((track['channels'] as num?)?.toInt() case final channels? when channels > 0) 'channels': channels,
    };
    return {
      'audio_track_index': ordinal < -1 ? -1 : ordinal,
      'audio_language': ?serverLanguageTag(track['language']),
      if (signature.isNotEmpty) 'track_signature': signature,
    };
  }

  /// Subtitles off for the series (the web and Apple spelling).
  /// `show_forced_subtitles` is never sent: it would pin the profile's forced
  /// toggle on this series.
  static Map<String, Object?> subtitleOffBody() => {
    'subtitle_language': '',
    'subtitle_track_index': -1,
    'subtitle_mode': 'off',
  };

  /// The body for one row of the session's subtitle inventory (the player's
  /// view of the track: its `combined_index`, `source`, `label`, flags).
  static Map<String, Object?> subtitleBody(Map<dynamic, dynamic> row) {
    final candidate = SiloSubtitleCandidate.fromInventory(row, id: 0);
    final index = (row['combined_index'] as num?)?.toInt() ?? -1;
    return {
      'subtitle_language': serverLanguageTag(row['language']) ?? '',
      'subtitle_track_index': index < -1 ? -1 : index,
      'subtitle_mode': 'always',
      'track_signature': {
        'source': ?candidate.source,
        'language': ?_clean(row['language']),
        'codec': ?_clean(row['codec']),
        'label': ?_clean(row['label']),
        'forced': candidate.forced,
        'hearing_impaired': candidate.hearingImpaired,
      },
    };
  }

  // ---------------------------------------------------------------------------
  // Languages
  // ---------------------------------------------------------------------------

  /// The key two languages compare by: the primary subtag folded to ISO
  /// 639-1 (`eng` = `en`), null for none or `und`.
  static String? languageKey(Object? code) {
    final value = code?.toString().trim().toLowerCase().replaceAll('_', '-') ?? '';
    if (value.isEmpty) return null;
    final primary = value.split('-').first;
    if (primary.isEmpty || primary == 'und') return null;
    return LanguageCodes.getIso6391Code(primary) ?? primary;
  }

  /// The server's `langMatchRank`: 0 the same tag, 1 a bare tag of the same
  /// language, 2 another regional variant, -1 another (or unknown) language.
  static int _audioLanguageRank(Object? candidate, Object? preferred) {
    final a = _comparableTag(candidate);
    final b = _comparableTag(preferred);
    if (a == null || b == null) return -1;
    if (a == b) return 0;
    if (a.split('-').first != b.split('-').first) return -1;
    return a.contains('-') ? 2 : 1;
  }

  static String? _comparableTag(Object? value) {
    final tag = value?.toString().trim().toLowerCase().replaceAll('_', '-') ?? '';
    if (tag.isEmpty) return null;
    final dash = tag.indexOf('-');
    final primary = languageKey(dash < 0 ? tag : tag.substring(0, dash));
    if (primary == null) return null;
    return dash < 0 ? primary : '$primary${tag.substring(dash)}';
  }

  static const _chineseScripts = {
    'hans': 'hans',
    'cn': 'hans',
    'sg': 'hans',
    'hant': 'hant',
    'tw': 'hant',
    'hk': 'hant',
    'mo': 'hant',
  };

  /// Whether two tags name the same regional or written variant, however they
  /// are spelled (`pt-BR` = `por_br`). A Chinese region counts as the script
  /// it writes: files say `zh-TW` where a setting says `zh-Hant`.
  static bool sameLanguageVariant(Object? a, Object? b) {
    String? variant(Object? value) {
      final tag = _comparableTag(value);
      if (tag == null || !tag.startsWith('zh-')) return tag;
      final script = tag.split('-').skip(1).map((part) => _chineseScripts[part]).nonNulls.firstOrNull;
      return script == null ? tag : 'zh-$script';
    }

    final first = variant(a);
    return first != null && first == variant(b);
  }

  static bool _sameText(Object? a, Object? b) =>
      (a?.toString().trim().toLowerCase() ?? '') == (b?.toString().trim().toLowerCase() ?? '');

  // ---------------------------------------------------------------------------
  // Audio at start
  // ---------------------------------------------------------------------------

  /// The version's `effective_audio_track_index` when it names one of its
  /// tracks, else null.
  static int? effectiveAudioOrdinal(Map<String, dynamic> version) {
    final tracks = version['audio_tracks'];
    final index = (version['effective_audio_track_index'] as num?)?.toInt();
    if (tracks is! List || index == null || index < 0 || index >= tracks.length) return null;
    return index;
  }

  /// Whether [track] is the very track [signature] describes, by the server's
  /// rule: a compatible language, the same title, embedded title, codec and
  /// layout ignoring case, and the same channel count. An untagged track is
  /// recognised only by an untagged signature whose other fields carry
  /// something.
  static bool audioMatchesSignature(Map<dynamic, dynamic> track, Map<dynamic, dynamic> signature) {
    final meaningful = signature.entries.where((e) => e.key != 'default' && _clean(e.value) != null).toList();
    if (meaningful.isEmpty) return false;
    final trackLanguage = languageKey(track['language']);
    if (trackLanguage != languageKey(signature['language'])) return false;
    if (trackLanguage == null && !meaningful.any((e) => e.key != 'language')) return false;
    return _sameText(track['title'], signature['title']) &&
        _sameText(track['embedded_title'], signature['embedded_title']) &&
        _sameText(track['codec'], signature['codec']) &&
        _sameText(track['layout'] ?? track['channel_layout'], signature['layout']) &&
        ((track['channels'] as num?)?.toInt() ?? 0) == ((signature['channels'] as num?)?.toInt() ?? 0);
  }

  /// The position in [tracks] an audio [body] (not yet on the server) plays:
  /// the track its signature describes, else the remembered position while
  /// it still holds the language, else the closest track in that language.
  /// Null when none applies (`SeriesAudioChoice.resolveOn`, simplified: every
  /// track counts as decodable).
  static int? resolveAudioBody(Map<String, Object?> body, List<dynamic> tracks) {
    final rows = tracks.map((t) => t is Map ? t : const {}).toList();
    if (rows.isEmpty) return null;
    final signature = body['track_signature'];
    if (signature is Map) {
      int? best;
      var bestRank = 1 << 30;
      for (var i = 0; i < rows.length; i++) {
        if (!audioMatchesSignature(rows[i], signature)) continue;
        var rank = _audioLanguageRank(rows[i]['language'], signature['language']);
        if (rank < 0) rank = 99;
        if (rank < bestRank) {
          best = i;
          bestRank = rank;
        }
      }
      if (best != null) return best;
    }
    final language = body['audio_language'];
    if (language == null) return null;
    final index = (body['audio_track_index'] as num?)?.toInt() ?? -1;
    if (index >= 0 && index < rows.length && _audioLanguageRank(rows[index]['language'], language) >= 0) {
      return index;
    }
    int? best;
    var bestRank = 1 << 30;
    for (var i = 0; i < rows.length; i++) {
      final rank = _audioLanguageRank(rows[i]['language'], language);
      if (rank >= 0 && rank < bestRank) {
        best = i;
        bestRank = rank;
      }
    }
    return best;
  }

  // ---------------------------------------------------------------------------
  // Subtitles at start
  // ---------------------------------------------------------------------------

  /// The effective subtitle fields of [watch] with a not-yet-landed [pending]
  /// body laid over them (`EffectiveSubtitleFields.withPending`): a track
  /// becomes its language, mode `always` and signature; Off becomes mode
  /// `off` with no signature.
  static SiloSubtitleStartPrefs subtitlePrefs(Map<String, dynamic>? watch, {Map<String, Object?>? pending}) {
    final forced = watch?['effective_show_forced_subtitles'];
    var language = watch?['effective_subtitle_language']?.toString();
    var mode = watch?['effective_subtitle_mode']?.toString();
    final rawSignature = watch?['effective_subtitle_track_signature'];
    Map<dynamic, dynamic>? signature = rawSignature is Map ? rawSignature : null;
    if (pending != null) {
      if (pending['subtitle_mode'] == 'off') {
        mode = 'off';
        signature = null;
      } else {
        final pendingLanguage = pending['subtitle_language']?.toString() ?? '';
        if (pendingLanguage.isNotEmpty) language = pendingLanguage;
        mode = pending['subtitle_mode']?.toString();
        final pendingSignature = pending['track_signature'];
        signature = pendingSignature is Map ? pendingSignature : null;
      }
    }
    return SiloSubtitleStartPrefs(
      language: language,
      fallbackLanguage: watch?['effective_subtitle_fallback_language']?.toString(),
      mode: mode,
      showForced: forced == true,
      signature: signature,
    );
  }

  /// The subtitle a Silo episode starts with: a port of Silo's
  /// `resolveAutoSubtitle` over the tracks this playback can show
  /// ([candidates]; unplayable rows already left out). [audioLanguage] is the
  /// language of the audio that plays.
  static SiloSubtitleStart resolveSubtitle(
    List<SiloSubtitleCandidate> candidates,
    SiloSubtitleStartPrefs prefs, {
    Object? audioLanguage,
  }) {
    if (candidates.isEmpty) return const SiloSubtitleStart.noChange();
    final mode = (prefs.mode?.trim().toLowerCase() ?? '').isEmpty ? 'auto' : prefs.mode!.trim().toLowerCase();
    final audioKey = languageKey(audioLanguage);
    // Forced lines translate what the audio leaves foreign, so only the forced
    // track in the audio's own language helps (Silo Android #1628).
    final forcedForAudio = !prefs.showForced || audioKey == null
        ? null
        : _best(candidates.where((c) => c.forced && languageKey(c.language) == audioKey), language: audioLanguage);
    final onlyForced = forcedForAudio == null
        ? const SiloSubtitleStart.off()
        : SiloSubtitleStart.select(forcedForAudio.id);
    if (mode == 'off') return onlyForced;

    final signature = prefs.signature;
    if (signature != null) {
      final matches = candidates.where((c) => c.matchesSignature(signature)).toList();
      // Two regional variants can both fit; the remembered one wins.
      final match =
          matches.where((c) => sameLanguageVariant(c.language, signature['language'])).firstOrNull ??
          matches.firstOrNull;
      if (match != null) return SiloSubtitleStart.select(match.id);
    }

    final preferred = prefs.language;
    final target = languageKey(preferred);
    if (target == null) {
      // Nobody chose anything on the server: Plezilo's own settings decide.
      if (preferred == null && mode == 'auto') return const SiloSubtitleStart.noChange();
      // Nothing to choose by: no full track starts, not even the file's
      // default one.
      return onlyForced;
    }
    if (mode == 'auto' && audioKey != null && audioKey == target) {
      if (prefs.showForced) {
        final forced = _best(
          candidates.where((c) => c.forced && languageKey(c.language) == target),
          language: preferred,
        );
        if (forced != null) return SiloSubtitleStart.select(forced.id);
      }
      return const SiloSubtitleStart.off();
    }
    // The fallback language (Silo Android #1624) steps in without a track in
    // the wanted one, or with only forced ones while it has a full one. In
    // Auto, audio already in it needs no subtitles.
    final wanted = candidates.where((c) => languageKey(c.language) == target).toList();
    final fallbackKey = languageKey(prefs.fallbackLanguage);
    final hasFallback = fallbackKey != null && fallbackKey != target;
    final audioInFallback = hasFallback && mode == 'auto' && audioKey == fallbackKey;
    final fallback = hasFallback && !audioInFallback
        ? candidates.where((c) => languageKey(c.language) == fallbackKey).toList()
        : const <SiloSubtitleCandidate>[];
    final best =
        (wanted.every((c) => c.forced)
            ? _best(fallback.where((c) => !c.forced), signature: signature, language: prefs.fallbackLanguage)
            : null) ??
        _best(wanted, signature: signature, language: preferred) ??
        _best(fallback, signature: signature, language: prefs.fallbackLanguage) ??
        forcedForAudio;
    if (best != null) return SiloSubtitleStart.select(best.id);
    return audioInFallback ? const SiloSubtitleStart.off() : const SiloSubtitleStart.noChange();
  }

  /// `autoSubtitlePreferenceOrder`: a track the player renders itself, full
  /// dialogue before forced, plain before SDH, the wanted regional variant
  /// ([language]) before another (Silo Android #1432), embedded before external
  /// before downloaded; with a signature, the closest to it first. A
  /// commentary's subtitles come last, unless a commentary is what was
  /// remembered (#1305). The first of equals wins.
  static SiloSubtitleCandidate? _best(
    Iterable<SiloSubtitleCandidate> pool, {
    Map<dynamic, dynamic>? signature,
    Object? language,
  }) {
    final wantsCommentary = signature != null && SiloSubtitleCandidate.labelIndicatesCommentary(signature['label']);
    SiloSubtitleCandidate? best;
    List<int>? bestKey;
    for (final candidate in pool) {
      final key = [
        candidate.commentary == wantsCommentary ? 0 : 1,
        if (signature != null) -candidate.signatureScore(signature),
        candidate.bitmap ? 1 : 0,
        candidate.forced ? 1 : 0,
        candidate.hearingImpaired ? 1 : 0,
        sameLanguageVariant(candidate.language, language) ? 0 : 1,
        candidate.sourceRank,
      ];
      if (bestKey == null || _compare(key, bestKey) < 0) {
        best = candidate;
        bestKey = key;
      }
    }
    return best;
  }

  static int _compare(List<int> a, List<int> b) {
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return a[i].compareTo(b[i]);
    }
    return 0;
  }
}

/// The cascaded subtitle preferences a start resolves against.
class SiloSubtitleStartPrefs {
  const SiloSubtitleStartPrefs({
    this.language,
    this.fallbackLanguage,
    this.mode,
    this.showForced = false,
    this.signature,
  });

  /// Null was never set; empty is the viewer's own None. Neither names a
  /// language to choose by.
  final String? language;

  /// Used when a title has no full subtitles in [language].
  final String? fallbackLanguage;
  final String? mode;
  final bool showForced;
  final Map<dynamic, dynamic>? signature;
}

/// What a Silo episode's subtitles start as.
class SiloSubtitleStart {
  const SiloSubtitleStart.noChange() : trackId = null, off = false;
  const SiloSubtitleStart.off() : trackId = null, off = true;
  const SiloSubtitleStart.select(int this.trackId) : off = false;

  /// The `MediaSubtitleTrack.id` to start with.
  final int? trackId;

  /// Subtitles start off.
  final bool off;

  bool get isNoChange => trackId == null && !off;

  @override
  String toString() => off ? 'off' : (trackId == null ? 'unchanged' : 'track $trackId');
}

/// One subtitle the player can show, as Silo's resolver sees it.
class SiloSubtitleCandidate {
  const SiloSubtitleCandidate({
    required this.id,
    this.source,
    this.language,
    this.codec,
    this.label,
    this.forced = false,
    this.hearingImpaired = false,
  });

  /// A row of the playback session's subtitle inventory; [id] is the
  /// player's `MediaSubtitleTrack.id` for it.
  factory SiloSubtitleCandidate.fromInventory(Map<dynamic, dynamic> row, {required int id}) {
    final label = row['label']?.toString();
    final raw = row['source']?.toString().trim().toLowerCase();
    final stored = raw == 'downloaded' || (raw == null && SiloSubtitleRules.storedId(row) != null);
    final source = stored ? 'downloaded' : (raw == 'embedded' || raw == 'external' ? raw : null);
    return SiloSubtitleCandidate(
      id: id,
      source: source,
      language: row['language']?.toString(),
      codec: row['codec']?.toString(),
      label: label,
      forced: row['forced'] == true,
      hearingImpaired: row['hearing_impaired'] == true || labelIndicatesHearingImpaired(label),
    );
  }

  final int id;

  /// `embedded`, `external` or `downloaded` (stored on the server); null when
  /// unknown, which ranks with embedded.
  final String? source;
  final String? language;
  final String? codec;
  final String? label;
  final bool forced;
  final bool hearingImpaired;

  /// Subtitles that transcribe a commentary, not the film.
  bool get commentary => labelIndicatesCommentary(label);

  static final _commentaryWord = RegExp('(^|[^a-z0-9])comment[a-z]');

  static bool labelIndicatesCommentary(Object? label) =>
      label != null && _commentaryWord.hasMatch(label.toString().toLowerCase());

  bool get bitmap => SiloSubtitleRules.isBitmap(codec);

  int get sourceRank => switch (source) {
    'downloaded' => 2,
    'external' => 1,
    _ => 0,
  };

  /// Silo's `subtitleLabelIndicatesHearingImpaired`.
  static bool labelIndicatesHearingImpaired(String? label) => TrackLabelBuilder.titleSaysHearingImpaired(label);

  static String _norm(Object? value) => value?.toString().trim().toLowerCase() ?? '';

  bool _sameLanguage(Object? other) {
    if (_norm(other) == _norm(language)) return true;
    final key = SiloTrackPrefs.languageKey(other);
    return key != null && key == SiloTrackPrefs.languageKey(language);
  }

  /// `subtitleTrackMatchesSignature`: the same source, language and codec,
  /// the same label when the signature carries one, the same forced and SDH
  /// flags.
  bool matchesSignature(Map<dynamic, dynamic> signature) =>
      _norm(signature['source']) == _norm(source) &&
      _sameLanguage(signature['language']) &&
      _norm(signature['codec']) == _norm(codec) &&
      (_norm(signature['label']).isEmpty || _norm(signature['label']) == _norm(label)) &&
      (signature['forced'] == true) == forced &&
      (signature['hearing_impaired'] == true) == hearingImpaired;

  /// `scoreSignatureFallback`: higher is closer to the remembered track.
  int signatureScore(Map<dynamic, dynamic> signature) {
    var score = 0;
    if (_norm(signature['source']) == _norm(source)) score += 4;
    if ((signature['forced'] == true) == forced) score += 2;
    if ((signature['hearing_impaired'] == true) == hearingImpaired) score += 2;
    if (_norm(signature['codec']) == _norm(codec)) score += 1;
    if (_norm(signature['label']) == _norm(label)) score += 1;
    return score;
  }
}
