import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase/supabase.dart';
import 'package:url_launcher/url_launcher.dart';

import '../password_vault.dart';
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
          if (session != null) unawaited(_saveSession(jsonEncode(session.toJson())));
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
  final _changes = StreamController<void>.broadcast();

  static const _kSession = 'commands.sync.session';
  static const _sessionId = 'sync-session';

  @override
  String? get userId => client.auth.currentUser?.id;

  @override
  String? get email => client.auth.currentUser?.email;

  @override
  String? get provider => client.auth.currentUser?.appMetadata['provider'] as String?;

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
        await client.auth.exchangeCodeForSession(code);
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
          table: 'sync_items',
          callback: (_) => _changes.add(null),
        )
        .onPostgresChanges(
          event: PostgresChangeEvent.all,
          schema: 'public',
          table: 'sync_accounts',
          callback: (_) => _changes.add(null),
        )
        .subscribe();
  }

  @override
  Future<void> signOut() async {
    final channel = _channel;
    _channel = null;
    if (channel != null) await client.removeChannel(channel);
    try {
      await client.auth.signOut();
    } finally {
      await _saveSession(null);
    }
  }

  @override
  Future<void> deleteAccount() => client.rpc('delete_my_account');

  @override
  Stream<void> get changes => _changes.stream;

  @override
  Future<SyncAccount?> account() async {
    final row = await client.from('sync_accounts').select('e2e,key_check').maybeSingle();
    if (row == null) return null;
    return SyncAccount(e2e: row['e2e'] as bool? ?? false, keyCheck: row['key_check'] as String?);
  }

  @override
  Future<void> saveAccount(SyncAccount account) async {
    await client.from('sync_accounts').upsert({
      'user_id': userId,
      'e2e': account.e2e,
      'key_check': account.keyCheck,
    }, onConflict: 'user_id');
  }

  static const _pageSize = 1000;

  @override
  Future<List<RemoteRow>> pull(DateTime? since) async {
    final out = <RemoteRow>[];
    for (var from = 0;; from += _pageSize) {
      var query = client.from('sync_items').select('kind,item_id,payload,encrypted,deleted,updated_at');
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
  Future<void> push(List<RemoteRow> rows) async {
    final uid = userId;
    for (var i = 0; i < rows.length; i += 500) {
      await client.from('sync_items').upsert([
        for (final r in rows.skip(i).take(500))
          {
            'user_id': uid,
            'kind': r.kind,
            'item_id': r.id,
            'payload': r.payload,
            'encrypted': r.encrypted,
            'deleted': r.deleted,
          },
      ], onConflict: 'user_id,kind,item_id');
    }
  }

  @override
  Future<Map<String, Secrets>> secrets() async {
    final rows = await client.rpc('get_secrets') as List;
    final out = <String, Secrets>{};
    for (final r in rows.cast<Map>()) {
      (out[r['item_id'] as String] ??= {})[r['field'] as String] = r['value'] as String? ?? '';
    }
    return out;
  }

  @override
  Future<void> putSecrets(Map<String, Secrets> secrets) async {
    final items = [
      for (final e in secrets.entries)
        for (final f in e.value.entries) {'item_id': e.key, 'field': f.key, 'value': f.value},
    ];
    for (var i = 0; i < items.length; i += 500) {
      await client.rpc('put_secrets', params: {'items': items.skip(i).take(500).toList()});
    }
  }

  @override
  Future<void> deleteSecrets(Map<String, List<String>> fields) async {
    final items = [
      for (final e in fields.entries)
        for (final f in e.value) {'item_id': e.key, 'field': f},
    ];
    for (var i = 0; i < items.length; i += 500) {
      await client.rpc('delete_secrets', params: {'items': items.skip(i).take(500).toList()});
    }
  }

  Future<void> dispose() async {
    await _auth.cancel();
    await _changes.close();
    await client.dispose();
  }
}
