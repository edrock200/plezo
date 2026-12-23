import '../../media/media_backend.dart';

/// Whether the player may ask for the opened file in several ranges at once
/// (Android's faster start, `FastStartDataSource`).
///
/// Only a server's own file qualifies: a second request for a conversion can
/// start a second conversion, and an IPTV provider may allow a single
/// connection per login.
bool allowsParallelRequests({
  required MediaBackend backend,
  required bool isRemoteVod,
  required bool isTranscoding,
  required String? playMethod,
}) =>
    isRemoteVod && !isTranscoding && (playMethod == null || playMethod == 'DirectPlay') && backend != MediaBackend.iptv;
