import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase/supabase.dart';
import 'package:url_launcher/url_launcher.dart';

import '../password_vault.dart';
import '../workspace_store.dart';
import 'sync_merge.dart';
import 'sync_service.dart';

/// The project's address and publishable key. Both are public by design: what
/// a signed-in user may read or change is decided by the row level security
/// in supabase/migrations.
const _supabaseUrl = 'https://oojivtafbtrpcjxakiwc.supabase.co';
const _publishableKey = 'sb_publishable_pCLVzoPdhlYed-KqnfKyEg_VFgUJhLw';

/// Holds the PKCE verifier for the length of one sign-in.
class _MemoryPkceStorage extends GotrueAsyncStorage {
  final _values = <String, String>{};

  @override
  Future<String?> getItem({required String key}) async => _values[key];

  @override
  Future<void> setItem({required String key, required String value}) async => _values[key] = value;

  @override
  Future<void> removeItem({required String key}) async => _values.remove(key);
}

class SupabaseSyncBackend implements SyncBackend {
  SupabaseSyncBackend() {
    _auth = client.auth.onAuthStateChange.listen((state) {
      switch (state.event) {
        case AuthChangeEvent.signedIn || AuthChangeEvent.tokenRefreshed || AuthChangeEvent.userUpdated:
          final session = state.session;
          if (session != null) unawaited(_saveSession(jsonEncode({...session.toJson(), _kProvider: _provider})));
        case AuthChangeEvent.signedOut:
          unawaited(_saveSession(null));
        default:
          break;
      }
    });
  }

  final client = SupabaseClient(
    _supabaseUrl,
    _publishableKey,
    authOptions: AuthClientOptions(pkceAsyncStorage: _MemoryPkceStorage()),
  );
  late final StreamSubscription<AuthState> _auth;
  RealtimeChannel? _channel;
  RealtimeChannel? _workspaceChannel;
  final _changes = StreamController<void>.broadcast();

  static const _kSession = 'commands.sync.session';
  static const _sessionId = 'sync-session';
  static const _kProvider = 'commands_provider';

  /// The sign-in used on this computer. The server does not say: it joins a
  /// Google and a GitHub sign-in with the same email into one user.
  String? _provider;

  /// The sign-in the user was opened with: the oldest of its identities.
  static String? homeProvider(User user) {
    final identities = [...?user.identities]..sort((a, b) => (a.createdAt ?? '~').compareTo(b.createdAt ?? '~'));
    return identities.firstOrNull?.provider ?? user.appMetadata['provider'] as String?;
  }

  /// Whether [provider] was joined to the user later. It is an account of its
  /// own in the app, with its own tables (see the separate_accounts migration).
  /// shortcut: one joined sign-in, a third provider needs tables of its own.
  static bool isLinked(User user, String? provider) => provider != null && provider != homeProvider(user);

  bool get _linked {
    final user = client.auth.currentUser;
    return user != null && isLinked(user, _provider);
  }

  String get _items => _linked ? 'sync_items_linked' : 'sync_items';
  String get _accounts => _linked ? 'sync_accounts_linked' : 'sync_accounts';
  static const _workspaceItems = 'sync_workspace_items';

  /// Where a workspace's passwords are among the user's.
  String _secretPrefix(String workspace) =>
      '${_linked ? 'linked/' : ''}${workspace == WorkspaceStore.main ? '' : 'ws/$workspace/'}';

  /// An error about a table or function the server does not have yet.
  static Future<T> _workspaces<T>(Future<T> Function() call) async {
    try {
      return await call();
    } on PostgrestException catch (e) {
      if (const {'42P01', '42883', 'PGRST202', 'PGRST205'}.contains(e.code)) throw WorkspacesUnavailable();
      rethrow;
    }
  }

  @override
  String? get userId {
    final id = client.auth.currentUser?.id;
    return id != null && _linked ? '$id~linked' : id;
  }

  /// The GitHub user name for a GitHub sign-in, else the email.
  static String? nameOf(User user, String? provider) {
    if (provider == 'github') {
      final github = user.identities?.where((i) => i.provider == 'github').firstOrNull?.identityData;
      for (final name in [github?['user_name'], github?['preferred_username'], user.userMetadata?['user_name']]) {
        if (name is String && name.trim().isNotEmpty) return name.trim();
      }
    }
    return user.email;
  }

  @override
  String? get accountName {
    final user = client.auth.currentUser;
    return user == null ? null : nameOf(user, provider);
  }

  @override
  String? get provider {
    final user = client.auth.currentUser;
    return user == null ? null : _provider ?? homeProvider(user);
  }

  /// The session is kept encrypted with this computer's password key.
  Future<void> _saveSession(String? json) async {
    final prefs = await SharedPreferences.getInstance();
    if (json == null) {
      await prefs.remove(_kSession);
      return;
    }
    try {
      await prefs.setString(_kSession, await PasswordVault.platformVault().encrypt(json, _sessionId));
    } catch (e) {
      debugPrint('The sync session could not be saved: ${e.runtimeType}');
    }
  }

  @override
  Future<void> restore() async {
    final prefs = await SharedPreferences.getInstance();
    final stored = prefs.getString(_kSession);
    if (stored == null) return;
    final json = await PasswordVault.platformVault().decrypt(stored, _sessionId);
    // Missing in a session saved before v1.11.0-beta.21: that one synced with
    // the account the user was opened with.
    _provider = (jsonDecode(json) as Map)[_kProvider] as String?;
    await client.auth.recoverSession(json);
    _listen();
  }

  /// Google or GitHub sign-in in the system browser. The browser comes back to a port
  /// on 127.0.0.1 that this app listens on for the one answer.
  @override
  Future<void> signIn({String provider = 'google', bool again = false}) async {
    final github = provider == 'github';
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    try {
      final redirect = 'http://127.0.0.1:${server.port}/auth-callback';
      final auth = await client.auth.getOAuthSignInUrl(
        provider: github ? OAuthProvider.github : OAuthProvider.google,
        redirectTo: redirect,
        // GitHub has no way to force the account picker; Google does.
        queryParams: again && !github ? const {'prompt': 'select_account consent'} : null,
      );
      if (!await launchUrl(Uri.parse(auth.url), mode: LaunchMode.externalApplication)) {
        throw StateError('The browser could not be opened');
      }
      await for (final request in server.timeout(const Duration(minutes: 5))) {
        if (request.uri.path != '/auth-callback') {
          request.response.statusCode = HttpStatus.notFound;
          await request.response.close();
          continue;
        }
        final code = request.uri.queryParameters['code'];
        final error = request.uri.queryParameters['error_description'];
        request.response.headers.contentType = ContentType.html;
        request.response.write(_page(code != null));
        await request.response.close();
        if (code == null) throw StateError(error ?? 'Sign-in was cancelled');
        // Set first: the session is saved, with it, as soon as it arrives.
        final before = _provider;
        _provider = provider;
        try {
          await client.auth.exchangeCodeForSession(code);
        } catch (_) {
          _provider = before;
          rethrow;
        }
        _listen();
        return;
      }
    } on TimeoutException {
      throw StateError('Sign-in timed out');
    } finally {
      await server.close(force: true);
    }
  }

  static String _page(bool ok) => '<!DOCTYPE html><meta charset="utf-8"><title>CommandS</title>'
      '<body style="font-family:system-ui;background:#111;color:#eee;display:grid;place-items:center;height:90vh">'
      '<p>${ok ? 'Signed in. You can close this tab and return to CommandS.' : 'Sign-in did not finish. Return to CommandS and try again.'}</p>';

  void _listen() {
    if (_channel != null) return;
    _channel = client
        .channel('sync-items')
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: _items,
          callback: (_) => _changes.add(null),
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: _accounts,
          callback: (_) => _changes.add(null),
        )
        .subscribe();
    // Apart, so a server without this table still reports the others.
    _workspaceChannel = client
        .channel('sync-workspaces')
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: _workspaceItems,
          callback: (_) => _changes.add(null),
        )
        .subscribe();
  }

  @override
  Future<void> signOut() async {
    final channel = _channel;
    final workspaceChannel = _workspaceChannel;
    _channel = _workspaceChannel = null;
    if (channel != null) await client.removeChannel(channel);
    if (workspaceChannel != null) await client.removeChannel(workspaceChannel);
    try {
      await client.auth.signOut();
    } finally {
      _provider = null;
      await _saveSession(null);
    }
  }

  @override
  Future<void> deleteAccount() => client.rpc('delete_my_data', params: {'linked': _linked});

  @override
  Stream<void> get changes => _changes.stream;

  @override
  Future<SyncAccount?> account() async {
    final row = await client.from(_accounts).select('e2e,key_check').maybeSingle();
    if (row == null) return null;
    return SyncAccount(e2e: row['e2e'] as bool? ?? false, keyCheck: row['key_check'] as String?);
  }

  @override
  Future<void> saveAccount(SyncAccount account) async {
    await client.from(_accounts).upsert({
      'user_id': client.auth.currentUser?.id,
      'e2e': account.e2e,
      'key_check': account.keyCheck,
    }, onConflict: 'user_id');
  }

  static const _pageSize = 1000;

  @override
  Future<List<RemoteRow>> pull(DateTime? since, {String workspace = WorkspaceStore.main}) =>
      workspace == WorkspaceStore.main ? _pull(since, workspace) : _workspaces(() => _pull(since, workspace));

  Future<List<RemoteRow>> _pull(DateTime? since, String workspace) async {
    final first = workspace == WorkspaceStore.main;
    final out = <RemoteRow>[];
    for (var from = 0;; from += _pageSize) {
      var query = client
          .from(first ? _items : _workspaceItems)
          .select('kind,item_id,payload,encrypted,deleted,updated_at');
      if (!first) query = query.eq('linked', _linked).eq('workspace_id', workspace);
      if (since != null) query = query.gt('updated_at', since.toUtc().toIso8601String());
      final rows = await query
          .order('updated_at')
          .order('kind')
          .order('item_id')
          .range(from, from + _pageSize - 1);
      for (final r in rows) {
        out.add(RemoteRow(
          kind: r['kind'] as String,
          id: r['item_id'] as String,
          payload: r['payload'] as String? ?? '',
          encrypted: r['encrypted'] as bool? ?? false,
          deleted: r['deleted'] as bool? ?? false,
          updatedAt: DateTime.tryParse(r['updated_at'] as String? ?? ''),
        ));
      }
      if (rows.length < _pageSize) return out;
    }
  }

  @override
  Future<void> push(List<RemoteRow> rows, {String workspace = WorkspaceStore.main}) =>
      workspace == WorkspaceStore.main ? _push(rows, workspace) : _workspaces(() => _push(rows, workspace));

  Future<void> _push(List<RemoteRow> rows, String workspace) async {
    final uid = client.auth.currentUser?.id;
    final linked = _linked;
    final first = workspace == WorkspaceStore.main;
    final table = first ? _items : _workspaceItems;
    for (var i = 0; i < rows.length; i += 500) {
      await client.from(table).upsert([
        for (final r in rows.skip(i).take(500))
          {
            'user_id': uid,
            if (!first) 'linked': linked,
            if (!first) 'workspace_id': workspace,
            'kind': r.kind,
            'item_id': r.id,
            'payload': r.payload,
            'encrypted': r.encrypted,
            'deleted': r.deleted,
          },
      ], onConflict: first ? 'user_id,kind,item_id' : 'user_id,linked,workspace_id,kind,item_id');
    }
  }

  @override
  Future<Map<String, Secrets>> secrets({String workspace = WorkspaceStore.main}) async {
    final prefix = _secretPrefix(workspace);
    var query = client.rpc('get_secrets').like('item_id', '$prefix%');
    if (workspace == WorkspaceStore.main) {
      query = query.not('item_id', 'like', '${prefix}ws/%');
      if (prefix.isEmpty) query = query.not('item_id', 'like', 'linked/%');
    }
    final rows = await query as List;
    final out = <String, Secrets>{};
    for (final r in rows.cast<Map>()) {
      (out[(r['item_id'] as String).substring(prefix.length)] ??= {})[r['field'] as String] = r['value'] as String? ?? '';
    }
    return out;
  }

  @override
  Future<void> putSecrets(Map<String, Secrets> secrets, {String workspace = WorkspaceStore.main}) async {
    final prefix = _secretPrefix(workspace);
    final items = [
      for (final e in secrets.entries)
        for (final f in e.value.entries) {'item_id': '$prefix${e.key}', 'field': f.key, 'value': f.value},
    ];
    for (var i = 0; i < items.length; i += 500) {
      await client.rpc('put_secrets', params: {'items': items.skip(i).take(500).toList()});
    }
  }

  @override
  Future<void> deleteSecrets(Map<String, List<String>> fields, {String workspace = WorkspaceStore.main}) async {
    final prefix = _secretPrefix(workspace);
    final items = [
      for (final e in fields.entries)
        for (final f in e.value) {'item_id': '$prefix${e.key}', 'field': f},
    ];
    for (var i = 0; i < items.length; i += 500) {
      await client.rpc('delete_secrets', params: {'items': items.skip(i).take(500).toList()});
    }
  }

  @override
  Future<void> removeWorkspace(String workspace, {required bool keep}) => _workspaces(() => client.rpc(
        'delete_my_workspace',
        params: {'linked_account': _linked, 'workspace': workspace, 'keep': keep},
      ));

  Future<void> dispose() async {
    await _auth.cancel();
    await _changes.close();
    await client.dispose();
  }
}
