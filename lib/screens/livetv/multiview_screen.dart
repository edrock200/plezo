import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:material_symbols_icons/symbols.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../../focus/focusable_text_field.dart';
import '../../focus/focusable_wrapper.dart';
import '../../i18n/strings.g.dart';
import '../../media/ids.dart';
import '../../media/live_tv_support.dart';
import '../../models/livetv_channel.dart';
import '../../providers/multi_server_provider.dart';
import '../../services/iptv/iptv_client.dart';
import '../../services/iptv/iptv_store.dart';
import '../../services/iptv/multiview/multiview_backend.dart';
import '../../services/iptv/multiview/multiview_controller.dart';
import '../../utils/app_logger.dart';
import '../../utils/orientation_helper.dart';
import '../../widgets/app_icon.dart';
import 'tabs/channels_tab.dart' show ChannelLogo;

/// Whether the multiview can be offered for [channels]: the platform has its players and at
/// least one channel comes from an IPTV source.
bool canOfferIptvMultiview(MultiServerProvider multiServer, Iterable<LiveTvChannel> channels) =>
    MultiviewBackend.isSupported && iptvMultiviewChannels(multiServer, channels).isNotEmpty;

/// The IPTV channels among [channels] (the multiview plays IPTV only).
List<LiveTvChannel> iptvMultiviewChannels(MultiServerProvider multiServer, Iterable<LiveTvChannel> channels) => [
  for (final c in channels)
    if (c.serverId != null && multiServer.getClientForServer(ServerId(c.serverId!)) is IptvClient) c,
];

/// Open the multiview over [channels] (IPTV ones are kept), with [first] in the first box.
Future<void> openIptvMultiview({
  required NavigatorState navigator,
  required MultiServerProvider multiServer,
  required List<LiveTvChannel> channels,
  LiveTvChannel? first,
}) async {
  final iptv = iptvMultiviewChannels(multiServer, channels);
  if (iptv.isEmpty || !MultiviewBackend.isSupported) return;
  appLogger.i('[iptv] multiview opened channels=${iptv.length} first=${first == null ? 'none' : 'set'}');
  await navigator.push(
    MaterialPageRoute<void>(
      builder: (_) => MultiviewScreen(
        channels: iptv,
        initial: [first],
        resolve: (channel) => resolveIptvMultiviewStream(multiServer, channel),
        nowTitle: (channel) => iptvNowTitle(multiServer, channel),
      ),
    ),
  );
}

/// The live address and headers of an IPTV [channel], or null.
Future<MultiviewStream?> resolveIptvMultiviewStream(MultiServerProvider multiServer, LiveTvChannel channel) async {
  final serverId = channel.serverId;
  if (serverId == null) return null;
  final client = multiServer.getClientForServer(ServerId(serverId));
  if (client is! IptvClient) return null;
  final session = await client.liveTv.startPlayback(channel.key);
  if (session == null) return null;
  final url = await session.streamUrlAt();
  if (url == null) return null;
  final headers = session is LiveTvStreamHeaders
      ? (session as LiveTvStreamHeaders).streamHeaders
      : const <String, String>{};
  return (url: url, headers: headers);
}

/// What is on [channel] now, or null.
Future<String?> iptvNowTitle(MultiServerProvider multiServer, LiveTvChannel channel) async {
  final serverId = channel.serverId;
  if (serverId == null) return null;
  final client = multiServer.getClientForServer(ServerId(serverId));
  if (client is! IptvClient) return null;
  final IptvProgramme? now = (await client.nowNext(channel.key)).now;
  if (now == null) return null;
  return now.subTitle == null ? now.title : '${now.title}: ${now.subTitle}';
}

/// Two or four IPTV channels at once. Each box picks its own channel; the box with focus plays
/// its sound and the others stay muted.
class MultiviewScreen extends StatefulWidget {
  const MultiviewScreen({
    super.key,
    required this.channels,
    required this.resolve,
    this.initial = const [],
    this.nowTitle,
    this.backend,
    this.layout = MultiviewLayout.four,
  });

  final List<LiveTvChannel> channels;
  final List<LiveTvChannel?> initial;
  final MultiviewStreamResolver resolve;
  final Future<String?> Function(LiveTvChannel channel)? nowTitle;

  /// The tile players; the native ones unless a test passes its own.
  final MultiviewBackend? backend;
  final MultiviewLayout layout;

  @override
  State<MultiviewScreen> createState() => _MultiviewScreenState();
}

class _MultiviewScreenState extends State<MultiviewScreen> {
  late final MultiviewController _controller;
  final _tileNodes = List.generate(MultiviewController.maxTiles, (i) => FocusNode(debugLabel: 'Multiview:Tile$i'));
  final _layoutNode = FocusNode(debugLabel: 'Multiview:Layout');
  final _closeNode = FocusNode(debugLabel: 'Multiview:Close');
  final Map<String, ({DateTime at, Future<String?> title})> _nowTitles = {};
  bool _pickerOpen = false;
  late final AppLifecycleListener _lifecycle;

  @override
  void initState() {
    super.initState();
    _controller = MultiviewController(
      backend: widget.backend ?? NativeMultiviewBackend(),
      resolve: widget.resolve,
      startLayout: widget.layout,
      initial: widget.initial,
    )..addListener(_onChanged);
    _lifecycle = AppLifecycleListener(
      onHide: () => unawaited(_controller.suspend()),
      onShow: () => unawaited(_controller.resume()),
    );
    unawaited(_controller.start());
    unawaited(WakelockPlus.enable().catchError((_) {}));
    OrientationHelper.setLandscapeOrientation();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _tileNodes[0].requestFocus();
      if (_controller.tile(0).channel == null) unawaited(_pick(0));
    });
  }

  void _onChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _controller.removeListener(_onChanged);
    _controller.dispose();
    for (final n in _tileNodes) {
      n.dispose();
    }
    _layoutNode.dispose();
    _closeNode.dispose();
    unawaited(WakelockPlus.disable().catchError((_) {}));
    unawaited(OrientationHelper.restoreSystemUI().catchError((_) {}));
    unawaited(OrientationHelper.restoreDefaultOrientations().catchError((_) {}));
    super.dispose();
  }

  Future<String?> _nowTitleOf(LiveTvChannel channel) {
    final lookup = widget.nowTitle;
    if (lookup == null) return Future.value(null);
    final key = '${channel.serverId}\u0000${channel.key}';
    final cached = _nowTitles[key];
    if (cached != null && DateTime.now().difference(cached.at) < const Duration(minutes: 1)) return cached.title;
    final title = lookup(channel).catchError((_) => null);
    _nowTitles[key] = (at: DateTime.now(), title: title);
    return title;
  }

  Future<void> _pick(int index) async {
    if (_pickerOpen) return;
    _pickerOpen = true;
    _controller.focus(index);
    final current = _controller.tile(index).channel;
    final choice = await showGeneralDialog<_PickerChoice>(
      context: context,
      barrierDismissible: true,
      barrierLabel: t.liveTv.multiviewChooseChannel,
      barrierColor: Colors.black38,
      pageBuilder: (context, _, _) => _MultiviewChannelPicker(
        channels: widget.channels,
        current: current,
        canRemove: current != null,
        nowTitle: _nowTitleOf,
      ),
    );
    _pickerOpen = false;
    if (!mounted) return;
    _tileNodes[index].requestFocus();
    switch (choice) {
      case _PickChannel(:final channel):
        await _controller.setChannel(index, channel);
      case _RemoveChannel():
        await _controller.clear(index);
      case null:
        break;
    }
  }

  /// Channel± in a box: the next or previous channel of the list.
  Future<void> _step(int index, int delta) async {
    final channels = widget.channels;
    if (channels.isEmpty) return;
    final current = _controller.tile(index).channel;
    final at = current == null
        ? -1
        : channels.indexWhere((c) => c.serverId == current.serverId && c.key == current.key);
    final next = ((at < 0 ? 0 : at + delta) % channels.length + channels.length) % channels.length;
    await _controller.setChannel(index, channels[next]);
  }

  Future<void> _toggleLayout() async {
    final next = _controller.layout == MultiviewLayout.four ? MultiviewLayout.two : MultiviewLayout.four;
    appLogger.i('[iptv] multiview layout ${next.tiles}');
    await _controller.setLayout(next);
  }

  void _close() => Navigator.of(context).maybePop();

  void _move(int index, MultiviewDirection direction) {
    final next = MultiviewController.neighbour(_controller.layout, index, direction);
    if (next != null) {
      _tileNodes[next].requestFocus();
    } else if (direction == MultiviewDirection.up) {
      _layoutNode.requestFocus();
    }
  }

  KeyEventResult _onTileKey(int index, KeyEvent event) {
    final key = event.logicalKey;
    final actionable = event is KeyDownEvent || event is KeyRepeatEvent;
    if (key == LogicalKeyboardKey.channelUp || key == LogicalKeyboardKey.pageUp) {
      if (actionable) unawaited(_step(index, 1));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.channelDown || key == LogicalKeyboardKey.pageDown) {
      if (actionable) unawaited(_step(index, -1));
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.contextMenu || key == LogicalKeyboardKey.keyM) {
      if (event is KeyDownEvent) unawaited(_pick(index));
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final layout = _controller.layout;
    return PopScope(
      child: Scaffold(
        backgroundColor: Colors.black,
        body: SafeArea(
          child: Column(
            children: [
              _toolbar(context),
              Expanded(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                  child: layout == MultiviewLayout.two
                      ? Row(children: [for (var i = 0; i < 2; i++) Expanded(child: _tile(context, i))])
                      : Column(
                          children: [
                            for (var row = 0; row < 2; row++)
                              Expanded(
                                child: Row(
                                  children: [
                                    for (var col = 0; col < 2; col++) Expanded(child: _tile(context, row * 2 + col)),
                                  ],
                                ),
                              ),
                          ],
                        ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _toolbar(BuildContext context) {
    final four = _controller.layout == MultiviewLayout.four;
    Widget button(
      FocusNode node,
      IconData icon,
      String label,
      VoidCallback onPressed, {
      FocusNode? left,
      FocusNode? right,
    }) => FocusableWrapper(
      focusNode: node,
      useBackgroundFocus: true,
      disableScale: true,
      onSelect: onPressed,
      onNavigateLeft: left == null ? null : () => left.requestFocus(),
      onNavigateRight: right == null ? null : () => right.requestFocus(),
      onNavigateDown: () => _tileNodes[_controller.focusedIndex].requestFocus(),
      onBack: _close,
      child: TextButton.icon(
        onPressed: onPressed,
        style: TextButton.styleFrom(foregroundColor: Colors.white),
        icon: AppIcon(icon, size: 20),
        label: Text(label),
      ),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 8, 4),
      child: Row(
        children: [
          Expanded(
            child: Text(
              t.liveTv.multiview,
              style: Theme.of(context).textTheme.titleMedium?.copyWith(color: Colors.white),
            ),
          ),
          button(
            _layoutNode,
            four ? Symbols.splitscreen_vertical_add_rounded : Symbols.grid_view_rounded,
            four ? t.liveTv.multiviewTwo : t.liveTv.multiviewFour,
            () => unawaited(_toggleLayout()),
            right: _closeNode,
          ),
          button(_closeNode, Symbols.close_rounded, t.liveTv.multiviewClose, _close, left: _layoutNode),
        ],
      ),
    );
  }

  Widget _tile(BuildContext context, int index) {
    final tile = _controller.tile(index);
    final focused = index == _controller.focusedIndex;
    final sound = index == _controller.audioIndex;
    final theme = Theme.of(context);
    final channel = tile.channel;
    return Padding(
      padding: const EdgeInsets.all(4),
      child: FocusableWrapper(
        focusNode: _tileNodes[index],
        disableScale: true,
        borderRadius: 8,
        semanticLabel: channel?.displayName ?? t.liveTv.multiviewChooseChannel,
        onFocusChange: (has) {
          if (has) _controller.focus(index);
        },
        onSelect: () => unawaited(_pick(index)),
        onKeyEvent: (_, event) => _onTileKey(index, event),
        onNavigateLeft: () => _move(index, MultiviewDirection.left),
        onNavigateRight: () => _move(index, MultiviewDirection.right),
        onNavigateUp: () => _move(index, MultiviewDirection.up),
        onNavigateDown: () => _move(index, MultiviewDirection.down),
        onBack: _close,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          // A tap gives the box focus (and its sound); a tap on the box with focus picks its channel.
          onTap: () {
            if (focused && _tileNodes[index].hasFocus) {
              unawaited(_pick(index));
            } else {
              _tileNodes[index].requestFocus();
            }
          },
          onLongPress: () => unawaited(_pick(index)),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            decoration: BoxDecoration(
              color: const Color(0xFF111111),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: focused ? theme.colorScheme.primary : Colors.white12, width: focused ? 3 : 1),
            ),
            clipBehavior: Clip.antiAlias,
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (tile.textureId case final textureId?)
                  Center(
                    child: AspectRatio(
                      aspectRatio: tile.aspectRatio,
                      child: Texture(textureId: textureId, filterQuality: FilterQuality.low),
                    ),
                  ),
                if (channel == null) _emptyHint(theme) else _status(theme, index, tile),
                if (channel != null) _label(theme, channel, sound),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _emptyHint(ThemeData theme) => Center(
    child: Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        const AppIcon(Symbols.add_rounded, color: Colors.white70, size: 40),
        const SizedBox(height: 8),
        Text(t.liveTv.multiviewChooseChannel, style: theme.textTheme.titleSmall?.copyWith(color: Colors.white70)),
      ],
    ),
  );

  Widget _status(ThemeData theme, int index, MultiviewTile tile) {
    switch (tile.status) {
      case MultiviewTileStatus.loading:
        return const Center(child: CircularProgressIndicator());
      case MultiviewTileStatus.reconnecting:
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const CircularProgressIndicator(),
              const SizedBox(height: 8),
              Text(t.liveTv.multiviewReconnecting, style: theme.textTheme.bodyMedium?.copyWith(color: Colors.white70)),
            ],
          ),
        );
      case MultiviewTileStatus.failed:
        return Center(
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const AppIcon(Symbols.signal_disconnected_rounded, color: Colors.white70, size: 32),
                const SizedBox(height: 8),
                Text(
                  t.liveTv.multiviewFailed,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(color: Colors.white70),
                ),
                TextButton(onPressed: () => unawaited(_controller.retry(index)), child: Text(t.liveTv.multiviewRetry)),
              ],
            ),
          ),
        );
      case MultiviewTileStatus.playing:
      case MultiviewTileStatus.empty:
        return const SizedBox.shrink();
    }
  }

  Widget _label(ThemeData theme, LiveTvChannel channel, bool sound) => Positioned(
    left: 0,
    right: 0,
    bottom: 0,
    child: DecoratedBox(
      decoration: const BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.bottomCenter,
          end: Alignment.topCenter,
          colors: [Colors.black87, Colors.transparent],
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 16, 10, 8),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    [if (channel.number case final n? when n.isNotEmpty) n, channel.displayName].join('  '),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(color: Colors.white),
                  ),
                  FutureBuilder<String?>(
                    future: _nowTitleOf(channel),
                    builder: (context, snap) => snap.data == null
                        ? const SizedBox.shrink()
                        : Text(
                            snap.data!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(color: Colors.white70),
                          ),
                  ),
                ],
              ),
            ),
            if (sound)
              Tooltip(
                message: t.liveTv.multiviewSound,
                child: const AppIcon(Symbols.volume_up_rounded, color: Colors.white, size: 20),
              ),
          ],
        ),
      ),
    ),
  );
}

sealed class _PickerChoice {
  const _PickerChoice();
}

final class _PickChannel extends _PickerChoice {
  const _PickChannel(this.channel);
  final LiveTvChannel channel;
}

final class _RemoveChannel extends _PickerChoice {
  const _RemoveChannel();
}

/// The channel list of one box: a search field, "Remove channel" for a box that has one, and
/// every IPTV channel with what is on now.
class _MultiviewChannelPicker extends StatefulWidget {
  const _MultiviewChannelPicker({
    required this.channels,
    required this.current,
    required this.canRemove,
    required this.nowTitle,
  });

  final List<LiveTvChannel> channels;
  final LiveTvChannel? current;
  final bool canRemove;
  final Future<String?> Function(LiveTvChannel channel) nowTitle;

  @override
  State<_MultiviewChannelPicker> createState() => _MultiviewChannelPickerState();
}

class _MultiviewChannelPickerState extends State<_MultiviewChannelPicker> {
  static const rowHeight = 64.0;
  final _search = TextEditingController();
  final _searchNode = FocusNode(debugLabel: 'MultiviewPicker:Search');
  final _removeNode = FocusNode(debugLabel: 'MultiviewPicker:Remove');
  final List<FocusNode> _rows = [];
  late List<LiveTvChannel> _shown = widget.channels;
  late final ScrollController _scroll;

  int get _currentIndex {
    final current = widget.current;
    if (current == null) return 0;
    final i = _shown.indexWhere((c) => c.serverId == current.serverId && c.key == current.key);
    return i < 0 ? 0 : i;
  }

  @override
  void initState() {
    super.initState();
    _scroll = ScrollController(initialScrollOffset: (_currentIndex - 3).clamp(0, 1 << 30) * rowHeight);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_shown.isNotEmpty) {
        _row(_currentIndex).requestFocus();
      } else {
        _searchNode.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _search.dispose();
    _searchNode.dispose();
    _removeNode.dispose();
    _scroll.dispose();
    for (final n in _rows) {
      n.dispose();
    }
    super.dispose();
  }

  FocusNode _row(int i) {
    while (_rows.length <= i) {
      _rows.add(FocusNode(debugLabel: 'MultiviewPicker:Row${_rows.length}'));
    }
    return _rows[i];
  }

  void _filter(String query) {
    final q = query.trim().toLowerCase();
    setState(() {
      _shown = q.isEmpty
          ? widget.channels
          : [
              for (final c in widget.channels)
                if (c.displayName.toLowerCase().contains(q) || (c.number ?? '') == q) c,
            ];
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _close([_PickerChoice? choice]) => Navigator.of(context).pop(choice);

  FocusNode? get _firstBelowSearch => widget.canRemove ? _removeNode : _firstVisibleRow;

  /// Rows out of view are not built and take no focus.
  FocusNode? get _firstVisibleRow {
    if (_shown.isEmpty) return null;
    final top = _scroll.hasClients ? (_scroll.offset / rowHeight).ceil() : 0;
    return _row(top.clamp(0, _shown.length - 1));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Align(
      alignment: Alignment.centerRight,
      child: Material(
        color: Colors.black.withValues(alpha: 0.9),
        child: SizedBox(
          width: 420,
          height: double.infinity,
          child: SafeArea(
            left: false,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                  child: Text(
                    t.liveTv.multiviewChooseChannel,
                    style: theme.textTheme.titleMedium?.copyWith(color: Colors.white),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: FocusableTextFormField(
                    controller: _search,
                    focusNode: _searchNode,
                    decoration: InputDecoration(
                      hintText: t.liveTv.searchChannels,
                      prefixIcon: const Icon(Icons.search),
                      isDense: true,
                    ),
                    onChanged: _filter,
                    onBack: _close,
                    onNavigateDown: () => _firstBelowSearch?.requestFocus(),
                  ),
                ),
                if (widget.canRemove)
                  FocusableWrapper(
                    focusNode: _removeNode,
                    useBackgroundFocus: true,
                    disableScale: true,
                    onSelect: () => _close(const _RemoveChannel()),
                    onNavigateUp: () => _searchNode.requestFocus(),
                    onNavigateDown: () => _firstVisibleRow?.requestFocus(),
                    onBack: _close,
                    child: ListTile(
                      leading: const AppIcon(Symbols.remove_circle_outline_rounded, color: Colors.white70),
                      title: Text(t.liveTv.multiviewRemoveChannel, style: const TextStyle(color: Colors.white)),
                      onTap: () => _close(const _RemoveChannel()),
                    ),
                  ),
                Expanded(
                  child: _shown.isEmpty
                      ? Center(
                          child: Text(t.liveTv.multiviewNoChannels, style: const TextStyle(color: Colors.white70)),
                        )
                      : ListView.builder(
                          controller: _scroll,
                          itemCount: _shown.length,
                          itemExtent: rowHeight,
                          itemBuilder: _buildRow,
                        ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildRow(BuildContext context, int i) {
    final theme = Theme.of(context);
    final channel = _shown[i];
    final current = widget.current;
    final isCurrent = current != null && channel.serverId == current.serverId && channel.key == current.key;
    return FocusableWrapper(
      focusNode: _row(i),
      useBackgroundFocus: true,
      disableScale: true,
      autoScroll: true,
      onSelect: () => _close(_PickChannel(channel)),
      onNavigateUp: i > 0
          ? () => _row(i - 1).requestFocus()
          : () => (widget.canRemove ? _removeNode : _searchNode).requestFocus(),
      onNavigateDown: i < _shown.length - 1 ? () => _row(i + 1).requestFocus() : null,
      onNavigateRight: _searchNode.requestFocus,
      onBack: _close,
      child: InkWell(
        onTap: () => _close(_PickChannel(channel)),
        child: Container(
          color: isCurrent ? Colors.white.withValues(alpha: 0.08) : null,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Row(
            children: [
              SizedBox(
                width: 44,
                child: Text(
                  channel.number ?? '',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleSmall?.copyWith(color: Colors.white),
                ),
              ),
              const SizedBox(width: 8),
              ChannelLogo(channel: channel, size: 44),
              const SizedBox(width: 10),
              Expanded(
                child: FutureBuilder<String?>(
                  future: widget.nowTitle(channel),
                  builder: (context, snap) => Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        channel.displayName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(color: Colors.white),
                      ),
                      if (snap.data case final title?)
                        Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(color: Colors.white70),
                        ),
                    ],
                  ),
                ),
              ),
              if (isCurrent) const AppIcon(Symbols.play_arrow_rounded, color: Colors.white, size: 20),
            ],
          ),
        ),
      ),
    );
  }
}
