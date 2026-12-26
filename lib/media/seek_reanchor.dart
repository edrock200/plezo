/// Seeks on a server stream that holds only part of its source.
///
/// A copy remux or a transcode from a still-growing playlist (Silo:
/// `timeline.can_seek_anywhere: false`) has segments only from its origin up
/// to what the server has produced so far. A seek past that cannot be served
/// by the open stream (the player stalls or snaps back): the server must
/// reopen the stream at the target. Where it can do that within the playing
/// session ([SeekReanchorSupport], Silo's `seek_reanchor` replan) the session
/// carries on; otherwise a fresh start at the target replaces it.
library;

/// A client that can re-anchor a playing session at a new position.
abstract interface class SeekReanchorSupport {
  /// The player is about to replace [playSessionId]'s stream for a seek: keep
  /// the session through the stop report that precedes the reload, so the
  /// next `getPlaybackInitialization` with `seekReanchor` reuses it. The
  /// client releases it itself when no such call follows.
  void holdSessionForSeekReanchor(String playSessionId);

  /// The reload the hold was for never replaced the stream: the session, if
  /// it still plays, carries on as before.
  void releaseSeekReanchorHold(String playSessionId);
}

/// Whether a seek to [target] (item time) leaves what the open stream can
/// serve: past [windowEnd] when the server named one; otherwise, on a stream
/// that cannot seek anywhere, past [knownEnd] (the furthest position known to
/// exist: the playhead or the buffered end). Small slack keeps a seek onto the
/// edge native.
bool seekNeedsNewStream({
  required Duration target,
  required Duration? windowEnd,
  required bool canSeekAnywhere,
  required Duration knownEnd,
}) {
  const slack = Duration(seconds: 2);
  if (windowEnd != null) return target > windowEnd + slack;
  if (canSeekAnywhere) return false;
  return target > knownEnd + slack;
}
