import '../../media/media_backend.dart';
import '../../media/media_item.dart';

/// Library-scoped title pages (Silo's `catalog.scope_versions_to_library`).
///
/// With that server setting on, a title opened inside a library lists only
/// that library's versions: Silo's apps send the library as `library_id` on
/// `GET /catalog/items/{id}` and on that title's season and episode reads.
/// A title opens in a library when it was picked on that library's page (its
/// grid, its rows except a collection's, and a row's Explore all page) or on
/// a Home row whose section names one library (`library_id`, silo-server
/// #5758; Silo Android 801955b20, Silo's Roku app 1c47941 / bc1f5b9). Home's
/// own row pages, collection pages, search and everything else open titles
/// in no library, as before.
///
/// The card carries the library in its raw map ([openLibraryKey]); the detail
/// page opens a scope for its id ([SiloLibraryScopes.open]) while it shows,
/// and every read of that title, its seasons and its episodes goes out with
/// the library while the scope is open. The watch state (`GET /watch/{id}`)
/// is never narrowed by the server, so the Version menu and Auto offer only
/// the files the scoped reads listed ([narrowVersions]).
abstract final class SiloLibraryScope {
  /// Raw key of a Silo card picked inside one library: that library's
  /// server-local id. Only titles carry it, never collections.
  static const openLibraryKey = 'plezy_silo_open_library_id';

  /// The library [item]'s detail page opens in, or null (no library).
  static String? openLibraryOf(MediaItem item) {
    if (item.backend != MediaBackend.silo) return null;
    final value = item.raw?[openLibraryKey];
    return value is String && value.isNotEmpty ? value : null;
  }

  /// [item] opening in [libraryId] (unchanged when it is null or empty).
  static MediaItem openIn(MediaItem item, String? libraryId) {
    if (libraryId == null || libraryId.isEmpty || item.backend != MediaBackend.silo) return item;
    return item.copyWith(raw: {...?item.raw, openLibraryKey: libraryId});
  }

  /// A version (a watch-state or catalog `versions`/`files` entry) playback
  /// can start: it has a file id and the server did not mark it unreadable.
  static bool canStart(Map<String, dynamic> version) {
    final id = version['file_id']?.toString();
    return id != null && id.isNotEmpty && version['unreadable'] != true;
  }

  /// The file ids of a read's `versions` (or `files`) entries.
  static Set<String> fileIdsOf(Map<String, dynamic>? json) {
    final list = json?['versions'] ?? json?['files'];
    if (list is! List) return const {};
    return {
      for (final entry in list.whereType<Map<String, dynamic>>())
        if (entry['file_id']?.toString() case final id? when id.isNotEmpty) id,
    };
  }

  /// [versions] (watch-state order) keeping only the files in [fileIds], the
  /// ones a scoped read listed; [versions] itself when [fileIds] is null or
  /// empty, or when none of the kept files can start ([canStart]): an episode
  /// with no file in the library lists none, and a read made before a file
  /// changed can name none the watch state still has.
  static List<Map<String, dynamic>> narrowVersions(List<Map<String, dynamic>> versions, Set<String>? fileIds) {
    if (fileIds == null || fileIds.isEmpty) return versions;
    final kept = [
      for (final version in versions)
        if (fileIds.contains(version['file_id']?.toString())) version,
    ];
    return kept.any(canStart) ? kept : versions;
  }
}

/// A scope [SiloLibraryScopes.open] returned; [close] it when its page goes.
class SiloLibraryScopeHandle {
  SiloLibraryScopeHandle._(this._owner, this.id, this.libraryId);

  final SiloLibraryScopes _owner;

  /// The title the page shows.
  final String id;

  /// The library it opened in, or null (a page opened in no library, which
  /// keeps a scoped page of the same title below it from narrowing its reads).
  final String? libraryId;

  bool _closed = false;

  void close() {
    if (_closed) return;
    _closed = true;
    _owner._close(this);
  }
}

/// The open title pages of one Silo client and the library each opened in.
///
/// Pages register by title id; the newest page of an id decides its scope.
/// Seasons and episodes read under a scoped title join its scope (so the
/// next-up episode's read and an episode's files follow the series), until
/// the title's last page closes.
class SiloLibraryScopes {
  final Map<String, List<SiloLibraryScopeHandle>> _pages = {};

  /// Season and episode ids read under a scoped title → that title's id.
  final Map<String, String> _memberOf = {};

  /// Title id → the ids that joined its scope ([join]).
  final Map<String, Set<String>> _members = {};

  /// Item id → the files a read in [libraryId] listed for it.
  final Map<String, ({String libraryId, Set<String> fileIds})> _files = {};

  /// Open [id]'s page in [libraryId] (null: no library).
  SiloLibraryScopeHandle open(String id, String? libraryId) {
    final handle = SiloLibraryScopeHandle._(this, id, libraryId == null || libraryId.isEmpty ? null : libraryId);
    (_pages[id] ??= []).add(handle);
    return handle;
  }

  void _close(SiloLibraryScopeHandle handle) {
    final pages = _pages[handle.id];
    if (pages == null) return;
    pages.remove(handle);
    if (pages.isNotEmpty) return;
    _pages.remove(handle.id);
    _files.remove(handle.id);
    for (final member in _members.remove(handle.id) ?? const <String>{}) {
      if (_memberOf[member] == handle.id) {
        _memberOf.remove(member);
        _files.remove(member);
      }
    }
  }

  /// The open title whose scope decides [id]'s reads: [id] itself while a
  /// page of it is open, else the scoped title it joined; null otherwise.
  String? _rootOf(String id) {
    if (_pages.containsKey(id)) return id;
    final root = _memberOf[id];
    return root != null && _pages.containsKey(root) ? root : null;
  }

  /// The library [id]'s reads are sent with, or null.
  String? libraryFor(String id) {
    final root = _rootOf(id);
    return root == null ? null : _pages[root]!.last.libraryId;
  }

  /// [libraryFor] the first of [ids] that has a scope (a season page before
  /// its series), or null.
  String? libraryForFirst(Iterable<String> ids) {
    for (final id in ids) {
      final root = _rootOf(id);
      if (root != null) return _pages[root]!.last.libraryId;
    }
    return null;
  }

  /// Let [members] (the seasons, episodes or next-up episode read under
  /// [scopedId]'s scope) follow it. Nothing when [scopedId] has no scope.
  void join(String scopedId, Iterable<String> members) {
    final root = _rootOf(scopedId);
    if (root == null) return;
    final set = _members[root] ??= {};
    for (final member in members) {
      if (member.isEmpty || member == root) continue;
      _memberOf[member] = root;
      set.add(member);
    }
  }

  /// Record the files a read sent with [libraryId] listed for [itemId].
  void recordFiles(String itemId, String libraryId, Set<String> fileIds) {
    if (_rootOf(itemId) == null) return;
    _files[itemId] = (libraryId: libraryId, fileIds: fileIds);
  }

  /// The files [itemId]'s Version menu and Auto may offer: those its scoped
  /// read listed, while its scope is still that library; null (every file)
  /// otherwise.
  Set<String>? fileIdsFor(String itemId) {
    final library = libraryFor(itemId);
    if (library == null) return null;
    final known = _files[itemId];
    return known != null && known.libraryId == library ? known.fileIds : null;
  }
}
