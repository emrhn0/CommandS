import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../models/models.dart';

/// What is synced, one row per item.
enum SyncKind {
  folder('folder'),
  connection('connection'),
  profile('profile'),
  layout('layout'),

  /// The order of the tree: ids `folders` and `connections`, each `{ids, ranked}`.
  /// Versions that do not know it skip it.
  order('order');

  const SyncKind(this.code);
  final String code;

  static SyncKind? fromCode(String code) => values.where((k) => k.code == code).firstOrNull;
}

/// The secrets of an item, by field: `password`, `enablePassword`.
typedef Secrets = Map<String, String>;

/// One item as it travels: its JSON without secrets, and the secrets apart,
/// so each can be sealed the way the account wants.
class SyncItem {
  SyncItem({
    required this.kind,
    required this.id,
    required this.payload,
    Secrets? secrets,
    this.deleted = false,
    this.updatedAt,
  }) : secrets = secrets ?? {};

  final SyncKind kind;
  final String id;
  final Map<String, dynamic> payload;
  final Secrets secrets;
  final bool deleted;

  /// Server time of the last change; null for an item not yet sent.
  final DateTime? updatedAt;

  String get key => '${kind.code}:$id';
}

/// The four stored lists and the tree's order, as one value.
class SyncData {
  SyncData({
    required this.folders,
    required this.connections,
    required this.profiles,
    required this.layouts,
    this.folderOrder,
    this.connectionOrder,
    this.folderRanked = 0,
    this.connectionRanked = 0,
  });

  final List<ConnectionFolder> folders;
  final List<SavedConnection> connections;
  final List<CredentialProfile> profiles;
  final List<SavedLayout> layouts;

  /// Every folder and connection id in the order the tree shows them; null
  /// where there is none to sync.
  final List<String>? folderOrder;
  final List<String>? connectionOrder;

  /// How many of them the user placed by hand here; the side that arranged
  /// more wins when two computers meet with orders of their own.
  final int folderRanked;
  final int connectionRanked;

  int get length => folders.length + connections.length + profiles.length + layouts.length;
}

/// Turns stored items into [SyncItem]s and back.
///
/// What never leaves this computer: an SSH key's file path or vault entry
/// (`sshIdentity`), which means nothing on another machine. When an item comes
/// back from the server, the local copy's [localOnly] fields are kept.
class SyncCodec {
  static const localOnly = ['sshIdentity'];
  static const _credentialSecrets = ['password', 'enablePassword'];

  static List<SyncItem> encode(SyncData data) => [
        for (final f in data.folders) SyncItem(kind: SyncKind.folder, id: f.id, payload: f.toJson()),
        for (final c in data.connections) _credentials(SyncKind.connection, c.id, c.toJson()),
        for (final p in data.profiles) _credentials(SyncKind.profile, p.id, p.toJson()),
        for (final l in data.layouts) SyncItem(kind: SyncKind.layout, id: l.id, payload: l.toJson()),
        if (data.folderOrder case final ids?)
          SyncItem(kind: SyncKind.order, id: 'folders', payload: {'ids': ids, 'ranked': data.folderRanked}),
        if (data.connectionOrder case final ids?)
          SyncItem(kind: SyncKind.order, id: 'connections', payload: {'ids': ids, 'ranked': data.connectionRanked}),
      ];

  static SyncItem _credentials(SyncKind kind, String id, Map<String, dynamic> json) {
    final secrets = <String, String>{};
    for (final f in _credentialSecrets) {
      final v = json.remove(f) as String? ?? '';
      if (v.isNotEmpty) secrets[f] = v;
    }
    for (final f in localOnly) {
      json.remove(f);
    }
    return SyncItem(kind: kind, id: id, payload: json, secrets: secrets);
  }

  /// A fingerprint of everything the item holds, secrets included, so a
  /// changed password is noticed. Only the fingerprint is stored.
  ///
  /// An order's `ranked` is left out: it differs between computers that show
  /// the same order, and counting it sent the order back and forth forever.
  static String fingerprint(SyncItem item) {
    final payload = item.kind == SyncKind.order ? ({...item.payload}..remove('ranked')) : item.payload;
    final canonical = jsonEncode([item.kind.code, _sorted(payload), _sorted(item.secrets)]);
    return sha256.convert(utf8.encode(canonical)).toString();
  }

  static Object? _sorted(Object? v) {
    if (v is Map) return {for (final k in (v.keys.map((e) => '$e').toList()..sort())) k: _sorted(v[k])};
    if (v is List) return [for (final e in v) _sorted(e)];
    return v;
  }

  /// [item] as a stored value. [local] is this computer's copy, if any: its
  /// local-only fields are kept, and so is a password the server does not
  /// have (a device that never had it must not wipe it).
  static Object decode(SyncItem item, Object? local) {
    final json = Map<String, dynamic>.from(item.payload)..['id'] = item.id;
    switch (item.kind) {
      case SyncKind.folder:
        return ConnectionFolder.fromJson(json);
      case SyncKind.layout:
        return SavedLayout.fromJson(json);
      case SyncKind.connection:
        final old = local is SavedConnection ? local : null;
        final c = SavedConnection.fromJson(json);
        c.password = item.secrets['password'] ?? (c.rememberPassword ? old?.password ?? '' : '');
        c.enablePassword = item.secrets['enablePassword'] ?? old?.enablePassword ?? '';
        c.sshIdentity = old?.sshIdentity;
        return c;
      case SyncKind.profile:
        final old = local is CredentialProfile ? local : null;
        final p = CredentialProfile.fromJson(json);
        p.password = item.secrets['password'] ?? old?.password ?? '';
        p.enablePassword = p.enablePasswordCleared ? '' : item.secrets['enablePassword'] ?? old?.enablePassword ?? '';
        p.sshIdentity = old?.sshIdentity;
        return p;
      case SyncKind.order:
        return [for (final id in item.payload['ids'] as List? ?? const []) '$id'];
    }
  }
}

/// What a sync round sends.
class Outgoing {
  Outgoing(this.upserts, this.deletions);
  final List<SyncItem> upserts;

  /// Keys (`kind:id`) of items removed here since the last sync.
  final List<String> deletions;
  bool get isEmpty => upserts.isEmpty && deletions.isEmpty;
}

/// The result of taking the server's changes in.
class Incoming {
  Incoming({required this.data, required this.fingerprints, required this.removed, required this.idMap});

  final SyncData data;

  /// Fingerprints of what now matches the server.
  final Map<String, String> fingerprints;

  /// How many local items the server's deletions removed.
  final int removed;

  /// Local ids replaced by the server's id for the same item (first merge).
  final Map<String, String> idMap;
}

class SyncMerge {
  /// What changed here since [synced] (fingerprints at the last sync).
  static Outgoing outgoing(SyncData local, Map<String, String> synced) {
    final items = SyncCodec.encode(local);
    final upserts = [for (final i in items) if (synced[i.key] != SyncCodec.fingerprint(i)) i];
    final present = {for (final i in items) i.key};
    final deletions = [for (final k in synced.keys) if (!present.contains(k)) k];
    return Outgoing(upserts, deletions);
  }

  /// Applies the server's [remote] changes to [local].
  ///
  /// * An item the server deleted is removed here only if it was not changed
  ///   here since the last sync; a local edit wins and is sent again.
  /// * A changed item replaces the local copy (keeping local-only fields).
  /// * With [firstMerge] (no sync has happened on this computer for this
  ///   account), nothing is removed, an item both sides have under different
  ///   ids is kept once, and the local copy of an item with the same id wins.
  static Incoming incoming(SyncData local, List<SyncItem> remote, Map<String, String> synced, {bool firstMerge = false}) {
    final fingerprints = Map<String, String>.from(synced);
    final localItems = {for (final i in SyncCodec.encode(local)) i.key: i};
    final idMap = <String, String>{};

    final folders = {for (final f in local.folders) f.id: f};
    final connections = {for (final c in local.connections) c.id: c};
    final profiles = {for (final p in local.profiles) p.id: p};
    final layouts = {for (final l in local.layouts) l.id: l};
    final orders = <String, List<String>>{};
    Map<String, Object> table(SyncKind k) => switch (k) {
          SyncKind.folder => folders,
          SyncKind.connection => connections,
          SyncKind.profile => profiles,
          SyncKind.layout => layouts,
          SyncKind.order => orders,
        };

    if (firstMerge) {
      _matchDuplicates(local, [for (final r in remote) if (!r.deleted) r], idMap);
    }

    var removed = 0;
    for (final r in remote) {
      final t = table(r.kind);
      final here = localItems[r.key];
      final changedHere = here != null && synced[r.key] != SyncCodec.fingerprint(here);
      if (r.deleted) {
        if (firstMerge || changedHere) continue;
        if (t.remove(r.id) != null) removed++;
        fingerprints.remove(r.key);
        continue;
      }
      // Unchanged on the server since the last sync (often this computer's
      // own change coming back): nothing new, and an item removed here since
      // stays removed.
      if (synced[r.key] == SyncCodec.fingerprint(r)) continue;
      if (r.kind == SyncKind.order) {
        orders[r.id] = _mergeOrder(r, here, changedHere || firstMerge, neverSynced: synced[r.key] == null);
        fingerprints[r.key] = SyncCodec.fingerprint(r);
        continue;
      }
      if (firstMerge && here != null) continue; // same id: the local copy wins and is sent
      if (changedHere) continue; // edited here since the last sync: sent again, wins
      t[r.id] = SyncCodec.decode(r, t[r.id]);
      // The server's form: if the local copy holds more (a password the
      // server lacks), it differs and is sent.
      fingerprints[r.key] = SyncCodec.fingerprint(r);
    }

    // Duplicates found on the first merge: the local copy goes, its
    // references move to the server's item, and a password only the local
    // copy had is kept.
    for (final e in idMap.entries) {
      final c = connections.remove(e.key);
      final into = connections[e.value];
      if (c != null && into != null) {
        if (into.password.isEmpty && c.password.isNotEmpty) into.password = c.password;
        if (into.enablePassword.isEmpty && c.enablePassword.isNotEmpty) into.enablePassword = c.enablePassword;
        into.sshIdentity ??= c.sshIdentity;
      }
      final p = profiles.remove(e.key);
      final intoProfile = profiles[e.value];
      if (p != null && intoProfile != null) {
        if (intoProfile.password.isEmpty && p.password.isNotEmpty) intoProfile.password = p.password;
        if (intoProfile.enablePassword.isEmpty && !intoProfile.enablePasswordCleared) {
          intoProfile.enablePassword = p.enablePassword;
        }
        intoProfile.sshIdentity ??= p.sshIdentity;
      }
      folders.remove(e.key);
      layouts.remove(e.key);
    }
    String? map(String? id) => id == null ? null : idMap[id] ?? id;
    for (final f in folders.values) {
      f.parentId = map(f.parentId);
    }
    for (final c in connections.values) {
      c.folderId = map(c.folderId);
      c.credentialProfileId = map(c.credentialProfileId);
    }
    for (final l in layouts.values) {
      l.folderId = map(l.folderId);
      l.connectionIds = [for (final id in l.connectionIds) map(id)];
    }

    List<String>? order(String id) {
      final ids = orders[id] ?? (id == 'folders' ? local.folderOrder : local.connectionOrder);
      return ids == null ? null : {for (final i in ids) map(i)!}.toList();
    }

    return Incoming(
      data: SyncData(
        folders: folders.values.cast<ConnectionFolder>().toList(),
        connections: connections.values.cast<SavedConnection>().toList(),
        profiles: profiles.values.cast<CredentialProfile>().toList(),
        layouts: layouts.values.cast<SavedLayout>().toList(),
        folderOrder: order('folders'),
        connectionOrder: order('connections'),
        folderRanked: local.folderRanked,
        connectionRanked: local.connectionRanked,
      ),
      fingerprints: fingerprints,
      removed: removed,
      idMap: idMap,
    );
  }

  /// The server's order [r] against this computer's [here]. Untouched here, the
  /// server's order is taken. When both changed it, one is the base and
  /// what only the other has follows, in its own order: the server's, or on
  /// the first meeting of two orders ([neverSynced]) the one arranged by hand
  /// more. Nothing is lost either way, and ids that are gone are harmless.
  static List<String> _mergeOrder(SyncItem r, SyncItem? here, bool conflict, {required bool neverSynced}) {
    List<String> ids(SyncItem? i) => [for (final id in i?.payload['ids'] as List? ?? const []) '$id'];
    int ranked(SyncItem? i) => (i?.payload['ranked'] as num?)?.toInt() ?? 0;
    final remote = ids(r), local = ids(here);
    var base = remote, other = local;
    if (conflict && neverSynced && ranked(here) > ranked(r)) (base, other) = (local, remote);
    final seen = base.toSet();
    return [...base, ...other.where(seen.add)];
  }

  /// Finds local items that are the same as a server item under another id:
  /// folders by their path of names, then connections, profiles and layouts
  /// by what they are. Only exact matches; anything unsure is kept twice.
  static void _matchDuplicates(SyncData local, List<SyncItem> remote, Map<String, String> idMap) {
    String norm(Object? s) => '${s ?? ''}'.trim().toLowerCase();

    String? path(String? id, Map<String, (String name, String? parent)> byId) {
      final parts = <String>[];
      final seen = <String>{};
      var cur = id;
      while (cur != null && byId.containsKey(cur) && seen.add(cur)) {
        parts.insert(0, norm(byId[cur]!.$1));
        cur = byId[cur]!.$2;
      }
      return id == null ? '' : (cur == null ? parts.join('/') : null);
    }

    final remoteIds = {for (final r in remote) r.id};
    final localFolders = {for (final f in local.folders) f.id: (f.name, f.parentId)};
    final remoteFolders = {
      for (final r in remote)
        if (r.kind == SyncKind.folder) r.id: ('${r.payload['name'] ?? ''}', r.payload['parentId'] as String?),
    };
    final remoteFolderByPath = <String, String>{};
    for (final id in remoteFolders.keys) {
      final p = path(id, remoteFolders);
      if (p != null) remoteFolderByPath.putIfAbsent(p, () => id);
    }
    for (final f in local.folders) {
      if (remoteIds.contains(f.id)) continue;
      final p = path(f.id, localFolders);
      final match = p == null ? null : remoteFolderByPath[p];
      if (match != null) idMap[f.id] = match;
    }

    String folderPathLocal(String? id) => path(id, localFolders) ?? '?$id';
    String folderPathRemote(String? id) => path(id, remoteFolders) ?? '?$id';

    String connKey(Map<String, dynamic> j, String folderPath) => [
          norm(j['protocol']), norm(j['host']), norm(j['port']), norm(j['username']), norm(j['name']), folderPath,
        ].join('|');
    final remoteConn = <String, String>{};
    final remoteProfile = <String, String>{};
    final remoteLayout = <String, String>{};
    for (final r in remote) {
      switch (r.kind) {
        case SyncKind.connection:
          remoteConn.putIfAbsent(connKey(r.payload, folderPathRemote(r.payload['folderId'] as String?)), () => r.id);
        case SyncKind.profile:
          remoteProfile.putIfAbsent('${norm(r.payload['name'])}|${norm(r.payload['username'])}', () => r.id);
        case SyncKind.layout:
          remoteLayout.putIfAbsent(
              '${norm(r.payload['name'])}|${folderPathRemote(r.payload['folderId'] as String?)}', () => r.id);
        case SyncKind.folder:
        case SyncKind.order:
          break;
      }
    }
    for (final c in local.connections) {
      if (remoteIds.contains(c.id)) continue;
      final match = remoteConn[connKey(c.toJson(), folderPathLocal(c.folderId))];
      if (match != null) idMap[c.id] = match;
    }
    for (final p in local.profiles) {
      if (remoteIds.contains(p.id)) continue;
      final match = remoteProfile['${norm(p.name)}|${norm(p.username)}'];
      if (match != null) idMap[p.id] = match;
    }
    for (final l in local.layouts) {
      if (remoteIds.contains(l.id)) continue;
      final match = remoteLayout['${norm(l.name)}|${folderPathLocal(l.folderId)}'];
      if (match != null) idMap[l.id] = match;
    }
  }
}
