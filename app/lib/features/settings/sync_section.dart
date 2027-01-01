import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../providers.dart';
import '../../sources/spotify_account.dart';
import '../../sync/sync_service.dart';

/// Sign-in and sync controls for the self-hosted server.
class SyncSection extends ConsumerStatefulWidget {
  const SyncSection({super.key});

  @override
  ConsumerState<SyncSection> createState() => _SyncSectionState();
}

class _SyncSectionState extends ConsumerState<SyncSection> {
  final TextEditingController _server = TextEditingController();
  final TextEditingController _username = TextEditingController();
  final TextEditingController _password = TextEditingController();

  bool _busy = false;
  XPlayFailure? _failure;

  @override
  void initState() {
    super.initState();
    final settings = ref.read(settingsProvider);
    _server.text = settings.syncServerUrl ?? '';
    _username.text = settings.syncUsername ?? '';
  }

  @override
  void dispose() {
    _server.dispose();
    _username.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    setState(() {
      _busy = true;
      _failure = null;
    });
    try {
      await action();
    } on XPlayFailure catch (failure) {
      if (mounted) setState(() => _failure = failure);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _signIn() => _run(() async {
        await ref.read(syncServiceProvider).signIn(
              serverUrl: _server.text,
              username: _username.text,
              password: _password.text,
            );
        // The password is never stored; only the returned token is.
        _password.clear();
      });

  Future<void> _syncNow() => _run(() async {
        await ref.read(syncServiceProvider).synchronise();
        if (mounted) invalidateLibraryFrom(ref);
      });

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final sync = ref.watch(syncServiceProvider);
    final status = sync.status;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Sync your library between devices through a server you run '
          'yourself. Track details and playlists are synced; audio files stay '
          'on each device.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: XSpace.md),

        if (settings.isSignedIn) ...[
          Row(
            children: [
              Icon(Icons.cloud_done, size: 17, color: context.colors.success),
              const SizedBox(width: XSpace.sm),
              Expanded(
                child: Text(
                  'Signed in as ${settings.syncUsername} · '
                  '${Uri.tryParse(settings.syncServerUrl ?? '')?.host ?? ''}',
                  style: Theme.of(context).textTheme.labelLarge,
                ),
              ),
            ],
          ),
          const SizedBox(height: XSpace.xs),
          Text(
            switch (status.phase) {
              SyncPhase.idle => status.lastSyncedAt == null
                  ? 'Not synced yet'
                  : 'Last synced ${Fmt.relativeDate(status.lastSyncedAt!)}',
              SyncPhase.connecting => 'Connecting',
              SyncPhase.pushing => 'Sending your changes',
              SyncPhase.pulling => 'Receiving changes',
              // The queued count only appears when there is one, because most
              // syncs bring nothing that needs fetching and a permanent
              // "downloading 0" reads as a fault.
              SyncPhase.done => 'Up to date · sent ${status.pushed}, '
                  'received ${status.pulled}${status.queued == 0 ? '' : ', '
                      'downloading ${status.queued}'}',
              SyncPhase.failed => 'Last sync failed',
            },
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: XSpace.md),
          Wrap(
            spacing: XSpace.sm,
            runSpacing: XSpace.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton.icon(
                onPressed: _busy || status.isRunning ? null : _syncNow,
                icon: const Icon(Icons.sync, size: 17),
                label: const Text('Sync now'),
              ),
              OutlinedButton(
                onPressed: _busy
                    ? null
                    : () => _run(() => ref.read(syncServiceProvider).signOut()),
                child: const Text('Sign out'),
              ),
            ],
          ),
        ] else ...[
          TextField(
            controller: _server,
            enabled: !_busy,
            decoration: const InputDecoration(
              labelText: 'Server address',
              hintText: 'https://music.example.com',
            ),
          ),
          const SizedBox(height: XSpace.sm),
          TextField(
            controller: _username,
            enabled: !_busy,
            decoration: const InputDecoration(labelText: 'Username'),
          ),
          const SizedBox(height: XSpace.sm),
          TextField(
            controller: _password,
            enabled: !_busy,
            obscureText: true,
            onSubmitted: (_) => _signIn(),
            decoration: const InputDecoration(labelText: 'Password'),
          ),
          const SizedBox(height: XSpace.md),
          Row(
            children: [
              FilledButton(
                onPressed: _busy ? null : _signIn,
                child: Text(_busy ? 'Signing in' : 'Sign in'),
              ),
            ],
          ),
          const SizedBox(height: XSpace.sm),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            dense: true,
            value: settings.allowInsecureSync,
            onChanged: (value) => ref
                .read(settingsControllerProvider)
                .update((current) => current.copyWith(allowInsecureSync: value)),
            title: Text(
              'Allow sync over plain http',
              style: Theme.of(context).textTheme.labelLarge,
            ),
            subtitle: Text(
              'Only for a private network you trust. Without HTTPS your '
              'password travels in clear text.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ],

        if (_failure != null) ...[
          const SizedBox(height: XSpace.md),
          _FailureNote(failure: _failure!),
        ],
      ],
    );
  }
}

/// Spotify API credentials, needed to read playlists.
class SpotifySection extends ConsumerStatefulWidget {
  const SpotifySection({super.key});

  @override
  ConsumerState<SpotifySection> createState() => _SpotifySectionState();
}

class _SpotifySectionState extends ConsumerState<SpotifySection> {
  final TextEditingController _id = TextEditingController();
  final TextEditingController _secret = TextEditingController();

  @override
  void initState() {
    super.initState();
    final settings = ref.read(settingsProvider);
    _id.text = settings.spotifyClientId ?? '';
    _secret.text = settings.spotifyClientSecret ?? '';
  }

  @override
  void dispose() {
    _id.dispose();
    _secret.dispose();
    super.dispose();
  }

  void _save() {
    ref.read(settingsControllerProvider).update(
          (current) => current.copyWith(
            spotifyClientId: _id.text.trim(),
            spotifyClientSecret: _secret.text.trim(),
          ),
        );
    ref.read(settingsControllerProvider).flush();
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Spotify credentials saved')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final configured = settings.hasSpotifyCredentials;
    final connected = settings.hasSpotifyAccount;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'To import Spotify playlists, create a free app at '
          'developer.spotify.com and paste its Client ID and Secret here. '
          'Reading a public playlist needs both, and never signs in to your '
          'account.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: XSpace.sm),
        Text(
          'Liked Songs is different: it is not public, so it needs your '
          'permission rather than a secret. Add '
          '${SpotifyAccount.redirectUri} to the same app as a Redirect URI, '
          'then use "Liked Songs" on the Import screen to connect. That is '
          'the only way to get them in the order you liked them — the data '
          'export carries no dates at all.'
          '${connected ? ' This account is connected; the import screen can '
              'disconnect it, and you can revoke it on your Spotify account '
              'page.' : ''}',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: XSpace.md),
        TextField(
          controller: _id,
          decoration: const InputDecoration(labelText: 'Client ID'),
        ),
        const SizedBox(height: XSpace.sm),
        TextField(
          controller: _secret,
          obscureText: true,
          decoration: const InputDecoration(labelText: 'Client Secret'),
        ),
        const SizedBox(height: XSpace.md),
        Row(
          children: [
            FilledButton(onPressed: _save, child: const Text('Save')),
            const SizedBox(width: XSpace.md),
            if (configured)
              Row(
                children: [
                  Icon(Icons.check_circle_outline,
                      size: 15, color: context.colors.success),
                  SizedBox(width: 5),
                  Text(
                    'Configured',
                    style: TextStyle(fontSize: 12, color: context.colors.textTertiary),
                  ),
                ],
              ),
          ],
        ),
      ],
    );
  }
}

class _FailureNote extends StatelessWidget {
  const _FailureNote({required this.failure});

  final XPlayFailure failure;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(XSpace.md),
        decoration: BoxDecoration(
          color: context.colors.surfaceRaised,
          borderRadius: XRadius.allMedium,
          border: Border.all(color: context.colors.error),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              failure.message,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: context.colors.error,
              ),
            ),
            if (failure.hint != null) ...[
              const SizedBox(height: 3),
              Text(
                failure.hint!,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ],
        ),
      );
}
