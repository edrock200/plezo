part of '../../video_player_screen.dart';

extension _VideoPlayerSeekingMethods on VideoPlayerScreenState {
  /// Where a relative skip counts from: the playhead, except while a seek is
  /// reopening the stream. The player still reports the place it left then.
  Duration _seekOrigin() {
    if (_reloadSeek case final held? when held.attempt.isCurrent) {
      if (held.target ?? held.resumePosition case final position?) return position;
    }
    return player?.state.position ?? Duration.zero;
  }

  Future<void> _seekPlayback(Duration position) async {
    final currentPlayer = player;
    if (!mounted || _shuttingDown || currentPlayer == null) return;
    final target = clampSeekPosition(currentPlayer, position);
    // The user's seek: while a Watch Together room drives the player, the
    // room seeks everyone and then the player through its adapter.
    if (_followedRoom()?.seek(target) == true) return;
    await _performSeekPlayback(target);
  }

  Future<void> _performSeekPlayback(Duration position, {bool Function()? isCurrent}) async {
    final currentPlayer = player;
    if (!mounted || _shuttingDown || currentPlayer == null) return;
    final generation = _transitionGate.generation;

    final target = clampSeekPosition(currentPlayer, position);
    // The open stream is being replaced: a seek on it would be undone when
    // the new one opens where the change began (Silo Android #1582). It runs
    // once that has settled.
    if (_reloadSeek case final held? when held.attempt.isCurrent) {
      if (isCurrent?.call() ?? true) held.target = target;
      return;
    }
    // Parked on a dead stream (#1520): a native seek would land inside the
    // drained cache — rebuild the stream at the target instead.
    if (_eofRecovery.parked && !widget.isLive && _transitionGate.transition == PlaybackTransition.idle) {
      await _eofRecovery.retry(reason: 'seek', resumePosition: target);
      return;
    }
    // A stacked item's other file: a native seek cannot leave the open one.
    final partTimeline = _currentMediaInfo?.partTimeline;
    if (!widget.isLive && partTimeline != null && !partTimeline.covers(target)) {
      if (!(isCurrent?.call() ?? true)) return;
      await _openStackedPartAt(target, reason: 'stacked part seek');
      return;
    }
    // A server stream started part-way in (Silo, resumed) holds nothing
    // before its origin: ask the server for a stream starting at the target.
    final streamOffset = _currentMediaInfo?.timelineOffset ?? Duration.zero;
    if (!widget.isLive && partTimeline == null && streamStartsAfter(streamOffset, target)) {
      if (!(isCurrent?.call() ?? true)) return;
      appLogger.d(
        'Seek to ${target.inMilliseconds}ms is before the stream origin ${streamOffset.inMilliseconds}ms; '
        'restarting the stream there',
      );
      await _reopenStreamAt(target, reason: 'seek before stream origin');
      return;
    }
    // A copy remux or growing transcode holds segments only up to what the
    // server has produced: a seek past that needs the stream reopened there,
    // within the session when the server re-anchors (Silo seek_reanchor).
    final info = _currentMediaInfo;
    if (!widget.isLive &&
        partTimeline == null &&
        info != null &&
        seekNeedsNewStream(
          target: target,
          windowEnd: info.seekWindowEnd,
          canSeekAnywhere: info.canSeekAnywhere,
          knownEnd: _knownStreamEnd(currentPlayer),
        )) {
      if (!(isCurrent?.call() ?? true)) return;
      appLogger.i(
        'Seek to ${target.inSeconds}s is past what the stream holds '
        '(window end ${info.seekWindowEnd?.inSeconds ?? '-'}s, known end ${_knownStreamEnd(currentPlayer).inSeconds}s)',
      );
      await _reopenStreamAt(target, reason: 'seek past the produced stream');
      return;
    }
    // Finish an already-dispatched seek before issuing a newer target; an old
    // native completion must not land after the user's superseding seek.
    while (_nativeSeekDrain != null) {
      await _nativeSeekDrain!.future;
    }
    if (!_isCurrentPlaybackGeneration(generation, currentPlayer) || !(isCurrent?.call() ?? true)) return;
    _nativeSeekDrain = Completer<void>();
    try {
      await currentPlayer.seek(target);
    } finally {
      _nativeSeekDrain!.complete();
      _nativeSeekDrain = null;
    }
  }

  /// Reopen the server stream at [target]: within the playing session when
  /// its client re-anchors ([SeekReanchorSupport], Silo's `seek_reanchor`),
  /// else as a fresh start there.
  Future<MediaReloadOutcome> _reopenStreamAt(Duration target, {required String reason}) async {
    // Another change of the stream is under way: the reload would be refused,
    // and a hold taken here could end the session that change relies on.
    if (_transitionGate.transition != PlaybackTransition.idle) return MediaReloadOutcome.rejected;
    final playedSession = _playbackSession;
    final playedRequest = _currentOpenRequest;
    final client = playedSession?.reportingClient;
    final playSessionId = _playbackPlaySessionId;
    final reanchor = client is SeekReanchorSupport && playSessionId != null;
    if (reanchor) (client as SeekReanchorSupport).holdSessionForSeekReanchor(playSessionId);
    appLogger.d('Reopening the stream at ${target.inSeconds}s (${reanchor ? 're-anchor' : 'fresh start'}): $reason');
    final outcome = await _reloadMediaInPlace(
      metadata: _currentMetadata,
      resumePosition: target,
      preserveCurrentTrackSelection: true,
      startPaused: !_playbackIntentShouldPlay,
      seekReanchor: reanchor,
      reason: reason,
    );
    if (outcome == MediaReloadOutcome.failed || outcome == MediaReloadOutcome.rejected) {
      if (reanchor) (client as SeekReanchorSupport).releaseSeekReanchorHold(playSessionId);
      // The server may have ended the old stream before it refused the new one.
      final restart = outcome == MediaReloadOutcome.failed && playedSession != null
          ? _requestAfterRefusedSwitch(playedSession, playedRequest, at: target)
          : null;
      if (restart != null) unawaited(_reopenAfterFailure(restart));
    }
    return outcome;
  }

  /// The furthest position the open stream is known to hold: the playhead or
  /// the buffered end, whichever is later (item time).
  Duration _knownStreamEnd(Player currentPlayer) {
    final state = currentPlayer.state;
    return state.buffer > state.position ? state.buffer : state.position;
  }

  /// Open the file of a stacked item that holds [target] in place of the one
  /// playing: a seek past the open file's span, or the open file playing out
  /// with another one after it. The item, its session and its selections
  /// carry on; only the file changes.
  Future<MediaReloadOutcome> _openStackedPartAt(Duration target, {required String reason}) {
    return _reloadMediaInPlace(
      metadata: _currentMetadata,
      resumePosition: target,
      preserveCurrentTrackSelection: true,
      startPaused: !_playbackIntentShouldPlay,
      reason: reason,
    );
  }

  /// The open file of a stacked item played out and another one follows:
  /// open it rather than finishing the item. False when there is no next
  /// file, so the caller runs the normal completion flow.
  bool _advanceStackedPart() {
    final partTimeline = _currentMediaInfo?.partTimeline;
    if (widget.isLive || partTimeline == null || !partTimeline.hasNext) return false;
    if (_transitionGate.transition != PlaybackTransition.idle) return false;
    final next = partTimeline.parts[partTimeline.currentIndex + 1];
    appLogger.i(
      'Stacked part ${partTimeline.currentIndex + 1}/${partTimeline.parts.length} ended; '
      'opening part ${partTimeline.currentIndex + 2} at ${next.start.inMilliseconds}ms',
    );
    unawaited(_openStackedPartAt(next.start, reason: 'stacked part advance'));
    return true;
  }

  /// One skip step, as the viewer configured it.
  ///
  /// Every OS skip command carries the interval the platform advertised —
  /// Android's MediaSession hardcodes 15 s — and it is deliberately ignored:
  /// a lock-screen skip, a companion-remote skip and an in-app skip all move
  /// the playhead by the same amount.
  Duration get _configuredSkipStep => Duration(seconds: SettingsService.instance.read(SettingsService.seekTimeSmall));

  /// Skip one configured step in [forward]'s direction.
  void _skipByConfiguredStep({required bool forward}) {
    final step = _configuredSkipStep;
    _seekRelative(forward ? step : -step);
  }

  /// Relative seek shared by the companion remote, the OS media-control skip
  /// commands and the screen's own transport keys, including the live-TV
  /// capture-buffer branch.
  ///
  /// Off live TV the step is accumulated rather than dispatched: all three
  /// sources arrive in bursts faster than a native seek completes, and
  /// [_performSeekPlayback] serialises on the in-flight one — so a seek per
  /// event would have every queued event rebase off the same stale position.
  void _seekRelative(Duration delta) {
    final currentPlayer = player;
    if (currentPlayer == null) return;
    // Live TV keeps its own epoch accumulator: an absolute target is
    // meaningless against a moving live edge (#1253). Without a capture
    // buffer there is no window to step through at all, so the skip is
    // dropped rather than handed to the VOD accumulator.
    if (widget.isLive) {
      if (_live.captureBuffer != null) _liveSeek.seekBy(delta.inSeconds);
      return;
    }
    _relativeSkip.seekBy(delta);
  }
}
