import 'package:flutter/material.dart';

import '../focus/focusable_button.dart';
import '../i18n/strings.g.dart';
import '../services/silo/silo_episode_range.dart';

/// The description of a Silo multi-episode video (S12E15-E16) with a tab per
/// episode when their descriptions differ (Silo Android #1098): choosing a tab
/// shows that episode's title and description. Phone and desktop show the
/// tabs above the text, as Silo's phone app does; every tab is a
/// [FocusableButton], so a D-pad moves along them with left and right.
///
/// The first tab is the row's own episode, whose title the page already
/// shows, so its title line is left out.
class SiloEpisodePartsView extends StatefulWidget {
  final SiloEpisodeRange range;
  final TextStyle? textStyle;

  /// Up from a tab (the page's action row).
  final VoidCallback? onNavigateUp;

  /// Down from a tab (the section below).
  final VoidCallback? onNavigateDown;

  /// The first tab's node, owned by the page, so focus moving into the
  /// overview lands on the tabs.
  final FocusNode? firstFocusNode;

  const SiloEpisodePartsView({
    super.key,
    required this.range,
    this.textStyle,
    this.onNavigateUp,
    this.onNavigateDown,
    this.firstFocusNode,
  });

  @override
  State<SiloEpisodePartsView> createState() => _SiloEpisodePartsViewState();
}

class _SiloEpisodePartsViewState extends State<SiloEpisodePartsView> {
  int _selected = 0;
  late List<FocusNode> _nodes;

  @override
  void initState() {
    super.initState();
    _nodes = _makeNodes();
  }

  List<FocusNode> _makeNodes() => [
    for (var i = 0; i < widget.range.parts.length; i++) FocusNode(debugLabel: 'silo_episode_part_$i'),
  ];

  FocusNode _nodeAt(int i) => i == 0 && widget.firstFocusNode != null ? widget.firstFocusNode! : _nodes[i];

  @override
  void didUpdateWidget(covariant SiloEpisodePartsView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Another range opens at its first tab.
    if (oldWidget.range.start != widget.range.start ||
        oldWidget.range.end != widget.range.end ||
        oldWidget.range.parts.length != widget.range.parts.length) {
      for (final node in _nodes) {
        node.dispose();
      }
      _nodes = _makeNodes();
      _selected = 0;
    }
  }

  @override
  void dispose() {
    for (final node in _nodes) {
      node.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final parts = widget.range.parts;
    final selected = parts[_selected.clamp(0, parts.length - 1)];
    final overview = selected.overview;
    final title = _selected == 0 ? null : selected.title;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: Row(
            children: [
              for (var i = 0; i < parts.length; i++)
                Padding(
                  padding: EdgeInsets.only(right: i == parts.length - 1 ? 0 : 8),
                  child: Semantics(
                    label: parts[i].title == null
                        ? null
                        : t.discover.episodePartSpoken(episode: parts[i].number.toString(), title: parts[i].title!),
                    excludeSemantics: parts[i].title != null,
                    selected: i == _selected,
                    button: true,
                    child: FocusableButton(
                      key: ValueKey('silo_episode_part_$i'),
                      focusNode: _nodeAt(i),
                      onPressed: () => setState(() => _selected = i),
                      onNavigateUp: widget.onNavigateUp,
                      onNavigateDown: widget.onNavigateDown,
                      onNavigateLeft: i == 0 ? () {} : () => _nodeAt(i - 1).requestFocus(),
                      onNavigateRight: i == parts.length - 1 ? () {} : () => _nodeAt(i + 1).requestFocus(),
                      child: ChoiceChip(
                        label: Text(t.discover.episodePartCode(episode: parts[i].number.toString())),
                        selected: i == _selected,
                        showCheckmark: false,
                        onSelected: (_) => setState(() => _selected = i),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (title != null) ...[
          Text(title, style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
        ],
        if (overview != null && overview.isNotEmpty) Text(overview, style: widget.textStyle),
      ],
    );
  }
}

/// The full-information sheet's text for a multi-episode video whose
/// descriptions differ: each episode's code and title, then its description,
/// so the sheet's paging reaches every one (the sheet is a single focus stop,
/// so it lists the episodes rather than offering tabs).
String siloEpisodePartsSheetText(SiloEpisodeRange range) {
  final blocks = <String>[];
  for (final part in range.parts) {
    final code = t.discover.episodePartCode(episode: part.number.toString());
    final head = part.title == null ? code : '$code · ${part.title}';
    final overview = part.overview;
    blocks.add(overview == null || overview.isEmpty ? head : '$head\n$overview');
  }
  return blocks.join('\n\n');
}
