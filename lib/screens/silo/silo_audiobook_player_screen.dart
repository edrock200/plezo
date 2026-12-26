import 'dart:async';

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../../focus/focusable_button.dart';
import '../../focus/focusable_wrapper.dart';
import '../../i18n/strings.g.dart';
import '../../services/silo/silo_audiobook_player.dart';
import '../../utils/formatters.dart';
import '../../utils/media_image_helper.dart';
import '../../widgets/app_icon.dart';
import '../../widgets/optimized_media_image.dart';

/// Full-screen audiobook player (Silo's `AudiobookPlayerScreen` /
/// `TvAudiobookPlayerScreen`): cover, title, chapter, whole-book progress,
/// chapter and 30-second skips, speed and the chapter list. Leaving the
/// screen stops playback and saves the position.
class SiloAudiobookPlayerScreen extends StatefulWidget {
  const SiloAudiobookPlayerScreen({super.key, required this.player, this.startAtSeconds, this.autoStart = true});

  /// Owned by this screen: closed and disposed when it goes.
  final SiloAudiobookPlayer player;
  final double? startAtSeconds;
  final bool autoStart;

  static const skipSeconds = 30;

  @override
  State<SiloAudiobookPlayerScreen> createState() => _SiloAudiobookPlayerScreenState();
}

class _SiloAudiobookPlayerScreenState extends State<SiloAudiobookPlayerScreen> {
  SiloAudiobookPlayer get _player => widget.player;

  final _prevChapter = FocusNode(debugLabel: 'ab_prev_chapter');
  final _back = FocusNode(debugLabel: 'ab_back30');
  final _playPause = FocusNode(debugLabel: 'ab_play');
  final _forward = FocusNode(debugLabel: 'ab_fwd30');
  final _nextChapter = FocusNode(debugLabel: 'ab_next_chapter');
  final _speed = FocusNode(debugLabel: 'ab_speed');
  final _chapters = FocusNode(debugLabel: 'ab_chapters');
  final _sleep = FocusNode(debugLabel: 'ab_sleep');
  final _retry = FocusNode(debugLabel: 'ab_retry');

  /// A drag on the progress bar, in book seconds, until it is released.
  double? _scrub;

  @override
  void initState() {
    super.initState();
    _player.addListener(_onChanged);
    if (widget.autoStart) unawaited(_player.start(atSeconds: widget.startAtSeconds));
  }

  @override
  void dispose() {
    _player.removeListener(_onChanged);
    _player.dispose();
    for (final node in [_prevChapter, _back, _playPause, _forward, _nextChapter, _speed, _chapters, _sleep, _retry]) {
      node.dispose();
    }
    super.dispose();
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  /// Book seconds as time spent listening at the chosen speed (Silo Android #1484).
  double _listeningSeconds(double bookSeconds) => bookSeconds / _player.speed;

  void _cycleSpeed() {
    const speeds = SiloAudiobookPlayer.speeds;
    final index = speeds.indexWhere((s) => (s - _player.speed).abs() < 0.001);
    unawaited(_player.setSpeed(speeds[(index + 1) % speeds.length]));
  }

  /// The chapters, or the parts of a book that has several and no chapters.
  Future<void> _showChapters() async {
    final timeline = _player.timeline;
    final chapters = timeline.chapters;
    final parts = chapters.isEmpty;
    final count = parts ? timeline.parts.length : chapters.length;
    if (count == 0) return;
    final position = _player.bookSeconds;
    final current = parts ? timeline.partAt(position).index : _player.chapterIndex.clamp(0, count - 1);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => SafeArea(
        child: SiloAudiobookChapterList(
          count: count,
          current: current,
          maxHeight: MediaQuery.of(sheetContext).size.height * 0.7,
          titleOf: (i) => parts ? t.siloAudio.partNumber(n: i + 1) : chapters[i].title,
          startOf: (i) => parts ? timeline.parts[i].offsetSeconds : chapters[i].startSeconds,
          onSelect: (i) {
            Navigator.of(sheetContext).pop();
            unawaited(_player.seekTo(parts ? timeline.parts[i].offsetSeconds : chapters[i].startSeconds));
          },
        ),
      ),
    );
  }

  Future<void> _showSleepTimer() async {
    final left = _player.sleepMinutesLeft;
    final chapterEnd = _player.sleepsAtChapterEnd;
    final hasChapters = _player.timeline.chapters.isNotEmpty;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) {
        Widget row(String label, VoidCallback pick, {bool selected = false, bool autofocus = false}) {
          void select() {
            Navigator.of(sheetContext).pop();
            pick();
          }

          return FocusableWrapper(
            autofocus: autofocus,
            onSelect: select,
            borderRadius: 8,
            child: ListTile(
              selected: selected,
              onTap: select,
              title: Text(label),
              trailing: selected ? const AppIcon(Symbols.check_rounded, fill: 1) : null,
            ),
          );
        }

        return SafeArea(
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                // A running timer is ended with Off, so that row has the focus.
                row(t.common.off, _player.cancelSleep, selected: left == null && !chapterEnd, autofocus: true),
                for (final minutes in SiloAudiobookPlayer.sleepMinutes)
                  row(t.music.sleepTimerMinutes(n: minutes), () => _player.sleepAfter(minutes)),
                row(
                  hasChapters ? t.siloAudio.sleepEndOfChapter : t.siloAudio.sleepEndOfPart,
                  _player.sleepAtChapterEnd,
                  selected: chapterEnd,
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  String get _sleepLabel {
    if (_player.sleepsAtChapterEnd) {
      return _player.timeline.chapters.isEmpty ? t.siloAudio.sleepEndOfPart : t.siloAudio.sleepEndOfChapter;
    }
    final left = _player.sleepMinutesLeft;
    return left == null ? t.music.sleepTimer : t.music.sleepTimerMinutes(n: left);
  }

  Widget _transportButton({
    required FocusNode node,
    required IconData icon,
    required String label,
    required VoidCallback? onPressed,
    FocusNode? left,
    FocusNode? right,
    bool large = false,
    bool autofocus = false,
    bool dimmed = false,
  }) {
    // A dimmed button looks disabled but keeps D-pad focus, so the remote is
    // not left without a target when it dims under it.
    return FocusableButton(
      focusNode: node,
      autofocus: autofocus,
      onPressed: dimmed ? () {} : onPressed,
      onNavigateLeft: left?.requestFocus,
      onNavigateRight: right?.requestFocus,
      onNavigateDown: _speed.requestFocus,
      onNavigateUp: _player.canRetry ? _retry.requestFocus : null,
      child: IconButton(
        tooltip: label,
        iconSize: large ? 56 : 32,
        onPressed: dimmed ? null : onPressed,
        icon: AppIcon(icon, fill: 1, semanticLabel: label),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final detail = _player.detail;
    final timeline = _player.timeline;
    final chapter = _player.currentChapter;
    final hasChapters = timeline.chapters.length > 1;
    // A book in several files without chapters lists its parts instead.
    final hasList = timeline.chapters.isNotEmpty || !timeline.isSinglePart;
    final playing = _player.isPlaying;
    final error = _player.error;

    return Scaffold(
      appBar: AppBar(title: Text(detail.title)),
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 640),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(16),
                    child: OptimizedMediaImage(
                      client: _player.client,
                      imagePath: _player.mediaItem?.thumbPath ?? detail.coverUrl,
                      imageType: ImageType.square,
                      width: 260,
                      height: 260,
                      fallbackIcon: Symbols.headphones_rounded,
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(detail.title, style: theme.textTheme.titleLarge, textAlign: TextAlign.center),
                  if (detail.authors.isNotEmpty)
                    Text(detail.authors.join(', '), style: theme.textTheme.titleMedium, textAlign: TextAlign.center),
                  if (chapter != null) ...[
                    const SizedBox(height: 8),
                    Text(chapter.title, textAlign: TextAlign.center, maxLines: 2, overflow: TextOverflow.ellipsis),
                    if (hasChapters)
                      ValueListenableBuilder<double>(
                        valueListenable: _player.position,
                        builder: (context, seconds, _) {
                          final left = _listeningSeconds(timeline.chapterRemaining(seconds) ?? 0);
                          return Text(
                            toBulletedString([
                              t.siloAudio.chapterOf(n: chapter.index + 1, total: timeline.chapters.length),
                              t.siloAudio.timeLeft(time: formatDurationTimestamp(Duration(seconds: left.round()))),
                            ]),
                            style: theme.textTheme.bodySmall,
                            textAlign: TextAlign.center,
                          );
                        },
                      ),
                  ],
                  const SizedBox(height: 16),
                  ValueListenableBuilder<double>(
                    valueListenable: _player.position,
                    builder: (context, seconds, _) {
                      final total = timeline.totalSeconds;
                      final shown = _scrub ?? seconds;
                      return Column(
                        children: [
                          Slider(
                            value: total <= 0 ? 0 : shown.clamp(0, total),
                            max: total <= 0 ? 1 : total,
                            onChanged: total <= 0 ? null : (v) => setState(() => _scrub = v),
                            onChangeEnd: total <= 0
                                ? null
                                : (v) {
                                    setState(() => _scrub = null);
                                    unawaited(_player.seekTo(v));
                                  },
                          ),
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            children: [
                              Text(formatDurationTimestamp(Duration(seconds: shown.round()))),
                              Text(
                                '-${formatDurationTimestamp(Duration(seconds: _listeningSeconds((total - shown).clamp(0, total).toDouble()).round()))}',
                              ),
                            ],
                          ),
                        ],
                      );
                    },
                  ),
                  if (error != null || _player.isFinished) ...[
                    const SizedBox(height: 8),
                    Text(
                      error ?? t.siloAudio.finished,
                      textAlign: TextAlign.center,
                      style: error == null ? null : TextStyle(color: theme.colorScheme.error),
                    ),
                    if (_player.canRetry) ...[
                      const SizedBox(height: 8),
                      FocusableButton(
                        focusNode: _retry,
                        onPressed: () => unawaited(_player.play()),
                        onNavigateDown: _playPause.requestFocus,
                        child: OutlinedButton(
                          onPressed: () => unawaited(_player.play()),
                          child: Text(t.siloAudio.retry),
                        ),
                      ),
                    ],
                  ],
                  const SizedBox(height: 8),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      _transportButton(
                        node: _prevChapter,
                        icon: Symbols.skip_previous_rounded,
                        label: t.siloAudio.previousChapter,
                        onPressed: hasChapters ? () => unawaited(_player.previousChapter()) : null,
                        right: _back,
                      ),
                      _transportButton(
                        node: _back,
                        icon: Symbols.replay_30_rounded,
                        label: t.siloAudio.skipBack(n: SiloAudiobookPlayerScreen.skipSeconds),
                        onPressed: () => unawaited(_player.skip(-SiloAudiobookPlayerScreen.skipSeconds.toDouble())),
                        left: hasChapters ? _prevChapter : null,
                        right: _playPause,
                      ),
                      if (_player.isLoading)
                        const Padding(
                          padding: EdgeInsets.all(20),
                          child: SizedBox(width: 48, height: 48, child: CircularProgressIndicator()),
                        )
                      else
                        _transportButton(
                          node: _playPause,
                          autofocus: true,
                          large: true,
                          icon: playing ? Symbols.pause_rounded : Symbols.play_arrow_rounded,
                          label: t.siloAudio.playPause,
                          onPressed: _player.endedByServer ? null : () => unawaited(_player.togglePlay()),
                          left: _back,
                          right: _forward,
                        ),
                      _transportButton(
                        node: _forward,
                        icon: Symbols.forward_30_rounded,
                        label: t.siloAudio.skipForward(n: SiloAudiobookPlayerScreen.skipSeconds),
                        onPressed: () => unawaited(_player.skip(SiloAudiobookPlayerScreen.skipSeconds.toDouble())),
                        left: _playPause,
                        right: hasChapters ? _nextChapter : null,
                      ),
                      _transportButton(
                        node: _nextChapter,
                        icon: Symbols.skip_next_rounded,
                        label: t.siloAudio.nextChapter,
                        onPressed: hasChapters ? () => unawaited(_player.nextChapter()) : null,
                        dimmed: hasChapters && !_player.hasNextChapter,
                        left: _forward,
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    alignment: WrapAlignment.center,
                    children: [
                      FocusableButton(
                        focusNode: _speed,
                        onPressed: _cycleSpeed,
                        onNavigateUp: _playPause.requestFocus,
                        onNavigateRight: _sleep.requestFocus,
                        child: TextButton.icon(
                          onPressed: _cycleSpeed,
                          icon: const AppIcon(Symbols.speed_rounded, fill: 1),
                          label: Text('${t.siloAudio.speed} ${formatPlaybackRate(_player.speed)}'),
                        ),
                      ),
                      FocusableButton(
                        focusNode: _sleep,
                        onPressed: () => unawaited(_showSleepTimer()),
                        onNavigateUp: _playPause.requestFocus,
                        onNavigateLeft: _speed.requestFocus,
                        onNavigateRight: hasList ? _chapters.requestFocus : null,
                        child: TextButton.icon(
                          onPressed: () => unawaited(_showSleepTimer()),
                          icon: const AppIcon(Symbols.bedtime_rounded, fill: 1),
                          label: Text(_sleepLabel),
                        ),
                      ),
                      if (hasList)
                        FocusableButton(
                          focusNode: _chapters,
                          onPressed: () => unawaited(_showChapters()),
                          onNavigateUp: _playPause.requestFocus,
                          onNavigateLeft: _sleep.requestFocus,
                          child: TextButton.icon(
                            onPressed: () => unawaited(_showChapters()),
                            icon: const AppIcon(Symbols.list_rounded, fill: 1),
                            label: Text(timeline.chapters.isEmpty ? t.siloAudio.parts : t.siloAudio.chapters),
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The chapter (or part) list: it opens on the row playing now, however far
/// down the book it is, and marks the ones before it as heard.
class SiloAudiobookChapterList extends StatefulWidget {
  const SiloAudiobookChapterList({
    super.key,
    required this.count,
    required this.current,
    required this.maxHeight,
    required this.titleOf,
    required this.startOf,
    required this.onSelect,
  });

  final int count;
  final int current;
  final double maxHeight;
  final String Function(int index) titleOf;
  final double Function(int index) startOf;
  final ValueChanged<int> onSelect;

  static const rowHeight = 64.0;

  @override
  State<SiloAudiobookChapterList> createState() => _SiloAudiobookChapterListState();
}

class _SiloAudiobookChapterListState extends State<SiloAudiobookChapterList> {
  late final ScrollController _scroll;

  @override
  void initState() {
    super.initState();
    // Rows have one height, so the list can start two rows above the current
    // one: a lazy list builds (and focuses) only what is in view.
    const row = SiloAudiobookChapterList.rowHeight;
    final viewport = (widget.count * row).clamp(0.0, widget.maxHeight);
    final furthest = widget.count * row - viewport;
    _scroll = ScrollController(initialScrollOffset: ((widget.current - 2) * row).clamp(0.0, furthest));
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: widget.maxHeight),
      child: ListView.builder(
        controller: _scroll,
        shrinkWrap: true,
        padding: EdgeInsets.zero,
        itemExtent: SiloAudiobookChapterList.rowHeight,
        itemCount: widget.count,
        itemBuilder: (context, i) => FocusableWrapper(
          autofocus: i == widget.current,
          onSelect: () => widget.onSelect(i),
          borderRadius: 8,
          child: ListTile(
            selected: i == widget.current,
            onTap: () => widget.onSelect(i),
            leading: i < widget.current ? const AppIcon(Symbols.check_rounded, fill: 1) : Text('${i + 1}'),
            title: Text(widget.titleOf(i), maxLines: 1, overflow: TextOverflow.ellipsis),
            trailing: Text(formatDurationTimestamp(Duration(seconds: widget.startOf(i).round()))),
          ),
        ),
      ),
    );
  }
}
