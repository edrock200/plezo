import '../../exceptions/media_server_exceptions.dart';
import '../../utils/app_logger.dart';
import '../../utils/media_server_http_client.dart';
import 'silo_api.dart';

/// One of the profile's own collections, as the Add to Collection picker
/// lists it.
class SiloPersonalCollection {
  final String id;
  final String name;
  final int? itemCount;

  /// Whether it holds the title the picker was opened for; null when the
  /// server could not say (an older one).
  final bool? contains;

  const SiloPersonalCollection({required this.id, required this.name, this.itemCount, this.contains});

  SiloPersonalCollection withMembership(bool value) => SiloPersonalCollection(
    id: id,
    name: name,
    // An add with unknown membership may have changed nothing.
    itemCount: contains == null || itemCount == null
        ? null
        : contains == value
        ? itemCount
        : (itemCount! + (value ? 1 : -1)).clamp(0, 1 << 31),
    contains: value,
  );
}

/// The profile's own manual collections and which of them hold a title
/// (Silo Android #1386, its `CollectionRepository.Picker`). Server collections
/// and those another profile shares cannot be changed from here.
class SiloPersonalCollections {
  final SiloApi _api;
  final String? _profileId;

  SiloPersonalCollections(this._api, {required this._profileId});

  static const _path = '/api/v2/collections';

  static String _seg(String id) => Uri.encodeComponent(id);

  /// The collections the profile may add [contentId] to. Throws when the
  /// server refuses or cannot be reached.
  Future<List<SiloPersonalCollection>> load(String contentId) async {
    if (await _marksMembers()) {
      final marked = await _api.request('GET', _path, query: {'contains_item': contentId});
      if (!const {400, 422, 501}.contains(marked.statusCode)) {
        throwIfHttpError(marked);
        return _rows(marked.data);
      }
    }
    final members = await _membersFromCatalog(contentId);
    return _rows((await _api.send('GET', _path)).data, members: members);
  }

  /// Creates an empty manual collection. Never repeated: after a lost answer
  /// the caller reads the list again.
  Future<SiloPersonalCollection> create(String name) async {
    final response = await _api.send('POST', _path, body: {'name': name, 'collection_type': 'manual'});
    final row = _row(response.data, members: const {});
    if (row == null) throw const FormatException('Silo created a collection without an id.');
    return row;
  }

  Future<void> setMembership(String collectionId, String contentId, {required bool member}) => _api.send(
    member ? 'PUT' : 'DELETE',
    '$_path/${_seg(collectionId)}/items/${_seg(contentId)}',
    body: member ? {'position': 0} : null,
  );

  /// Whether the list can mark the collections holding a title. A server from
  /// before the capability read still lists them.
  Future<bool> _marksMembers() async {
    final response = await _api.request('GET', '$_path/capabilities');
    if (const {404, 405, 501}.contains(response.statusCode)) return false;
    throwIfHttpError(response);
    final data = response.data;
    if (data is! Map) return false;
    if (data['allowed'] == false || (data['state'] ?? 'available') != 'available') {
      throw MediaServerHttpException(
        type: MediaServerHttpErrorType.unknown,
        statusCode: 403,
        message: 'Silo collections are unavailable to this profile',
      );
    }
    return data['contains_item'] == true;
  }

  /// The collections holding [contentId] by the title's own list, for a
  /// server whose collection list cannot mark them; null when unknown.
  Future<Set<String>?> _membersFromCatalog(String contentId) async {
    try {
      final capabilities = await _api.getJson('/api/v2/catalog/search/capabilities');
      if (capabilities['item_collections'] != true) return null;
      final data = await _api.getJson('/api/v2/catalog/items/${_seg(contentId)}/collections');
      final items = data['items'];
      if (items is! List) return null;
      return {
        for (final card in items)
          if (card is Map && card['source'] == 'user') card['id'].toString(),
      };
    } catch (e) {
      appLogger.d('Silo collections: membership unknown', error: e.runtimeType);
      return null;
    }
  }

  List<SiloPersonalCollection> _rows(Object? data, {Set<String>? members}) {
    final items = data is Map ? data['items'] : null;
    if (items is! List) throw const FormatException('Missing collections.');
    return [for (final json in items) ?_row(json, members: members)];
  }

  SiloPersonalCollection? _row(Object? json, {Set<String>? members}) {
    if (json is! Map) return null;
    final id = json['id']?.toString() ?? '';
    if (id.isEmpty || (json['collection_type'] ?? 'manual') != 'manual') return null;
    String? profile(String key) {
      final value = json[key]?.toString().trim();
      return value == null || value.isEmpty ? null : value;
    }

    final creator = profile('creator_profile_id') ?? profile('profile_id');
    // Before shared collections the list held only the viewer's own rows.
    final own = creator == null ? json['is_shared'] != true : creator == _profileId;
    if (!own) return null;
    final contains = json['contains'];
    return SiloPersonalCollection(
      id: id,
      name: json['name']?.toString() ?? '',
      itemCount: (json['item_count'] as num?)?.toInt(),
      contains: contains is bool ? contains : members?.contains(id),
    );
  }
}
