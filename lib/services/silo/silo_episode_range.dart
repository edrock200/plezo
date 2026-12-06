import '../../media/media_backend.dart';
import '../../media/media_item.dart';
import '../../media/media_kind.dart';

/// One episode a multi-episode video plays: the row's own episode first, then
/// each of its `spanned_episodes`.
class SiloEpisodePart {
  final String? contentId;
  final int number;
  final String? title;
  final String? overview;

  const SiloEpisodePart({this.contentId, required this.number, this.title, this.overview});
}

/// A Silo episode row whose file holds several consecutive episodes, such as
/// S12E15-E16 (Silo Android #1098, Silo's Roku app #114).
///
/// The server lists such a file as one row for its first episode, with
/// `episode_number_end` (the last episode it plays) and `spanned_episodes`
/// (the later episodes, which are not rows of their own). A row counts as a
/// range only when both are there, the end is past the first episode and the
/// list holds at least one episode; anything else shows as a single episode.
/// The row keeps its first episode's own title.
class SiloEpisodeRange {
  /// The first episode's number (the row's `episode_number`).
  final int start;

  /// The last episode's number (`episode_number_end`).
  final int end;

  /// The row's own episode, then each spanned one in the server's order.
  final List<SiloEpisodePart> parts;

  const SiloEpisodeRange._(this.start, this.end, this.parts);

  /// How many episodes the video plays ("2 episodes").
  int get count => parts.length;

  /// Whether the parts' descriptions differ, so the page shows a tab per
  /// episode. Identical (or all missing) descriptions show one text.
  bool get descriptionsDiffer {
    String norm(String? v) => (v ?? '').trim();
    final first = norm(parts.first.overview);
    return parts.skip(1).any((p) => norm(p.overview) != first);
  }

  /// The range in a JSON episode row, or null for a single episode.
  static SiloEpisodeRange? fromJson(Map<String, dynamic>? json) {
    if (json == null) return null;
    final start = _int(json['episode_number']);
    final end = _int(json['episode_number_end']);
    final spanned = json['spanned_episodes'];
    if (start == null || end == null || end <= start || spanned is! List || spanned.isEmpty) return null;
    final parts = <SiloEpisodePart>[
      SiloEpisodePart(
        contentId: _str(json['content_id']) ?? _str(json['id']),
        number: start,
        title: _str(json['episode_title']) ?? _str(json['title']),
        overview: _str(json['overview']),
      ),
    ];
    for (final raw in spanned) {
      if (raw is! Map) continue;
      final number = _int(raw['episode_number']);
      if (number == null) continue;
      parts.add(
        SiloEpisodePart(
          contentId: _str(raw['content_id']),
          number: number,
          title: _str(raw['title']),
          overview: _str(raw['overview']),
        ),
      );
    }
    if (parts.length < 2) return null;
    return SiloEpisodeRange._(start, end, List.unmodifiable(parts));
  }

  /// The range of a Silo episode [item] (read from its raw row), else null.
  static SiloEpisodeRange? of(MediaItem? item) {
    if (item == null || item.backend != MediaBackend.silo || item.kind != MediaKind.episode) return null;
    return fromJson(item.raw);
  }

  /// The two range fields of [json], to carry onto an episode's detail read,
  /// which does not repeat them; null when [json] is not a range.
  static Map<String, dynamic>? fieldsOf(Map<String, dynamic> json) {
    if (fromJson(json) == null) return null;
    return {'episode_number_end': json['episode_number_end'], 'spanned_episodes': json['spanned_episodes']};
  }

  static int? _int(Object? v) => v is int ? v : (v is num ? v.toInt() : int.tryParse(v?.toString() ?? ''));

  static String? _str(Object? v) {
    final s = v?.toString().trim();
    return s == null || s.isEmpty ? null : s;
  }
}
