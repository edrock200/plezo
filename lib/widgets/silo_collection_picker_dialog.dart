import 'dart:async';

import 'package:flutter/material.dart';
import 'package:material_symbols_icons/symbols.dart';

import '../focus/key_event_utils.dart';
import '../i18n/strings.g.dart';
import '../services/silo/silo_personal_collections.dart';
import '../utils/app_logger.dart';
import '../utils/dialogs.dart';
import '../utils/error_message_utils.dart';
import '../utils/library_refresh_notifier.dart';
import '../utils/snackbar_helper.dart';
import 'app_icon.dart';
import 'dialog_action_button.dart';
import 'focusable_list_tile.dart';
import 'scroll_ink_boundary.dart';

/// The profile's own Silo collections, each checked when it holds the title
/// (Silo Android #1386). A press adds or removes it; the picker stays open so
/// several can be changed.
class SiloCollectionPickerDialog extends StatefulWidget {
  final SiloPersonalCollections collections;
  final String contentId;

  const SiloCollectionPickerDialog({super.key, required this.collections, required this.contentId});

  @override
  State<SiloCollectionPickerDialog> createState() => _SiloCollectionPickerDialogState();
}

class _SiloCollectionPickerDialogState extends State<SiloCollectionPickerDialog> {
  final _createFocusNode = FocusNode(debugLabel: 'SiloCollectionCreate');
  List<SiloPersonalCollection> _rows = const [];
  bool _loading = true;
  Object? _loadError;

  /// The row being saved ('' while one is created). Presses wait for it, but
  /// the rows stay enabled so the remote keeps its focus.
  String? _saving;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _createFocusNode.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _loadError = null;
    });
    try {
      final rows = await widget.collections.load(widget.contentId);
      if (mounted) setState(() => _rows = rows);
    } catch (e) {
      appLogger.w('Silo collections could not be read', error: e);
      if (mounted) setState(() => _loadError = e);
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _toggle(SiloPersonalCollection row) async {
    if (_loading || _saving != null) return;
    setState(() => _saving = row.id);
    await _write(row, row.contains != true);
    if (mounted) setState(() => _saving = null);
  }

  Future<void> _write(SiloPersonalCollection row, bool member) async {
    try {
      await widget.collections.setMembership(row.id, widget.contentId, member: member);
      LibraryRefreshNotifier().notifyCollectionsChanged();
      if (!mounted) return;
      setState(() => _rows = [for (final r in _rows) r.id == row.id ? r.withMembership(member) : r]);
    } catch (e) {
      appLogger.w('Silo collection change failed', error: e);
      if (!mounted) return;
      _showError(e, member ? t.collections.errorAddingToCollection : t.collections.removeFromCollectionFailed);
      // The answer may be all that was lost: show what the server has.
      await _load();
    }
  }

  Future<void> _create() async {
    if (_loading || _saving != null || _loadError != null) return;
    final name = (await showTextInputDialog(
      context,
      title: t.common.createNew,
      labelText: t.collections.collectionName,
      hintText: t.collections.enterCollectionName,
    ))?.trim();
    if (name == null || name.isEmpty || !mounted) return;
    setState(() => _saving = '');
    try {
      final created = await widget.collections.create(name);
      if (!mounted) return;
      // Listed before the title is added, so a failed add is retried alone.
      setState(() => _rows = [created, ..._rows]);
      await _write(created, true);
    } catch (e) {
      appLogger.w('Silo collection could not be created', error: e);
      if (mounted) {
        _showError(e, t.collections.errorAddingToCollection);
        await _load();
      }
    }
    if (mounted) setState(() => _saving = null);
  }

  void _showError(Object error, String message) =>
      showErrorSnackBar(context, '$message: ${localizedErrorReason(error)}');

  Widget _leading(SiloPersonalCollection row) {
    if (_saving == row.id) return _spinner;
    return AppIcon(row.contains == true ? Symbols.check_circle_rounded : Symbols.collections_rounded, fill: 1);
  }

  static const _spinner = SizedBox.square(dimension: 24, child: CircularProgressIndicator(strokeWidth: 2));

  @override
  Widget build(BuildContext context) {
    return Focus(
      onKeyEvent: (_, event) => handleBackKeyNavigation(context, event),
      child: AlertDialog(
        title: Text(t.siloCollections.addToCollection),
        content: SizedBox(
          width: double.maxFinite,
          child: ScrollInkBoundary(
            child: ListView(
              shrinkWrap: true,
              children: [
                FocusableListTile(
                  focusNode: _createFocusNode,
                  autofocus: true,
                  leading: _saving == '' ? _spinner : const AppIcon(Symbols.add_rounded, fill: 1),
                  title: Text(t.common.createNew),
                  onTap: _create,
                ),
                for (final row in _rows)
                  FocusableListTile(
                    key: ValueKey(row.id),
                    leading: _leading(row),
                    title: Text(row.name),
                    subtitle: row.itemCount == null ? null : Text(t.playlists.itemCount(count: row.itemCount!)),
                    onTap: () => _toggle(row),
                  ),
                if (_loadError case final error?)
                  FocusableListTile(
                    leading: const AppIcon(Symbols.refresh_rounded, fill: 1),
                    title: Text(t.common.retry),
                    subtitle: Text(localizedErrorReason(error)),
                    onTap: _loading ? null : _load,
                  )
                else if (_loading && _rows.isEmpty)
                  const Padding(
                    padding: .all(16),
                    child: Center(child: CircularProgressIndicator()),
                  )
                else if (_rows.isEmpty)
                  Padding(
                    padding: const .all(16),
                    child: Text(t.libraries.noCollections, textAlign: TextAlign.center),
                  ),
              ],
            ),
          ),
        ),
        actions: [DialogActionButton(onPressed: () => Navigator.pop(context), label: t.common.close)],
      ),
    );
  }
}
