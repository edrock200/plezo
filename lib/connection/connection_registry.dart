import 'dart:async';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:drift/drift.dart';

import '../database/app_database.dart';
import '../media/media_backend.dart';
import '../services/credential_vault.dart';
import '../services/jellyfin_endpoint_discovery.dart';
import '../utils/app_logger.dart';
import 'connection.dart';

/// CRUD over the persisted [Connections] table. The registry is the source
/// of truth for which connections the user has added; the runtime
/// `MultiServerManager` populates per-server clients from these records.
class ConnectionRegistry {
  ConnectionRegistry(this._db);

  final AppDatabase _db;
  static const DeepCollectionEquality _configEquality = DeepCollectionEquality();

  final Expando<Map<String, Object?>> _decryptedConfigs = Expando<Map<String, Object?>>(
    'ConnectionRegistry.decryptedConfigs',
  );

  /// Compares the decrypted persisted config projections retained while rows
  /// are decoded. The fallback covers models supplied outside this registry.
  bool hasSameConfig(Connection a, Connection b) {
    final aConfig = _decryptedConfigs[a] ??= a.toConfigJson();
    final bConfig = _decryptedConfigs[b] ??= b.toConfigJson();
    return _configEquality.equals(aConfig, bConfig);
  }

  /// Emits the current set of connections after every mutation. Drift's
  /// `watch()` provides this for free.
  Stream<List<Connection>> watchConnections() {
    return (_db.select(_db.connections)..orderBy([(t) => OrderingTerm.asc(t.createdAt)])).watch().asyncMap(
      (rows) async => (await Future.wait(rows.map(_rowToConnection))).whereType<Connection>().toList(),
    );
  }

  /// One-shot fetch of all stored connections.
  Future<List<Connection>> list() async {
    final rows = await (_db.select(_db.connections)..orderBy([(t) => OrderingTerm.asc(t.createdAt)])).get();
    return (await Future.wait(rows.map(_rowToConnection))).whereType<Connection>().toList();
  }

  /// Lookup a connection by id.
  Future<Connection?> get(String id) async {
    final row = await (_db.select(_db.connections)..where((t) => t.id.equals(id))).getSingleOrNull();
    if (row == null) return null;
    return _rowToConnection(row);
  }

  /// Insert or replace [connection]. Re-upserting an existing row keeps the
  /// row's current `createdAt` (so token/metadata refreshes don't restamp
  /// creation order).
  ///
  /// Creation order is behaviour, not bookkeeping: it decides which
  /// connection lends a profile its picture. Re-authenticating rebuilds the
  /// model with `DateTime.now()` and reuses the same stable id, so without
  /// this the originally-first connection would jump to last on every
  /// re-sign-in.
  Future<void> upsert(Connection connection, {Connection? expected, void Function()? checkCurrent}) async {
    await _db.runIdentityMutation(() async {
      final existing = await (_db.select(_db.connections)..where((t) => t.id.equals(connection.id))).getSingleOrNull();
      checkCurrent?.call();
      if (expected != null) {
        final current = existing == null ? null : await _rowToConnection(existing);
        checkCurrent?.call();
        if (current == null || !hasSameConfig(current, expected)) {
          throw StateError('The connection changed after validation.');
        }
      }
      final createdAt = existing?.createdAt ?? connection.createdAt.millisecondsSinceEpoch;
      await _writeRow(connection, createdAt: createdAt, checkCurrent: checkCurrent);
    });
    appLogger.d('ConnectionRegistry: upserted ${connection.kind.id}/${connection.id}');
  }

  /// Store the token pair, admin role and profile picture a live Silo client reports in
  /// [updated], and nothing else: the stored row keeps its address, profile
  /// token and every other field, which an edit may have changed since the
  /// client was built.
  ///
  /// Written only when the row still exists and its stored refresh token
  /// belongs to the reporting client's login session ([ownsRefreshToken]:
  /// the token it rotated from, or one it held earlier). A removed row stays
  /// removed, and a row a new sign-in replaced keeps the new session.
  /// Returns whether the row was written. The tokens are encrypted by
  /// `CredentialVault` like every other write.
  Future<bool> updateSiloSession(
    SiloConnection updated, {
    required bool Function(String refreshToken) ownsRefreshToken,
  }) async {
    final written = await _db.runIdentityMutation(() async {
      final existing = await (_db.select(_db.connections)..where((t) => t.id.equals(updated.id))).getSingleOrNull();
      if (existing == null) return false;
      final current = await _rowToConnection(existing);
      if (current is! SiloConnection || !ownsRefreshToken(current.refreshToken)) return false;
      final next = current.copyWith(
        accessToken: updated.accessToken,
        refreshToken: updated.refreshToken,
        accessTokenExpiresAt: updated.accessTokenExpiresAt,
        accessTokenLifetimeSeconds: updated.accessTokenLifetimeSeconds,
        isAdministrator: updated.isAdministrator,
        profileAvatarUrl: updated.profileAvatarUrl,
      );
      if (hasSameConfig(current, next)) return true;
      await _writeRow(next, createdAt: existing.createdAt);
      return true;
    });
    appLogger.d(
      written
          ? 'ConnectionRegistry: stored the Silo session update for ${updated.id}'
          : 'ConnectionRegistry: Silo session update for ${updated.id} skipped (row gone or replaced)',
    );
    return written;
  }

  /// Store the token pair a live Tofa client obtained by refreshing, and
  /// nothing else. Written only while the stored row still holds a refresh
  /// token of the reporting client's session ([ownsRefreshToken]), so a row
  /// that was removed or replaced by a new sign-in is left alone. Other Tofa
  /// profiles of the same sign-in share the pair (Switch profile copies it)
  /// and get the new one too: sending a retired refresh token revokes the
  /// whole sign-in. Returns whether [updated]'s row holds the new pair
  /// afterwards.
  Future<bool> updateTofaSession(
    TofaConnection updated, {
    required bool Function(String refreshToken) ownsRefreshToken,
  }) async {
    final written = await _db.runIdentityMutation(() async {
      final rows = await (_db.select(_db.connections)..where((t) => t.kind.equals(MediaBackend.tofa.id))).get();
      var stored = false;
      for (final row in rows) {
        final current = await _rowToConnection(row);
        if (current is! TofaConnection || !ownsRefreshToken(current.refreshToken)) continue;
        if (current.id == updated.id) stored = true;
        final next = current.copyWith(
          accessToken: updated.accessToken,
          refreshToken: updated.refreshToken,
          accessTokenExpiresAt: updated.accessTokenExpiresAt,
        );
        if (!hasSameConfig(current, next)) await _writeRow(next, createdAt: row.createdAt);
      }
      return stored;
    });
    appLogger.d(
      written
          ? '[tofa] stored the refreshed token pair for ${updated.id}'
          : '[tofa] token pair for ${updated.id} not stored (row gone or replaced)',
    );
    return written;
  }

  /// Switch the stored connection [id] on or off, keeping every other field
  /// (tokens, addresses, creation order). Returns the stored connection after
  /// the change, or null when no row has that id.
  Future<Connection?> setEnabled(String id, bool enabled) async {
    final result = await _db.runIdentityMutation(() async {
      final existing = await (_db.select(_db.connections)..where((t) => t.id.equals(id))).getSingleOrNull();
      if (existing == null) return null;
      final current = await _rowToConnection(existing);
      if (current == null) return null;
      if (current.enabled == enabled) return current;
      final next = current.withEnabled(enabled);
      await _writeRow(next, createdAt: existing.createdAt);
      appLogger.i('ConnectionRegistry: connection $id ${enabled ? 'switched on' : 'switched off'}');
      return next;
    });
    return result;
  }

  Future<void> _writeRow(Connection connection, {required int createdAt, void Function()? checkCurrent}) async {
    final protectedConfig = await CredentialVault.protectConnectionConfig(
      connection.kind.id,
      connection.toConfigJson(),
    );
    final row = ConnectionsCompanion(
      id: Value(connection.id),
      kind: Value(connection.kind.id),
      displayName: Value(connection.displayName),
      configJson: Value(jsonEncode(protectedConfig)),
      createdAt: Value(createdAt),
      lastAuthenticatedAt: Value(connection.lastAuthenticatedAt?.millisecondsSinceEpoch),
    );
    checkCurrent?.call();
    await _db.into(_db.connections).insertOnConflictUpdate(row);
  }

  /// Shared edit-screen/command validation. Probes public server identity only;
  /// preparing this value does not change the registry or active client.
  Future<JellyfinConnection> prepareMediaBrowserEndpoints(JellyfinConnection connection, List<String> urls) async {
    final input = JellyfinEndpointDiscovery.buildUserInputCandidates(urls, dialect: connection.dialect);
    final endpoint = await JellyfinEndpointDiscovery(dialect: connection.dialect).raceEndpoints(
      input.probeBaseUrls,
      preferredUrl: connection.baseUrl,
      expectedMachineId: connection.serverMachineId,
      baseUrlsToPersist: input.explicitBaseUrls,
      baseUrlValidationGroups: input.validationBaseUrlGroups,
    );
    return connection.copyWith(
      baseUrl: endpoint.activeBaseUrl,
      baseUrls: endpoint.baseUrls,
      serverName: endpoint.serverInfo.serverName,
    );
  }

  Future<void> remove(String id) async {
    await _db.runIdentityMutation(() async {
      await (_db.delete(_db.connections)..where((t) => t.id.equals(id))).go();
    });
    appLogger.d('ConnectionRegistry: removed $id');
  }

  Future<void> clear() async {
    await _db.runIdentityMutation(() async {
      await _db.delete(_db.connections).go();
    });
  }

  /// All Plex accounts in insertion order. Convenience over
  /// `(await list()).whereType<PlexAccountConnection>()` — cuts ~3 lines from
  /// every caller that needs to filter by backend.
  Future<List<PlexAccountConnection>> listPlexAccounts() async {
    final all = await list();
    return all.whereType<PlexAccountConnection>().toList();
  }

  /// Lookup a [PlexAccountConnection] by id. Returns `null` if no row
  /// matches OR the row exists but isn't a Plex account.
  Future<PlexAccountConnection?> getPlexAccount(String id) async {
    final c = await get(id);
    return c is PlexAccountConnection ? c : null;
  }

  Future<Connection?> _rowToConnection(ConnectionRow row) async {
    try {
      final json = jsonDecode(row.configJson) as Map<String, dynamic>;
      final kind = MediaBackend.fromId(row.kind);
      final revealed = await CredentialVault.revealConnectionConfig(kind.id, json);
      final createdAt = DateTime.fromMillisecondsSinceEpoch(row.createdAt);
      final lastAuth = row.lastAuthenticatedAt == null
          ? null
          : DateTime.fromMillisecondsSinceEpoch(row.lastAuthenticatedAt!);
      final connection = switch (kind) {
        MediaBackend.plex => PlexAccountConnection.fromConfigJson(
          id: row.id,
          json: revealed.config,
          createdAt: createdAt,
          lastAuthenticatedAt: lastAuth,
        ),
        MediaBackend.jellyfin || MediaBackend.emby => JellyfinConnection.fromConfigJson(
          id: row.id,
          json: revealed.config,
          createdAt: createdAt,
          lastAuthenticatedAt: lastAuth,
          dialect: kind.dialect!,
        ),
        MediaBackend.silo => SiloConnection.fromConfigJson(
          id: row.id,
          json: revealed.config,
          createdAt: createdAt,
          lastAuthenticatedAt: lastAuth,
        ),
        MediaBackend.tofa => TofaConnection.fromConfigJson(
          id: row.id,
          json: revealed.config,
          createdAt: createdAt,
          lastAuthenticatedAt: lastAuth,
        ),
        MediaBackend.iptv => IptvConnection.fromConfigJson(
          id: row.id,
          json: revealed.config,
          createdAt: createdAt,
          lastAuthenticatedAt: lastAuth,
        ),
      };
      _decryptedConfigs[connection] = revealed.config;
      if (revealed.migrated) {
        await upsert(connection);
      }
      return connection;
    } catch (e, st) {
      appLogger.e('ConnectionRegistry: failed to decode connection ${row.id}', error: e, stackTrace: st);
      return null;
    }
  }
}
