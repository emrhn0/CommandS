import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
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
              'Everything on this computer stays. Sign in again to confirm.'),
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
        _ProviderButton(
          key: const Key('sync-sign-in'),
          logo: _googleLogo,
          label: tr('Sign in with Google'),
          background: Colors.white,
          foreground: const Color(0xFF1F1F1F),
          border: const Color(0xFFDADCE0),
          onPressed: sync.status == SyncStatus.signingIn ? null : sync.signIn,
        ),
        const SizedBox(height: 10),
        _ProviderButton(
          key: const Key('sync-sign-in-github'),
          logo: _githubLogo,
          label: tr('Sign in with GitHub'),
          background: const Color(0xFF24292F),
          foreground: Colors.white,
          border: const Color(0xFF3D444D),
          onPressed: sync.status == SyncStatus.signingIn ? null : () => sync.signIn(provider: 'github'),
        ),
        if (sync.status == SyncStatus.signingIn) ...[
          const SizedBox(height: 12),
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.6)),
            const SizedBox(width: 8),
            Text(tr('Continue in your browser.'), style: small),
          ]),
        ],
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

// The providers' own marks, as their sign-in button guidelines ask.
const _googleLogo = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 48 48">'
    '<path fill="#EA4335" d="M 24 9.5 c 3.54 0 6.71 1.22 9.21 3.6 l 6.85 -6.85 C 35.9 2.38 30.47 0 24 0 14.62 0 6.51 5.38 2.56 13.22 l 7.98 6.19 C 12.43 13.72 17.74 9.5 24 9.5 z"/>'
    '<path fill="#4285F4" d="M 46.98 24.55 c 0 -1.57 -.15 -3.09 -.38 -4.55 H 24 v 9.02 h 12.94 c -.58 2.96 -2.26 5.48 -4.78 7.18 l 7.73 6 c 4.51 -4.18 7.09 -10.36 7.09 -17.65 z"/>'
    '<path fill="#FBBC05" d="M 10.53 28.59 c -.48 -1.45 -.76 -2.99 -.76 -4.59 s .27 -3.14 .76 -4.59 l -7.98 -6.19 C .92 16.46 0 20.12 0 24 c 0 3.88 .92 7.54 2.56 10.78 l 7.97 -6.19 z"/>'
    '<path fill="#34A853" d="M 24 48 c 6.48 0 11.93 -2.13 15.89 -5.81 l -7.73 -6 c -2.15 1.45 -4.92 2.3 -8.16 2.3 -6.26 0 -11.57 -4.22 -13.47 -9.91 l -7.98 6.19 C 6.51 42.62 14.62 48 24 48 z"/>'
    '</svg>';

const _githubLogo = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><path fill="#FFFFFF" '
    'd="M 8 0 C 3.58 0 0 3.58 0 8 c 0 3.54 2.29 6.53 5.47 7.59 .4 .07 .55 -.17 .55 -.38 0 -.19 -.01 -.82 -.01 -1.49 -2.01 .37 -2.53 -.49 -2.69 -.94 -.09 -.23 -.48 -.94 -.82 -1.13 -.28 -.15 -.68 -.52 -.01 -.53 .63 -.01 1.08 .58 1.23 .82 .72 1.21 1.87 .87 2.33 .66 .07 -.52 .28 -.87 .51 -1.07 -1.78 -.2 -3.64 -.89 -3.64 -3.95 0 -.87 .31 -1.59 .82 -2.15 -.08 -.2 -.36 -1.02 .08 -2.12 0 0 .67 -.21 2.2 .82 .64 -.18 1.32 -.27 2 -.27 .68 0 1.36 .09 2 .27 1.53 -1.04 2.2 -.82 2.2 -.82 .44 1.1 .16 1.92 .08 2.12 .51 .56 .82 1.27 .82 2.15 0 3.07 -1.87 3.75 -3.65 3.95 .29 .25 .54 .73 .54 1.48 0 1.07 -.01 1.93 -.01 2.2 0 .21 .15 .46 .55 .38 A 8.013 8.013 0 0016 8 c 0 -4.42 -3.58 -8 -8 -8 z"/></svg>';

/// A full-width sign-in button in a provider's own colours, with its mark.
class _ProviderButton extends StatelessWidget {
  const _ProviderButton({
    super.key,
    required this.logo,
    required this.label,
    required this.background,
    required this.foreground,
    required this.border,
    required this.onPressed,
  });

  final String logo;
  final String label;
  final Color background;
  final Color foreground;
  final Color border;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => Opacity(
        opacity: onPressed == null ? 0.55 : 1,
        child: OutlinedButton(
          onPressed: onPressed,
          style: OutlinedButton.styleFrom(
            minimumSize: const Size.fromHeight(42),
            backgroundColor: background,
            foregroundColor: foreground,
            disabledBackgroundColor: background,
            disabledForegroundColor: foreground,
            side: BorderSide(color: border),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              SvgPicture.string(logo, width: 18, height: 18),
              const SizedBox(width: 10),
              Text(label, style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: foreground)),
            ],
          ),
        ),
      );
}
