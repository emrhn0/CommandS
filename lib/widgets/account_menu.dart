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
/// signed in, with a dot for what sync is doing. A click shows [AccountCard] in the sidebar
/// in place of the connections, and another click puts them back.
class AccountButton extends StatelessWidget {
  const AccountButton({super.key, this.inRail = false, this.canExpand = true});

  /// On the collapsed rail; the sidebar opens with the card, unless the
  /// window has no room for it ([canExpand]), when the card floats instead.
  final bool inRail;
  final bool canExpand;

  static Color? dotColor(SyncStatus status) => switch (status) {
        SyncStatus.upToDate => const Color(0xFF3FB950),
        SyncStatus.syncing || SyncStatus.signingIn => const Color(0xFF58A6FF),
        SyncStatus.needsKey || SyncStatus.confirmDeletes || SyncStatus.storageError => const Color(0xFFD29922),
        SyncStatus.offline => const Color(0xFF8B949E),
        SyncStatus.signedOut => null,
      };

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final sync = app.sync;
    if (sync == null) return const SizedBox.shrink();
    final open = app.accountPanelOpen && !inRail;
    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        final scheme = Theme.of(context).colorScheme;
        final initial = (sync.accountName ?? '').trim();
        final dot = sync.signedIn ? dotColor(sync.shownStatus) : null;
        return Tooltip(
          message: sync.signedIn ? (sync.accountName ?? tr('Account')) : tr('Sign in'),
          waitDuration: const Duration(milliseconds: 600),
          child: InkResponse(
            key: const Key('account-button'),
            onTap: () {
              if (inRail && !canExpand) {
                showAccountCard(context);
              } else {
                app.setAccountPanelOpen(!app.accountPanelOpen || inRail);
              }
            },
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
                        color: sync.signedIn ? scheme.primary.withValues(alpha: open ? 0.32 : 0.18) : Colors.transparent,
                        border: sync.signedIn && !open
                            ? null
                            : Border.all(color: open ? scheme.primary : AppPalette.of(context).border),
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

  /// Only a sync the user asked for says so; background rounds stay quiet.
  bool _syncingByHand = false;

  Future<void> _syncByHand(SyncService sync) async {
    setState(() => _syncingByHand = true);
    try {
      await _run(sync.sync);
    } finally {
      if (mounted) setState(() => _syncingByHand = false);
    }
  }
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
            _CopyButton(text: key.display),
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

  static String? _providerName(String? provider) => switch (provider) {
        'google' => 'Google',
        'github' => 'GitHub',
        _ => null,
      };

  Future<void> _signOut(SyncService sync) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AppDialog(
        title: tr('Sign out?'),
        icon: Icons.logout,
        width: 440,
        body: Text(
          tr('Sync stops on this computer. Everything on this computer stays, and you can sign in again any time. '
              'Another account has its own list; this one comes back when you sign in with this account.'),
          style: const TextStyle(fontSize: 13, height: 1.45),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.of(dialogContext).pop(false), child: Text(tr('Cancel'))),
          ElevatedButton(
            key: const Key('sync-sign-out-confirm'),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(tr('Sign out')),
          ),
        ],
      ),
    );
    if (ok == true && mounted) await _run(sync.signOut);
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
              'Your workspaces stay on this computer and no longer sync. Sign in again to confirm.'),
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
    var reached = true;
    await _run(() async {
      try {
        deleted = await sync.deleteAccount();
      } catch (e) {
        debugPrint('The account was not deleted: ${e.runtimeType}');
        reached = false;
      }
    });
    messenger?.showSnackBar(SnackBar(
      content: Text(deleted
          ? tr('Your account was deleted. Your workspaces are now only on this computer.')
          : !reached
              ? tr('The account was not deleted. Check your connection and try again.')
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

  String _statusText(SyncService sync) => switch (_syncingByHand ? SyncStatus.syncing : sync.shownStatus) {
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

  Widget _avatar(BuildContext context, String account, double size) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [scheme.primary, Color.lerp(scheme.primary, Colors.black, 0.35)!],
        ),
        boxShadow: [BoxShadow(color: scheme.primary.withValues(alpha: 0.35), blurRadius: 18, spreadRadius: -4)],
      ),
      child: Text(account.isEmpty ? '?' : account[0].toUpperCase(),
          style: TextStyle(fontSize: size * 0.42, fontWeight: FontWeight.w700, color: Colors.white)),
    );
  }

  /// Avatar, name, how it signed in and what sync is doing, centred like a profile.
  Widget _header(BuildContext context, SyncService sync) {
    final palette = AppPalette.of(context);
    final account = sync.accountName ?? '';
    final name = _providerName(sync.provider);
    return Column(
      children: [
        _avatar(context, account, 56),
        const SizedBox(height: 12),
        Text(account,
            textAlign: TextAlign.center,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
        if (name != null) ...[
          const SizedBox(height: 8),
          Container(
            key: const Key('sync-provider'),
            padding: const EdgeInsets.fromLTRB(4, 3, 10, 3),
            decoration: BoxDecoration(
              color: palette.panelAlt,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: palette.border),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Container(
                width: 16,
                height: 16,
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: sync.provider == 'github' ? const Color(0xFF24292F) : Colors.white,
                ),
                child: SvgPicture.string(sync.provider == 'github' ? _githubLogo : _googleLogo),
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(tr('Signed in with {provider}', {'provider': name}),
                    overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 11.5, color: palette.textDim)),
              ),
            ]),
          ),
        ],
      ],
    );
  }

  Widget _signedOut(BuildContext context, SyncService sync, TextStyle small) {
    final scheme = Theme.of(context).colorScheme;
    final palette = AppPalette.of(context);
    Widget benefit(IconData icon, String text) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Row(children: [
            Container(
              width: 28,
              height: 28,
              decoration: BoxDecoration(
                color: scheme.primary.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Icon(icon, size: 15, color: scheme.primary),
            ),
            const SizedBox(width: 12),
            Expanded(child: Text(text, style: TextStyle(fontSize: 12.5, height: 1.35, color: palette.text))),
          ]),
        );
    return Column(
      key: const Key('sync-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox(height: 16),
        Center(
          child: Container(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              boxShadow: [BoxShadow(color: scheme.primary.withValues(alpha: 0.28), blurRadius: 40, spreadRadius: 2)],
            ),
            child: const AppMark(size: 48),
          ),
        ),
        const SizedBox(height: 18),
        Text(tr('Your connections, everywhere'),
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700, letterSpacing: -0.2)),
        const SizedBox(height: 6),
        Text(tr('Sign in to sync across your computers.'), textAlign: TextAlign.center, style: small),
        const SizedBox(height: 20),
        _Section(children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Column(children: [
              benefit(Icons.sync_rounded, tr('The same folders and connections on all your computers')),
              benefit(Icons.lock_outline_rounded, tr('Passwords are always sent encrypted')),
              benefit(Icons.history_rounded, tr('Everything here stays, and backups keep being taken')),
            ]),
          ),
        ]),
        const SizedBox(height: 20),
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
          const SizedBox(height: 14),
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 1.6)),
            const SizedBox(width: 8),
            Text(tr('Continue in your browser.'), style: small),
          ]),
        ],
        if (sync.lastError != null && sync.status == SyncStatus.signedOut) ...[
          const SizedBox(height: 12),
          Text(tr('Sign-in did not finish. Try again.'),
              textAlign: TextAlign.center, style: TextStyle(fontSize: 12.5, color: scheme.error)),
        ],
        const SizedBox(height: 16),
        Text(tr('An account is optional. Without one, everything stays on this computer.'),
            textAlign: TextAlign.center, style: small.copyWith(fontSize: 11.5)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final sync = context.watch<AppState>().sync;
    final palette = AppPalette.of(context);
    final small = TextStyle(fontSize: 12, color: palette.textDim, height: 1.45);
    if (sync == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: sync,
      builder: (context, _) {
        final body = !sync.signedIn ? _signedOut(context, sync, small) : _signedIn(context, sync, small);
        return Padding(padding: const EdgeInsets.fromLTRB(14, 16, 14, 18), child: body);
      },
    );
  }

  Widget _signedIn(BuildContext context, SyncService sync, TextStyle small) {
    final palette = AppPalette.of(context);
    final scheme = Theme.of(context).colorScheme;
    final shown = _syncingByHand ? SyncStatus.syncing : sync.shownStatus;
    final dot = AccountButton.dotColor(shown);
    final statusText = shown == SyncStatus.confirmDeletes ? tr('Waiting for you') : _statusText(sync);
    return Column(
      key: const Key('sync-panel'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        const SizedBox(height: 4),
        _header(context, sync),
        if (sync.listSwitched) ...[
          const SizedBox(height: 12),
          Text(
            tr('This account has its own list. The list you had before is kept on this computer '
                'and comes back when you sign in with its account.'),
            key: const Key('sync-list-switched'),
            textAlign: TextAlign.center,
            style: small,
          ),
        ],
        const SizedBox(height: 20),
        _SectionTitle(tr('Sync')),
        _Section(children: [
          _SectionRow(
            leading: Icon(shown == SyncStatus.upToDate ? Icons.cloud_done_outlined : Icons.cloud_outlined, size: 17, color: dot ?? palette.textDim),
            title: Text(statusText,
                key: const Key('sync-status'),
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12.5)),
            trailing: IconButton(
              tooltip: tr('Sync now'),
              visualDensity: VisualDensity.compact,
              onPressed: _busy ? null : () => _syncByHand(sync),
              icon: const Icon(Icons.sync, size: 17),
            ),
          ),
          if (sync.shownStatus == SyncStatus.confirmDeletes)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Text(
                  tr('Another computer deleted {count} items. Delete them here too? A backup is taken first.',
                      {'count': '${sync.pendingDeletes}'}),
                  key: const Key('sync-confirm-deletes'),
                  style: const TextStyle(fontSize: 12.5, height: 1.45),
                ),
                const SizedBox(height: 10),
                OutlinedButton(
                  onPressed: _busy ? null : () => _run(() => sync.sync(allowDeletes: true)),
                  child: Text(tr('Delete them here too')),
                ),
                const SizedBox(height: 8),
                FilledButton(onPressed: _busy ? null : () => _run(sync.keepDeleted), child: Text(tr('Keep them'))),
              ]),
            ),
          if (sync.shownStatus == SyncStatus.needsKey)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                TextField(
                  key: const Key('sync-key-field'),
                  controller: _keyField,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
                  decoration: InputDecoration(isDense: true, hintText: 'XXXX-XXXX-XXXX-...', errorText: _keyError),
                  onSubmitted: (_) => _enterKey(sync),
                ),
                const SizedBox(height: 8),
                FilledButton(onPressed: _busy ? null : () => _enterKey(sync), child: Text(tr('Open'))),
              ]),
            ),
        ]),
        const SizedBox(height: 18),
        _SectionTitle(tr('Privacy')),
        _Section(children: [
          _SectionRow(
            key: const Key('sync-e2e'),
            leading: Icon(sync.e2e ? Icons.lock_rounded : Icons.lock_open_rounded,
                size: 17, color: sync.e2e ? scheme.primary : palette.textDim),
            title: Text(tr('End-to-end encryption'), style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500)),
            subtitle: Text(
              sync.e2e
                  ? tr('Only your computers can read your data, with your sync key.')
                  : tr('Passwords are stored encrypted on the server. For full privacy, turn on end-to-end encryption.'),
              style: small.copyWith(fontSize: 11.5),
            ),
            trailing: Transform.scale(
              scale: 0.8,
              child: Switch(
                value: sync.e2e,
                onChanged: _busy || sync.shownStatus == SyncStatus.needsKey ? null : (on) => _toggleE2e(sync, on),
              ),
            ),
            onTap: _busy || sync.shownStatus == SyncStatus.needsKey ? null : () => _toggleE2e(sync, !sync.e2e),
          ),
          if (sync.e2e && sync.shownStatus != SyncStatus.needsKey)
            _SectionRow(
              key: const Key('sync-show-key'),
              leading: Icon(Icons.key_outlined, size: 17, color: palette.textDim),
              title: Text(tr('Show sync key'), style: const TextStyle(fontSize: 12.5)),
              trailing: Icon(Icons.chevron_right_rounded, size: 18, color: palette.textDim),
              onTap: () => _showKey(sync),
            ),
        ]),
        const SizedBox(height: 22),
        OutlinedButton.icon(
          key: const Key('sync-sign-out'),
          style: OutlinedButton.styleFrom(
            minimumSize: const Size.fromHeight(38),
            side: BorderSide(color: palette.border),
            foregroundColor: palette.text,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          ),
          onPressed: _busy ? null : () => _signOut(sync),
          icon: const Icon(Icons.logout_rounded, size: 16),
          label: Text(tr('Sign out')),
        ),
        const SizedBox(height: 6),
        Center(
          child: TextButton(
            key: const Key('sync-delete-account'),
            style: TextButton.styleFrom(foregroundColor: scheme.error.withValues(alpha: 0.85)),
            onPressed: _busy ? null : () => _deleteAccount(sync),
            child: Text(tr('Delete account'), style: const TextStyle(fontSize: 12)),
          ),
        ),
      ],
    );
  }
}

/// A small caption above a [_Section], like the sidebar's own.
class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(left: 4, bottom: 6),
        child: Text(upper(text),
            style: TextStyle(fontSize: 10.5, letterSpacing: 0.7, color: AppPalette.of(context).textDim)),
      );
}

/// Rows grouped on one rounded surface, split by hairlines.
class _Section extends StatelessWidget {
  const _Section({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    return Container(
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: palette.panel,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: palette.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0) Divider(height: 1, thickness: 1, color: palette.border),
            children[i],
          ],
        ],
      ),
    );
  }
}

class _SectionRow extends StatelessWidget {
  const _SectionRow({super.key, required this.leading, required this.title, this.subtitle, this.trailing, this.onTap});

  final Widget leading;
  final Widget title;
  final Widget? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => InkWell(
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.fromLTRB(12, 10, trailing == null ? 12 : 4, 10),
          child: Row(
            crossAxisAlignment: subtitle == null ? CrossAxisAlignment.center : CrossAxisAlignment.start,
            children: [
              Padding(padding: EdgeInsets.only(top: subtitle == null ? 0 : 1), child: leading),
              const SizedBox(width: 10),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  title,
                  if (subtitle != null) ...[const SizedBox(height: 3), subtitle!],
                ]),
              ),
              if (trailing != null) trailing!,
            ],
          ),
        ),
      );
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
              Flexible(
                child: Text(label,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: foreground)),
              ),
            ],
          ),
        ),
      );
}

/// Copies [text], then says so on the button for a moment.
class _CopyButton extends StatefulWidget {
  const _CopyButton({required this.text});

  final String text;

  @override
  State<_CopyButton> createState() => _CopyButtonState();
}

class _CopyButtonState extends State<_CopyButton> {
  bool _copied = false;

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.text));
    if (!mounted) return;
    setState(() => _copied = true);
    await Future<void>.delayed(const Duration(seconds: 2));
    if (mounted) setState(() => _copied = false);
  }

  @override
  Widget build(BuildContext context) => TextButton.icon(
        key: const Key('sync-key-copy'),
        onPressed: _copy,
        icon: Icon(_copied ? Icons.check : Icons.copy, size: 16, color: _copied ? const Color(0xFF3FB950) : null),
        label: Text(_copied ? tr('Copied') : tr('Copy')),
      );
}
