import 'dart:async';

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:provider/provider.dart';

import '../../../exceptions/media_server_exceptions.dart';
import '../../../focus/focusable_wrapper.dart';
import '../../../i18n/strings.g.dart';
import '../../../media/live_tv_support.dart';
import '../../../media/media_item.dart';
import '../../../media/media_server_client.dart';
import '../../../models/livetv_program.dart';
import '../../../models/media_grab_operation.dart';
import '../../../models/media_subscription.dart';
import '../../../providers/multi_server_provider.dart';
import '../../../theme/mono_tokens.dart';
import '../../../utils/app_logger.dart';
import '../../../utils/dialogs.dart';
import '../../../utils/formatters.dart';
import '../../../utils/media_navigation_helper.dart';
import '../../../utils/snackbar_helper.dart';
import '../../../widgets/app_icon.dart';
import '../../../widgets/settings_section.dart';
import '../live_tv_refresh_mixin.dart';
import '../live_tv_server_iteration.dart';
import '../livetv_recording_actions.dart';
import '../livetv_styles.dart';

class RecordingsTab extends StatefulWidget {
  final VoidCallback? onNavigateUp;
  final VoidCallback? onBack;

  const RecordingsTab({super.key, this.onNavigateUp, this.onBack});

  @override
  State<RecordingsTab> createState() => RecordingsTabState();
}

class _ServerRecordings {
  final String serverId;
  final MediaServerClient client;
  final List<MediaGrabOperation> grabs;
  final List<MediaSubscription> rules;
  final List<LiveTvRecording> recorded;

  const _ServerRecordings({
    required this.serverId,
    required this.client,
    required this.grabs,
    required this.rules,
    this.recorded = const [],
  });
}

class _RecordedEntry {
  final _ServerRecordings server;
  final LiveTvRecording recording;

  const _RecordedEntry(this.server, this.recording);
}

class _GrabEntry {
  final _ServerRecordings server;
  final MediaGrabOperation op;

  const _GrabEntry(this.server, this.op);
}

class _RuleEntry {
  final _ServerRecordings server;
  final MediaSubscription rule;

  const _RuleEntry(this.server, this.rule);
}

enum _RuleAction { edit, delete }

class RecordingsTabState extends State<RecordingsTab> with WidgetsBindingObserver, LiveTvRefreshMixin<RecordingsTab> {
  List<_ServerRecordings> _serverRecordings = [];
  bool _isLoading = true;
  bool _adminBlocked = false;
  String? _error;
  bool _pendingFocus = false;
  int _loadGeneration = 0;
  Future<void>? _loadFuture;
  bool _loadPending = false;
  final _firstTileFocusNode = FocusNode(debugLabel: 'recordings_tab_first_tile');

  @override
  Duration get refreshInterval => const Duration(seconds: 30);

  @override
  void onRefreshTick() => unawaited(_load());

  // Same three gates as WhatsOnTab, but re-selecting the tab also reloads: a
  // recording scheduled from the guide has to show up on arrival, not on the
  // next 30s tick.
  @override
  void onRefreshResumed(LiveTvRefreshResumeReason reason) {
    if (reason == LiveTvRefreshResumeReason.tabSelected) unawaited(_load());
  }

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _loadGeneration++;
    _firstTileFocusNode.dispose();
    super.dispose();
  }

  void focusContent() {
    if (_isLoading) {
      _pendingFocus = true;
      return;
    }
    _pendingFocus = false;
    if (_firstTileFocusNode.context != null) {
      _firstTileFocusNode.requestFocus();
    }
  }

  /// Public reload helper for the parent screen's refresh action.
  Future<void> reload() => _load();

  bool _isCurrentLoad(int generation) => mounted && generation == _loadGeneration;

  Future<void> _load() {
    if (!mounted) return Future.value();
    final inFlight = _loadFuture;
    if (inFlight != null) {
      _loadPending = true;
      return inFlight;
    }

    final load = _drainLoads().whenComplete(() => _loadFuture = null);
    _loadFuture = load;
    return load;
  }

  Future<void> _drainLoads() async {
    do {
      _loadPending = false;
      await _loadOnce();
    } while (mounted && _loadPending);
  }

  Future<void> _loadOnce() async {
    if (!mounted) return;
    final loadGeneration = ++_loadGeneration;
    setState(() {
      _isLoading = _serverRecordings.isEmpty;
      _error = null;
    });

    final multiServer = context.read<MultiServerProvider>();
    final results = <_ServerRecordings>[];
    var anyAdminError = false;
    var anyOtherError = false;

    await forEachLiveTvServer(
      multiServer,
      resolveClient: multiServer.getClientForServer,
      isCurrent: () => _isCurrentLoad(loadGeneration),
      body: (client, serverInfo) async {
        final dvr = client.liveTvDvr;
        if (dvr == null) return;
        final grabs = await dvr.fetchScheduledRecordings();
        if (!_isCurrentLoad(loadGeneration)) return;
        final rules = await dvr.fetchRecordingRules();
        if (!_isCurrentLoad(loadGeneration)) return;
        var recorded = const <LiveTvRecording>[];
        if (client.liveTv case final LiveTvRecordedItems source) {
          try {
            recorded = await source.fetchRecordings();
          } catch (e) {
            // Finished recordings are extra: a failed read keeps the rest.
            appLogger.d('Finished recordings unavailable for ${serverInfo.serverId}', error: e);
          }
          if (!_isCurrentLoad(loadGeneration)) return;
        }
        results.add(
          _ServerRecordings(
            serverId: serverInfo.serverId,
            client: client,
            grabs: grabs,
            rules: rules,
            recorded: recorded,
          ),
        );
      },
      onError: (client, serverInfo, error, stackTrace) {
        if (!_isCurrentLoad(loadGeneration)) return;
        appLogger.e('Failed to load recordings for ${serverInfo.serverId}', error: error);
        if (error is MediaServerHttpException && error.statusCode == 403) {
          anyAdminError = true;
        } else {
          anyOtherError = true;
        }
      },
    );

    if (!_isCurrentLoad(loadGeneration)) return;
    setState(() {
      _serverRecordings = results;
      _isLoading = false;
      _adminBlocked = results.isEmpty && anyAdminError;
      _error = (results.isEmpty && anyOtherError && !anyAdminError) ? t.liveTv.recordingFailed : null;
    });
    if (_pendingFocus) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_isCurrentLoad(loadGeneration)) focusContent();
      });
    }
  }

  List<_GrabEntry> get _allGrabs {
    final entries = <_GrabEntry>[
      for (final server in _serverRecordings)
        for (final op in server.grabs) _GrabEntry(server, op),
    ];
    entries.sort((a, b) {
      final aStart = a.op.program?.beginsAt ?? 0;
      final bStart = b.op.program?.beginsAt ?? 0;
      return aStart.compareTo(bStart);
    });
    return entries;
  }

  List<_RuleEntry> get _allRules {
    final entries = <_RuleEntry>[
      for (final server in _serverRecordings)
        for (final rule in server.rules) _RuleEntry(server, rule),
    ];
    entries.sort((a, b) {
      final aType = a.rule.type ?? 0;
      final bType = b.rule.type ?? 0;
      // Series first (type 2), then episodes (type 4)
      final typeCompare = aType.compareTo(bType);
      if (typeCompare != 0) return typeCompare;
      return (a.rule.title ?? '').compareTo(b.rule.title ?? '');
    });
    return entries;
  }

  List<_RecordedEntry> get _allRecorded => [
    for (final server in _serverRecordings)
      for (final recording in server.recorded) _RecordedEntry(server, recording),
  ];

  Future<void> _onOpenRecorded(_RecordedEntry entry) async {
    final source = entry.server.client.liveTv;
    if (source is! LiveTvRecordedItems) return;
    if (entry.recording.failure case final failure?) {
      final remove = await showConfirmDialog(
        context,
        title: entry.recording.title,
        message: _recordingFailureText(failure),
        confirmText: t.common.delete,
      );
      if (!remove || !mounted) return;
      await (source as LiveTvRecordedItems).removeRecording(entry.recording);
      await _load();
      return;
    }
    MediaItem? item;
    try {
      item = await (source as LiveTvRecordedItems).recordingItem(entry.recording);
    } catch (e) {
      appLogger.d('Opening a finished recording failed', error: e);
    }
    if (!mounted) return;
    if (item == null) {
      showErrorSnackBar(context, t.liveTv.recordingUnavailable);
      return;
    }
    await navigateToMediaItemDetails(context, item);
  }

  Future<void> _onCancelGrab(_GrabEntry entry) async {
    final cancelled = await confirmCancelGrab(context, entry.server.client, entry.op);
    if (cancelled) await _load();
  }

  Future<void> _onRuleTap(_RuleEntry entry) async {
    final action = await showOptionPickerDialog<_RuleAction>(
      context,
      title: entry.rule.title ?? '',
      options: [
        (icon: Symbols.edit_rounded, label: t.liveTv.editRuleAction, value: _RuleAction.edit),
        (icon: Symbols.delete_rounded, label: t.common.delete, value: _RuleAction.delete),
      ],
    );
    if (!mounted) return;
    switch (action) {
      case _RuleAction.edit:
        final outcome = await editRecordingRule(context, entry.server.client, entry.rule);
        if (outcome == RecordOutcome.updated) await _load();
      case _RuleAction.delete:
        final deleted = await confirmDeleteRule(context, entry.server.client, entry.rule);
        if (deleted) await _load();
      case null:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_serverRecordings.isEmpty && _adminBlocked) {
      return Center(child: _EmptyMessage(text: t.liveTv.dvrAdminRequired));
    }
    if (_serverRecordings.isEmpty && _error != null) {
      return Center(child: _EmptyMessage(text: _error!));
    }

    final grabs = _allGrabs;
    final rules = _allRules;
    final recorded = _allRecorded;

    if (grabs.isEmpty && rules.isEmpty && recorded.isEmpty) {
      return Center(child: _EmptyMessage(text: t.liveTv.noScheduledRecordings));
    }

    return ListView(
      padding: const EdgeInsets.only(bottom: 8),
      children: [
        if (grabs.isNotEmpty)
          SettingsGroup(
            title: t.liveTv.scheduledRecordings,
            children: [
              for (var i = 0; i < grabs.length; i++)
                _GrabTile(
                  entry: grabs[i],
                  autofocus: i == 0,
                  focusNode: i == 0 ? _firstTileFocusNode : null,
                  onTap: () => _onCancelGrab(grabs[i]),
                  onNavigateUp: i == 0 ? widget.onNavigateUp : null,
                  onBack: widget.onBack,
                ),
            ],
          ),
        if (rules.isNotEmpty)
          SettingsGroup(
            title: t.liveTv.recordingRules,
            children: [
              for (var i = 0; i < rules.length; i++)
                _RuleTile(
                  entry: rules[i],
                  autofocus: grabs.isEmpty && i == 0,
                  focusNode: grabs.isEmpty && i == 0 ? _firstTileFocusNode : null,
                  onTap: () => _onRuleTap(rules[i]),
                  onNavigateUp: grabs.isEmpty && i == 0 ? widget.onNavigateUp : null,
                  onBack: widget.onBack,
                ),
            ],
          ),
        if (recorded.isNotEmpty)
          SettingsGroup(
            title: t.liveTv.finishedRecordings,
            children: [
              for (var i = 0; i < recorded.length; i++)
                _RecordedTile(
                  entry: recorded[i],
                  autofocus: grabs.isEmpty && rules.isEmpty && i == 0,
                  focusNode: grabs.isEmpty && rules.isEmpty && i == 0 ? _firstTileFocusNode : null,
                  onTap: () => _onOpenRecorded(recorded[i]),
                  onNavigateUp: grabs.isEmpty && rules.isEmpty && i == 0 ? widget.onNavigateUp : null,
                  onBack: widget.onBack,
                ),
            ],
          ),
      ],
    );
  }
}

class _EmptyMessage extends StatelessWidget {
  final String text;

  const _EmptyMessage({required this.text});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Column(
        mainAxisSize: .min,
        children: [
          AppIcon(Symbols.fiber_manual_record_rounded, size: 40, color: theme.colorScheme.onSurfaceVariant),
          const SizedBox(height: 12),
          Text(text, textAlign: TextAlign.center, style: theme.textTheme.bodyLarge),
        ],
      ),
    );
  }
}

class _GrabTile extends StatelessWidget {
  final _GrabEntry entry;
  final bool autofocus;
  final FocusNode? focusNode;
  final VoidCallback onTap;
  final VoidCallback? onNavigateUp;
  final VoidCallback? onBack;

  const _GrabTile({
    required this.entry,
    required this.autofocus,
    this.focusNode,
    required this.onTap,
    this.onNavigateUp,
    this.onBack,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final program = entry.op.program;
    final status = entry.op.status ?? 'scheduled';
    final isRecording = status == 'grabbing';
    final isError = status == 'error';

    final title = program?.displayTitle ?? entry.op.key ?? '';
    final timeStr = _formatTime(program, MediaQuery.alwaysUse24HourFormatOf(context));
    final subtitle = [
      if (timeStr.isNotEmpty) timeStr,
      if (program?.channelCallSign != null && program!.channelCallSign!.isNotEmpty) program.channelCallSign!,
    ].join(' · ');

    return FocusableWrapper(
      autofocus: autofocus,
      focusNode: focusNode,
      autoScroll: true,
      useBackgroundFocus: true,
      disableScale: true,
      onSelect: onTap,
      onNavigateUp: onNavigateUp,
      onBack: onBack,
      child: InkWell(
        canRequestFocus: false,
        onTap: onTap,
        child: Container(
          color: isRecording ? airingFill(context) : null,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: .start,
                  children: [
                    Text(
                      title,
                      style: theme.textTheme.bodyLarge?.copyWith(fontWeight: .w500),
                      maxLines: 1,
                      overflow: .ellipsis,
                    ),
                    if (subtitle.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        subtitle,
                        style: theme.textTheme.bodySmall?.copyWith(color: tokens(context).textMuted),
                        maxLines: 1,
                        overflow: .ellipsis,
                      ),
                    ],
                  ],
                ),
              ),
              if (isRecording)
                StatusPill(label: t.liveTv.recordingInProgress, color: Colors.red)
              else if (isError)
                StatusPill(label: t.common.error, color: theme.colorScheme.error),
            ],
          ),
        ),
      ),
    );
  }

  String _formatTime(LiveTvProgram? program, bool is24Hour) {
    if (program == null) return '';
    final start = program.startTime;
    final end = program.endTime;
    if (start == null) return '';
    final clock = formatClockTime(start, is24Hour: is24Hour);
    final dayLabel = formatRelativeDayLabel(start);
    final duration = end != null ? formatDurationTextual(end.difference(start).inMilliseconds) : '';
    return [dayLabel, clock, if (duration.isNotEmpty) duration].join(' · ');
  }
}

String _recordingFailureText(String failure) => switch (failure) {
  'missed' => t.liveTv.recordingMissed,
  'channel unavailable' => t.liveTv.recordingChannelUnavailable,
  _ => t.liveTv.recordingNothingSaved,
};

class _RecordedTile extends StatelessWidget {
  final _RecordedEntry entry;
  final bool autofocus;
  final FocusNode? focusNode;
  final VoidCallback onTap;
  final VoidCallback? onNavigateUp;
  final VoidCallback? onBack;

  const _RecordedTile({
    required this.entry,
    required this.autofocus,
    this.focusNode,
    required this.onTap,
    this.onNavigateUp,
    this.onBack,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final r = entry.recording;
    final at = r.recordedAt;
    final subtitle = [
      ?r.subtitle,
      if (r.failure case final failure?) _recordingFailureText(failure),
      if (at != null) formatRelativeDayLabel(at.toLocal()),
      if (r.channelName != null && r.channelName!.isNotEmpty) r.channelName!,
    ].join(' · ');
    return FocusableWrapper(
      autofocus: autofocus,
      focusNode: focusNode,
      autoScroll: true,
      useBackgroundFocus: true,
      disableScale: true,
      onSelect: onTap,
      onNavigateUp: onNavigateUp,
      onBack: onBack,
      child: InkWell(
        canRequestFocus: false,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Column(
            crossAxisAlignment: .start,
            children: [
              Text(
                r.title,
                style: theme.textTheme.bodyLarge?.copyWith(fontWeight: .w500),
                maxLines: 1,
                overflow: .ellipsis,
              ),
              if (subtitle.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  subtitle,
                  style: theme.textTheme.bodySmall?.copyWith(color: tokens(context).textMuted),
                  maxLines: 1,
                  overflow: .ellipsis,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _RuleTile extends StatelessWidget {
  final _RuleEntry entry;
  final bool autofocus;
  final FocusNode? focusNode;
  final VoidCallback onTap;
  final VoidCallback? onNavigateUp;
  final VoidCallback? onBack;

  const _RuleTile({
    required this.entry,
    required this.autofocus,
    this.focusNode,
    required this.onTap,
    this.onNavigateUp,
    this.onBack,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final rule = entry.rule;
    final title = rule.title ?? '';
    final isSeries = rule.type == 2;
    final subtitleParts = <String>[
      if (isSeries) t.liveTv.recordSeries else t.liveTv.recordEpisode,
      if (rule.airingsType != null && rule.airingsType!.isNotEmpty) rule.airingsType!,
      if (rule.grabOperations.isNotEmpty) t.liveTv.recordingsCount(count: rule.grabOperations.length.toString()),
    ];

    return FocusableWrapper(
      autofocus: autofocus,
      focusNode: focusNode,
      autoScroll: true,
      useBackgroundFocus: true,
      disableScale: true,
      onSelect: onTap,
      onNavigateUp: onNavigateUp,
      onBack: onBack,
      child: InkWell(
        canRequestFocus: false,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Column(
            crossAxisAlignment: .start,
            children: [
              Text(
                title,
                style: theme.textTheme.bodyLarge?.copyWith(fontWeight: .w500),
                maxLines: 1,
                overflow: .ellipsis,
              ),
              if (subtitleParts.isNotEmpty) ...[
                const SizedBox(height: 2),
                Text(
                  subtitleParts.join(' · '),
                  style: theme.textTheme.bodySmall?.copyWith(color: tokens(context).textMuted),
                  maxLines: 1,
                  overflow: .ellipsis,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
