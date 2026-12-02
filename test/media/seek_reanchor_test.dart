import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/media/seek_reanchor.dart';
import 'package:plezy/services/silo/silo_mappers.dart';

void main() {
  const s = Duration(seconds: 1);

  test('a named window end decides', () {
    expect(seekNeedsNewStream(target: s * 100, windowEnd: s * 120, canSeekAnywhere: false, knownEnd: s * 10), isFalse);
    expect(seekNeedsNewStream(target: s * 121, windowEnd: s * 120, canSeekAnywhere: false, knownEnd: s * 200), isFalse);
    expect(seekNeedsNewStream(target: s * 130, windowEnd: s * 120, canSeekAnywhere: true, knownEnd: s * 200), isTrue);
  });

  test('without a window, a stream that cannot seek anywhere holds only what is known', () {
    expect(seekNeedsNewStream(target: s * 500, windowEnd: null, canSeekAnywhere: false, knownEnd: s * 400), isTrue);
    expect(seekNeedsNewStream(target: s * 401, windowEnd: null, canSeekAnywhere: false, knownEnd: s * 400), isFalse);
    expect(seekNeedsNewStream(target: s * 350, windowEnd: null, canSeekAnywhere: false, knownEnd: s * 400), isFalse);
    expect(seekNeedsNewStream(target: s * 5000, windowEnd: null, canSeekAnywhere: true, knownEnd: s * 400), isFalse);
  });

  test('Silo plan timelines', () {
    expect(SiloMappers.planSeekWindow({}), (windowEnd: null, canSeekAnywhere: true));
    expect(
      SiloMappers.planSeekWindow({
        'timeline': {'can_seek_anywhere': false, 'timeline_offset_seconds': 296},
      }),
      (windowEnd: null, canSeekAnywhere: false),
    );
    expect(
      SiloMappers.planSeekWindow({
        'timeline': {'can_seek_anywhere': true, 'seek_window_end_seconds': 1200.5},
      }),
      (windowEnd: const Duration(milliseconds: 1200500), canSeekAnywhere: true),
    );
    expect(
      SiloMappers.planSeekWindow({
        'timeline': {'seek_window_end_seconds': 'x'},
      }).windowEnd,
      isNull,
    );
  });
}
