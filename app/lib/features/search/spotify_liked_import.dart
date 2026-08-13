import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../imports/spotify_account_service.dart';
import '../../imports/spotify_liked_list.dart';
import '../../providers.dart';
import '../../sources/spotify_account.dart';

/// Imports Liked Songs in the order they were liked.
///
/// The account-data export cannot do this. It carries no dates at all, and its
/// track order has no relation to the library's, so a library imported from it
/// is in an order nobody chose. Two routes here can:
///
///  * the account itself, over Spotify's own library endpoint, which needs a
///    developer app registered first;
///  * a list captured from the web player by `tool/spotify_liked_songs.js`,
///    which needs nothing registered at all — the page already shows the
///    songs, in order, with a "Date added" column.
///
/// Both produce the same thing and go through the same import, so the library
/// ends up identical either way.
Future<void> showSpotifyLikedImport(BuildContext context, WidgetRef ref) =>
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => const _LikedImportDialog(),
    );

class _LikedImportDialog extends ConsumerStatefulWidget {
  const _LikedImportDialog();

  @override
  ConsumerState<_LikedImportDialog> createState() => _LikedImportDialogState();
}

class _LikedImportDialogState extends ConsumerState<_LikedImportDialog> {
  XPlayFailure? _failure;
  bool _busy = false;
  bool _startDownloads = true;

  /// The consent URL, kept so it can be copied when no browser opened.
  String? _consentUrl;

  String _status = '';
  int _done = 0;
  int _total = 0;

  SpotifyAccountService get _account => ref.read(spotifyAccountProvider);

  Future<void> _run(Future<void> Function() action, String label) async {
    setState(() {
      _busy = true;
      _failure = null;
      _status = label;
    });
    try {
      await action();
    } on XPlayFailure catch (failure) {
      if (mounted) setState(() => _failure = failure);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _connect() => _run(
        () => _account.connect(
          onUrl: (url) {
            if (mounted) setState(() => _consentUrl = url);
          },
        ),
        'Waiting for you to allow XPlay in your browser',
      );

  Future<void> _importFromAccount() => _run(
        () => _apply(
          () => _account.likedSongs(
            onProgress: (done, total) {
              if (!mounted) return;
              setState(() {
                _done = done;
                _total = total;
                _status = 'Reading your Liked Songs';
              });
            },
          ),
        ),
        'Reading your Liked Songs',
      );

  Future<void> _importFromFile() async {
    final picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['json'],
      dialogTitle: 'Choose the captured spotify-liked-songs.json',
    );
    final path = picked?.files.singleOrNull?.path;
    if (path == null) return;
    await _run(
      () => _apply(() => SpotifyLikedList.read(path)),
      'Reading the captured list',
    );
  }

  /// Imports whatever [read] produces and puts Liked Songs into that order.
  ///
  /// Shared by both routes: past this point a list of songs newest-first is a
  /// list of songs newest-first, whatever produced it.
  Future<void> _apply(Future<List<SpotifySavedTrack>> Function() read) async {
    final saved = await read();
    if (!mounted) return;

    setState(() {
      _status = 'Adding ${Fmt.count(saved.length, 'song')} to your library';
      _done = 0;
      _total = 0;
    });

    final result = await ref.read(importServiceProvider).importLikedFromAccount(
          saved,
          quality: ref.read(settingsProvider).downloadQuality,
          startDownloads: _startDownloads,
        );

    if (!mounted) return;
    invalidateLibraryFrom(ref);
    Navigator.pop(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          '${Fmt.count(saved.length, 'liked song')} in order · '
          '${result.summary}',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final connected = ref.watch(settingsProvider).hasSpotifyAccount;
    final canConnect = _account.canConnect;

    return AlertDialog(
      title: const Text('Liked Songs, in the order you liked them'),
      content: SizedBox(
        width: 580,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Your Spotify data export lists your liked songs but not when '
                'you liked any of them, and not in the order Spotify shows '
                'them. Either route below has the real order. Songs already in '
                'your library are starred where they are — nothing is imported '
                'twice.',
                style: theme.textTheme.bodyMedium,
              ),
              const SizedBox(height: XSpace.lg),

              Text('From the web player', style: theme.textTheme.titleSmall),
              const SizedBox(height: XSpace.xs),
              Text(
                'Nothing to register: open your Liked Songs in a browser, '
                'paste tool/spotify_liked_songs.js into the developer console, '
                'and it saves the list as a file. Then load it here.',
                style: theme.textTheme.bodySmall,
              ),
              const SizedBox(height: XSpace.sm),
              Align(
                alignment: Alignment.centerLeft,
                child: FilledButton.icon(
                  onPressed: _busy ? null : _importFromFile,
                  icon: const Icon(Icons.upload_file, size: 17),
                  label: const Text('Load a captured list'),
                ),
              ),

              const Divider(height: XSpace.xl),

              Text('From your account', style: theme.textTheme.titleSmall),
              const SizedBox(height: XSpace.xs),
              Text(
                connected
                    ? 'This account is connected. Reading it again picks up '
                        'anything you have liked since.'
                    : 'Signs in to Spotify itself and reads your library — the '
                        'password is typed into Spotify, never here, and XPlay '
                        'asks only for permission to read.',
                style: theme.textTheme.bodySmall,
              ),
              if (!canConnect) ...[
                const SizedBox(height: XSpace.sm),
                _Note(
                  'Needs a Client ID in Settings, and '
                  '${SpotifyAccount.redirectUri} registered as a redirect URI '
                  'on developer.spotify.com. No client secret.',
                ),
              ],
              const SizedBox(height: XSpace.sm),
              Row(
                children: [
                  FilledButton.icon(
                    onPressed: _busy || !canConnect
                        ? null
                        : (connected ? _importFromAccount : _connect),
                    icon: Icon(connected ? Icons.favorite : Icons.link, size: 17),
                    label: Text(connected ? 'Read my account' : 'Connect'),
                  ),
                  if (connected) ...[
                    const SizedBox(width: XSpace.sm),
                    TextButton(
                      onPressed: _busy
                          ? null
                          : () {
                              _account.disconnect();
                              setState(() => _consentUrl = null);
                            },
                      child: const Text('Disconnect'),
                    ),
                  ],
                ],
              ),
              if (_consentUrl != null && !connected) ...[
                const SizedBox(height: XSpace.sm),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        'If no browser opened, copy the sign-in link.',
                        style: theme.textTheme.bodySmall,
                      ),
                    ),
                    TextButton.icon(
                      onPressed: () => Clipboard.setData(
                        ClipboardData(text: _consentUrl!),
                      ),
                      icon: const Icon(Icons.copy, size: 15),
                      label: const Text('Copy link'),
                    ),
                  ],
                ),
              ],

              const Divider(height: XSpace.xl),

              SwitchListTile(
                dense: true,
                contentPadding: EdgeInsets.zero,
                value: _startDownloads,
                onChanged: _busy
                    ? null
                    : (value) => setState(() => _startDownloads = value),
                title: Text(
                  'Start downloading anything new',
                  style: theme.textTheme.labelLarge,
                ),
                subtitle: Text(
                  'Off puts the songs in your library and leaves the audio for '
                  'later. Songs you already have are never fetched again.',
                  style: theme.textTheme.bodySmall,
                ),
              ),

              if (_busy) ...[
                const SizedBox(height: XSpace.md),
                LinearProgressIndicator(
                  value: _total == 0 ? null : _done / _total,
                ),
                const SizedBox(height: XSpace.sm),
                Text(
                  _total == 0 ? _status : '$_status · $_done of $_total',
                  style: theme.textTheme.bodySmall,
                ),
              ],
              if (_failure != null) ...[
                const SizedBox(height: XSpace.md),
                _Note(_failure!.message, hint: _failure!.hint, error: true),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    );
  }
}

class _Note extends StatelessWidget {
  const _Note(this.message, {this.hint, this.error = false});

  final String message;
  final String? hint;
  final bool error;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(XSpace.sm),
        decoration: BoxDecoration(
          color: context.colors.surfaceRaised,
          borderRadius: XRadius.allSmall,
          border: Border.all(
            color: error ? context.colors.error : context.colors.divider,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              message,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: error ? context.colors.error : null,
                  ),
            ),
            if (hint != null)
              Text(hint!, style: Theme.of(context).textTheme.bodySmall),
          ],
        ),
      );
}
