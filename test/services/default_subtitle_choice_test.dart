import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/media/media_source_info.dart';
import 'package:plezy/services/settings_service.dart';
import 'package:plezy/services/track_selection_service.dart';

void main() {
  MediaSubtitleTrack row(int id, String language, {bool forced = false, bool selected = false}) =>
      MediaSubtitleTrack(id: id, languageCode: language, selected: selected, forced: forced);
  final rows = [row(1, 'eng', selected: true), row(2, 'spa', forced: true), row(3, 'spa')];

  test('a transcode is asked for the subtitle the Default subtitles setting picks', () {
    expect(const DefaultSubtitleChoice.off().resolve(rows), (track: null));
    expect(const DefaultSubtitleChoice.language('es').resolve(rows)!.track!.id, 3);
    const forced = DefaultSubtitleType.forced;
    expect(const DefaultSubtitleChoice.language('es', type: forced).resolve(rows)!.track!.id, 2);
    expect(const DefaultSubtitleChoice.language('en', type: forced).resolve(rows), (track: null));
    expect(const DefaultSubtitleChoice.language('de').resolve(rows), isNull, reason: 'the server decides');
  });
}
