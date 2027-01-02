import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/models/audio_passthrough_formats.dart';

void main() {
  test('limits an audio-spdif list', () {
    const list = 'ac3,eac3,dts,dts-hd,truehd';
    expect(AudioPassthroughFormats.all.limit(list), list);
    expect(AudioPassthroughFormats.noDtsHd.limit(list), 'ac3,eac3,dts,truehd');
    expect(AudioPassthroughFormats.dolby.limit(list), 'ac3,eac3,truehd');
    expect(AudioPassthroughFormats.dolby.limit('dts'), '');
    expect(AudioPassthroughFormats.noDtsHd.limit(''), '');
  });
}
