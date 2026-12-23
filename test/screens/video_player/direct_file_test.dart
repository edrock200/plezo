import 'package:flutter_test/flutter_test.dart';
import 'package:plezy/media/media_backend.dart';
import 'package:plezy/screens/video_player/direct_file.dart';

void main() {
  bool allows({
    MediaBackend backend = MediaBackend.silo,
    bool isRemoteVod = true,
    bool isTranscoding = false,
    String? playMethod = 'DirectPlay',
  }) => allowsParallelRequests(
    backend: backend,
    isRemoteVod: isRemoteVod,
    isTranscoding: isTranscoding,
    playMethod: playMethod,
  );

  test("a server's own file may be asked for in several ranges", () {
    for (final backend in MediaBackend.values.where((b) => b != MediaBackend.iptv)) {
      expect(allows(backend: backend), isTrue, reason: '$backend');
    }
    expect(allows(backend: MediaBackend.plex, playMethod: null), isTrue);
  });

  test('conversions, live and downloaded media, and IPTV files are asked for once', () {
    expect(allows(isTranscoding: true), isFalse);
    expect(allows(playMethod: 'DirectStream'), isFalse);
    expect(allows(playMethod: 'Transcode'), isFalse);
    expect(allows(isRemoteVod: false), isFalse);
    expect(allows(backend: MediaBackend.iptv), isFalse);
  });
}
