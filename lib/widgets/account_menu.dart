import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:local_auth/local_auth.dart';
import 'package:provider/provider.dart';

import '../l10n/strings.dart';
import '../providers/app_state.dart';
import '../services/sync/sync_crypto.dart';
import '../services/sync/sync_service.dart';
import '../theme/app_mark.dart';
import '../theme/app_theme.dart';
import 'app_dialog.dart';
import 'custom_title_bar.dart';

/// The account button beside Settings at the foot of the sidebar: the user's initial once
/// signed in, with a dot for what sync is doing. A click opens [AccountCard].
class AccountButton extends StatelessWidget {
  const AccountButton({super.key});

  static Color? dotColor(SyncStatus status) => switch (status) {
        SyncStatus.upToDate => const Color(0xFF3FB950),
        SyncStatus.syncing || SyncStatus.signingIn => const Color(0xFF58A6FF),
        SyncStatus.needsKey || SyncStatus.confirmDeletes || SyncStatus.storageError => const Color(0xFFD29922),
        SyncStatus.offline => const Color(0xFF8B949E),
        SyncStatus.signedOut => null,
      };

  @override
  Widget build(BuildContext context) {
    final sync = context.watch<AppState>().sync;
    if (sync == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final initial = (sync.email ?? '').trim();
        final dot = sync.signedIn ? dotColor(sync.status) : null;
        return Tooltip(
          message: sync.signedIn ? (sync.email ?? tr('Account')) : tr('Sign in'),
          waitDuration: const Duration(milliseconds: 600),
          child: InkResponse(
            key: const Key('account-button'),
            onTap: () => showAccountCard(context),
            radius: 18,
            child: SizedBox(
              width: 30,
              height: 30,
              child: Center(
                child: Stack(
                  clipBehavior: Clip.none,
                  children: [
                    Container(
                      width: 22,
                      height: 22,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        color: sync.signedIn ? scheme.primary.withValues(alpha: 0.18) : Colors.transparent,
                        border: sync.signedIn ? null : Border.all(color: AppPalette.of(context).border),
                      ),
                      child: sync.signedIn && initial.isNotEmpty
                          ? Text(initial[0].toUpperCase(),
                              style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w700, color: scheme.primary))
                          : Icon(Icons.person_outline, size: 14, color: AppPalette.of(context).textDim),
                    ),
                    if (dot != null)
                      Positioned(
                        right: -1,
                        bottom: -1,
                        child: Container(
                          width: 8,
                          height: 8,
                          decoration: BoxDecoration(
                            color: dot,
                            shape: BoxShape.circle,
                            border: Border.all(color: AppPalette.of(context).bg, width: 1.5),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Opens the account card above the sidebar's foot.
Future<void> showAccountCard(BuildContext context) => showDialog<void>(
      context: context,
      barrierColor: Colors.black.withValues(alpha: 0.12),
      builder: (_) => const Dialog(
        alignment: Alignment.bottomLeft,
        insetPadding: EdgeInsets.only(left: 8, bottom: 38, top: kTitleBarHeight + 8, right: 8),
        clipBehavior: Clip.antiAlias,
        child: SizedBox(width: 360, child: AccountCard()),
      ),
    );

/// Sign-in, what sync is doing, and end-to-end encryption with its key.
class AccountCard extends StatefulWidget {
  const AccountCard({super.key});

  @override
  State<AccountCard> createState() => _AccountCardState();
}

class _AccountCardState extends State<AccountCard> {
  final _keyField = TextEditingController();
  bool _busy = false;
  String? _keyError;

  @override
  void dispose() {
    _keyField.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() => _busy = true);
    try {
      await action();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// Asks for Touch ID, Windows Hello or the computer's password before the
  /// key is shown. A computer without any of them shows it, as it is unlocked.
  Future<bool> _confirmUser() async {
    final auth = LocalAuthentication();
    try {
      if (!await auth.isDeviceSupported()) return true;
      return await auth.authenticate(localizedReason: tr('Show your sync key'));
    } catch (_) {
      return false;
    }
  }

  Future<void> _showKey(SyncService sync) async {
    final key = await sync.loadKey();
    if (key == null || !mounted || !await _confirmUser() || !mounted) return;
    await _keyDialog(key, fresh: false);
  }

  Future<void> _keyDialog(SyncKey key, {required bool fresh}) => showDialog<void>(
        context: context,
        builder: (dialogContext) => AppDialog(
          title: tr('Your sync key'),
          icon: Icons.key_outlined,
          width: 480,
          body: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                fresh
                    ? tr('Paste this key on your other computers to open your data. Keep a copy somewhere safe: '
                        'without it, a new computer cannot read what you synced.')
                    : tr('Paste this key on your other computers to open your data.'),
                style: const TextStyle(fontSize: 13, height: 1.45),
              ),
              const SizedBox(height: 14),
              SelectableText(
                key.display,
                key: const Key('sync-key-text'),
                style: const TextStyle(fontFamily: 'monospace', fontSize: 14, height: 1.5),
              ),
            ],
          ),
          actions: [
            TextButton.icon(
              onPressed: () => Clipboard.setData(ClipboardData(text: key.display)),
              icon: const Icon(Icons.copy, size: 16),
              label: Text(tr('Copy')),
            ),
            ElevatedButton(onPressed: () => Navigator.of(dialogContext).pop(), child: Text(tr('Done'))),
          ],
        ),
      );

  Future<void> _toggleE2e(SyncService sync, bool on) async {
    if (on) {
      SyncKey? key;
      await _run(() async => key = await sync.enableE2e());
      if (key != null && mounted) await _keyDialog(key!, fresh: true);
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AppDialog(
        title: tr('Turn off end-to-end encryption?'),
        icon: Icons.lock_open,
        width: 440,
        body: Text(
          tr('Your data is sent again without your key. Passwords stay encrypted on the server, '
              'but the server can open them.'),
          style: const TextStyle(fontSize: 13, height: 1.45),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: Text(tr('Cancel'))),
          ElevatedButton(onPressed: () => Navigator.of(dialogContext).pop(true), child: Text(tr('Turn off'))),
        ],
      ),
    );
    if (ok == true) await _run(sync.disableE2e);
  }

  Future<void> _deleteAccount(SyncService sync) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AppDialog(
        title: tr('Delete your account?'),
        icon: Icons.delete_outline,
        width: 440,
        body: Text(
          tr('Your account and everything synced with it are deleted from the server. '
              'Everything on this computer stays. Sign in with Google again to confirm.'),
          style: const TextStyle(fontSize: 13, height: 1.45),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: Text(tr('Cancel'))),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Theme.of(dialogContext).colorScheme.error),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(tr('Delete account')),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    var deleted = false;
    await _run(() async => deleted = await sync.deleteAccount());
    messenger?.showSnackBar(SnackBar(
      content: Text(deleted
          ? tr('Your account was deleted. Everything on this computer stays.')
          : tr('The account was not deleted. Sign in again with the same account.')),
    ));
  }

  Future<void> _enterKey(SyncService sync) async {
    var ok = false;
    await _run(() async => ok = await sync.enterKey(_keyField.text));
    if (!mounted) return;
    setState(() => _keyError = ok ? null : tr('This is not the key of this account.'));
    if (ok) _keyField.clear();
  }

  String _statusText(SyncService sync) => switch (sync.status) {
        SyncStatus.signedOut => '',
        SyncStatus.signingIn => tr('Continue in your browser.'),
        SyncStatus.syncing => tr('Syncing...'),
        SyncStatus.upToDate => tr('Up to date.'),
        SyncStatus.offline => tr('Offline. Changes are sent when the connection is back.'),
        SyncStatus.needsKey => tr('End-to-end encryption is on. Paste your sync key to open your data.'),
        SyncStatus.confirmDeletes => '',
        SyncStatus.storageError =>
          tr('Your saved connections could not be read, so sync is paused. Restore a backup first.'),
      };

  Widget _header(BuildContext context, SyncService sync) {
    final palette = AppPalette.of(context);
    final scheme = Theme.of(context).colorScheme;
    final email = sync.email ?? '';
    return Row(
      children: [
        Container(
          width: 36,
          height: 36,
          alignment: Alignment.center,
          decoration: BoxDecoration(shape: BoxShape.circle, color: scheme.primary.withValues(alpha: 0.18)),
          child: Text(email.isEmpty ? '?' : email[0].toUpperCase(),
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w700, color: scheme.primary)),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(email, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
              const SizedBox(height: 2),
              Row(children: [
                if (AccountButton.dotColor(sync.status) case final c?) ...[
                  Container(width: 7, height: 7, decoration: BoxDecoration(color: c, shape: BoxShape.circle)),
                  const SizedBox(width: 6),
                ],
                Flexible(
                  child: Text(
                    sync.status == SyncStatus.confirmDeletes ? tr('Waiting for you') : _statusText(sync),
                    key: const Key('sync-status'),
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: palette.textDim),
                  ),
                ),
              ]),
            ],
          ),
        ),
        IconButton(
          tooltip: tr('Sync now'),
          visualDensity: VisualDensity.compact,
          onPressed: _busy || sync.status == SyncStatus.syncing ? null : () => _run(sync.sync),
          icon: const Icon(Icons.sync, size: 18),
        ),
      ],
    );
  }

  Widget _signedOut(BuildContext context, SyncService sync, TextStyle small) {
    return Column(
      key: const Key('sync-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Center(child: AppMark(size: 40)),
        const SizedBox(height: 14),
        Text(tr('Your connections, everywhere'),
            textAlign: TextAlign.center, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        const SizedBox(height: 8),
        Text(
          tr('Sign in to keep your folders, connections and passwords the same on all your computers. '
              'Everything on this computer stays, and backups keep being taken.'),
          textAlign: TextAlign.center,
          style: small,
        ),
        const SizedBox(height: 18),
        FilledButton.icon(
          key: const Key('sync-sign-in'),
          style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(40)),
          onPressed: sync.status == SyncStatus.signingIn ? null : sync.signIn,
          icon: sync.status == SyncStatus.signingIn
              ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
              : const Icon(Icons.login, size: 16),
          label: Text(sync.status == SyncStatus.signingIn ? tr('Continue in your browser.') : tr('Sign in with Google')),
        ),
        if (sync.lastError != null && sync.status == SyncStatus.signedOut) ...[
          const SizedBox(height: 10),
          Text(tr('Sign-in did not finish. Try again.'),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12.5, color: Theme.of(context).colorScheme.error)),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final sync = context.watch<AppState>().sync;
    final palette = AppPalette.of(context);
    final small = TextStyle(fontSize: 12.5, color: palette.textDim, height: 1.45);
    if (sync == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        final body = !sync.signedIn ? _signedOut(context, sync, small) : _signedIn(context, sync, small);
        return Padding(padding: const EdgeInsets.all(20), child: body);
      },
    );
  }

  Widget _signedIn(BuildContext context, SyncService sync, TextStyle small) {
    final palette = AppPalette.of(context);
    return Column(
      key: const Key('sync-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _header(context, sync),
        if (sync.status == SyncStatus.confirmDeletes) ...[
          const SizedBox(height: 14),
          Text(
            tr('Another computer deleted {count} items. Delete them here too? A backup is taken first.',
                {'count': '${sync.pendingDeletes}'}),
            key: const Key('sync-confirm-deletes'),
            style: const TextStyle(fontSize: 13, height: 1.45),
          ),
          const SizedBox(height: 10),
          Row(children: [
            Expanded(
              child: OutlinedButton(
                onPressed: _busy ? null : () => _run(() => sync.sync(allowDeletes: true)),
                child: Text(tr('Delete them here too')),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: FilledButton(onPressed: _busy ? null : () => _run(sync.keepDeleted), child: Text(tr('Keep them'))),
            ),
          ]),
        ],
        if (sync.status == SyncStatus.needsKey) ...[
          const SizedBox(height: 14),
          TextField(
            key: const Key('sync-key-field'),
            controller: _keyField,
            style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
            decoration: InputDecoration(isDense: true, hintText: 'XXXX-XXXX-XXXX-...', errorText: _keyError),
            onSubmitted: (_) => _enterKey(sync),
          ),
          const SizedBox(height: 8),
          FilledButton(onPressed: _busy ? null : () => _enterKey(sync), child: Text(tr('Open'))),
        ],
        const SizedBox(height: 14),
        Divider(height: 1, color: palette.border),
        const SizedBox(height: 4),
        SwitchListTile(
          key: const Key('sync-e2e'),
          contentPadding: EdgeInsets.zero,
          title: Text(tr('End-to-end encryption'), style: const TextStyle(fontSize: 13)),
          subtitle: Text(
            sync.e2e
                ? tr('Only your computers can read your data, with your sync key.')
                : tr('Passwords are stored encrypted on the server. For full privacy, turn on end-to-end encryption.'),
            style: small,
          ),
          value: sync.e2e,
          onChanged: _busy || sync.status == SyncStatus.needsKey ? null : (on) => _toggleE2e(sync, on),
        ),
        if (sync.e2e && sync.status != SyncStatus.needsKey)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              key: const Key('sync-show-key'),
              onPressed: () => _showKey(sync),
              icon: const Icon(Icons.key_outlined, size: 16),
              label: Text(tr('Show sync key')),
            ),
          ),
        const SizedBox(height: 4),
        Divider(height: 1, color: palette.border),
        const SizedBox(height: 8),
        Row(children: [
          Expanded(child: Text(tr('Signing out stops sync. Everything on this computer stays.'), style: small)),
          const SizedBox(width: 8),
          TextButton(
            key: const Key('sync-sign-out'),
            onPressed: _busy ? null : () => _run(sync.signOut),
            child: Text(tr('Sign out')),
          ),
        ]),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton(
            key: const Key('sync-delete-account'),
            style: TextButton.styleFrom(foregroundColor: Theme.of(context).colorScheme.error),
            onPressed: _busy ? null : () => _deleteAccount(sync),
            child: Text(tr('Delete account')),
          ),
        ),
      ],
    );
  }
}
