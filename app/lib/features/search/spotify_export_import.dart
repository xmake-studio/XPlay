import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../imports/spotify_export.dart';
import '../../providers.dart';
import '../../ui/widgets/x_scrollbar.dart';

/// Imports a Spotify account-data export: any or all of its playlists, and
/// Liked Songs.
///
/// The export is the only way to get at a private playlist or at Liked Songs,
/// neither of which the Spotify API will hand over, and it needs no
/// credentials at all. Spotify emails a zip; this takes the zip as it arrives
/// or the folder it was unpacked into.
Future<void> showSpotifyExportImport(BuildContext context, WidgetRef ref) =>
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => const _SpotifyExportDialog(),
    );

class _SpotifyExportDialog extends ConsumerStatefulWidget {
  const _SpotifyExportDialog();

  @override
  ConsumerState<_SpotifyExportDialog> createState() =>
      _SpotifyExportDialogState();
}

class _SpotifyExportDialogState extends ConsumerState<_SpotifyExportDialog> {
  SpotifyExport? _export;
  XPlayFailure? _failure;
  bool _busy = false;

  /// What the progress bar is currently on, and how far through it is.
  String _progressLabel = '';
  int _partsDone = 0;
  int _partsTotal = 0;

  /// Playlists the user has ticked, by their position in the export.
  final Set<int> _chosen = {};
  bool _includeLiked = true;
  bool _likedAsPlaylist = true;
  bool _startDownloads = true;

  // ------------------------------------------------------------------ input

  Future<void> _pickZip() async {
    final picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['zip'],
      dialogTitle: 'Choose your Spotify data zip',
    );
    final path = picked?.files.singleOrNull?.path;
    if (path != null) await _read(path);
  }

  Future<void> _pickFolder() async {
    final path = await FilePicker.platform.getDirectoryPath(
      dialogTitle: 'Choose your unpacked Spotify data folder',
    );
    if (path != null) await _read(path);
  }

  Future<void> _read(String path) async {
    setState(() {
      _busy = true;
      _failure = null;
      _progressLabel = 'Reading ${p.basename(path)}';
    });

    try {
      final export = await ref.read(importServiceProvider).readSpotifyExport(path);
      if (!mounted) return;
      setState(() {
        _export = export;
        _busy = false;
        // Everything is ticked to start with, so choosing a subset is a matter
        // of unticking rather than of hunting through a long list.
        _chosen
          ..clear()
          ..addAll(List.generate(export.playlists.length, (index) => index));
        _includeLiked = export.likedSongs.isNotEmpty;
      });
    } on XPlayFailure catch (failure) {
      if (!mounted) return;
      setState(() {
        _failure = failure;
        _busy = false;
      });
    }
  }

  // ----------------------------------------------------------------- import

  int get _selectedTrackCount {
    final export = _export;
    if (export == null) return 0;
    var total = _includeLiked ? export.likedSongs.length : 0;
    for (final index in _chosen) {
      total += export.playlists[index].length;
    }
    return total;
  }

  Future<void> _import() async {
    final export = _export;
    if (export == null) return;

    setState(() {
      _busy = true;
      _partsDone = 0;
      _partsTotal = 0;
      _progressLabel = 'Adding to your library';
    });

    try {
      final result = await ref.read(importServiceProvider).importSpotifyExport(
            export,
            quality: ref.read(settingsProvider).downloadQuality,
            playlists: [
              for (final index in _chosen.toList()..sort())
                export.playlists[index],
            ],
            includeLikedSongs: _includeLiked,
            likedSongsAsPlaylist: _likedAsPlaylist,
            startDownloads: _startDownloads,
            onProgress: (name, done, total) {
              if (!mounted) return;
              setState(() {
                _progressLabel = name;
                _partsDone = done;
                _partsTotal = total;
              });
            },
          );

      if (!mounted) return;
      invalidateLibraryFrom(ref);
      Navigator.pop(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(result.summary)),
      );
    } on XPlayFailure catch (failure) {
      if (!mounted) return;
      setState(() {
        _failure = failure;
        _busy = false;
      });
    }
  }

  // ------------------------------------------------------------------- view

  @override
  Widget build(BuildContext context) {
    final export = _export;

    return AlertDialog(
      title: const Text('Import from a Spotify export'),
      content: SizedBox(
        width: 620,
        height: 480,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_busy) ...[
              LinearProgressIndicator(
                value: _partsTotal == 0 ? null : _partsDone / _partsTotal,
              ),
              const SizedBox(height: XSpace.sm),
              Text(
                _partsTotal == 0
                    ? _progressLabel
                    : '$_progressLabel · $_partsDone of $_partsTotal',
                style: Theme.of(context).textTheme.bodySmall,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              const SizedBox(height: XSpace.md),
            ],
            if (_failure != null) ...[
              _FailureNote(failure: _failure!),
              const SizedBox(height: XSpace.md),
            ],
            Expanded(
              child: export == null
                  ? _Instructions(
                      busy: _busy,
                      onPickZip: _pickZip,
                      onPickFolder: _pickFolder,
                    )
                  : _Contents(
                      export: export,
                      chosen: _chosen,
                      includeLiked: _includeLiked,
                      likedAsPlaylist: _likedAsPlaylist,
                      startDownloads: _startDownloads,
                      enabled: !_busy,
                      onToggle: (index) => setState(() {
                        if (!_chosen.remove(index)) _chosen.add(index);
                      }),
                      onToggleAll: () => setState(() {
                        if (_chosen.length == export.playlists.length) {
                          _chosen.clear();
                          _includeLiked = false;
                        } else {
                          _chosen.addAll(
                            List.generate(
                              export.playlists.length,
                              (index) => index,
                            ),
                          );
                          _includeLiked = export.likedSongs.isNotEmpty;
                        }
                      }),
                      onIncludeLiked: (value) =>
                          setState(() => _includeLiked = value),
                      onLikedAsPlaylist: (value) =>
                          setState(() => _likedAsPlaylist = value),
                      onStartDownloads: (value) =>
                          setState(() => _startDownloads = value),
                    ),
            ),
          ],
        ),
      ),
      actions: [
        if (export != null)
          TextButton(
            onPressed: _busy ? null : () => setState(() => _export = null),
            child: const Text('Choose another'),
          ),
        TextButton(
          onPressed: _busy ? null : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _busy || export == null || _selectedTrackCount == 0
              ? null
              : _import,
          child: Text(
            export == null
                ? 'Import'
                : 'Import ${Fmt.count(_selectedTrackCount, 'track')}',
          ),
        ),
      ],
    );
  }
}

/// Shown before a file has been picked: how to get an export, and the two ways
/// to hand one over.
class _Instructions extends StatelessWidget {
  const _Instructions({
    required this.busy,
    required this.onPickZip,
    required this.onPickFolder,
  });

  final bool busy;
  final VoidCallback onPickZip;
  final VoidCallback onPickFolder;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Everything in your account, without an API key',
          style: theme.textTheme.titleSmall,
        ),
        const SizedBox(height: XSpace.sm),
        Text(
          'Spotify will send you a copy of your account data from '
          'Privacy Settings > Download your data. It arrives as a zip and '
          'contains every playlist you own — private ones included — and your '
          'Liked Songs, which no link can reach.',
          style: theme.textTheme.bodyMedium,
        ),
        const SizedBox(height: XSpace.md),
        Text(
          'The export has no audio in it, only track lists. XPlay finds each '
          'song on a source it can actually download from, the same way a '
          'pasted Spotify link works.',
          style: theme.textTheme.bodySmall,
        ),
        const SizedBox(height: XSpace.lg),
        Row(
          children: [
            FilledButton.icon(
              onPressed: busy ? null : onPickZip,
              icon: const Icon(Icons.folder_zip_outlined, size: 17),
              label: const Text('Choose the zip'),
            ),
            const SizedBox(width: XSpace.sm),
            OutlinedButton.icon(
              onPressed: busy ? null : onPickFolder,
              icon: const Icon(Icons.folder_open, size: 17),
              label: const Text('Choose a folder'),
            ),
          ],
        ),
      ],
    );
  }
}

/// The playlists and Liked Songs found in an export, ready to be ticked.
class _Contents extends StatelessWidget {
  const _Contents({
    required this.export,
    required this.chosen,
    required this.includeLiked,
    required this.likedAsPlaylist,
    required this.startDownloads,
    required this.enabled,
    required this.onToggle,
    required this.onToggleAll,
    required this.onIncludeLiked,
    required this.onLikedAsPlaylist,
    required this.onStartDownloads,
  });

  final SpotifyExport export;
  final Set<int> chosen;
  final bool includeLiked;
  final bool likedAsPlaylist;
  final bool startDownloads;
  final bool enabled;
  final ValueChanged<int> onToggle;
  final VoidCallback onToggleAll;
  final ValueChanged<bool> onIncludeLiked;
  final ValueChanged<bool> onLikedAsPlaylist;
  final ValueChanged<bool> onStartDownloads;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final allChosen = chosen.length == export.playlists.length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '${Fmt.count(export.playlists.length, 'playlist')} · '
                '${Fmt.count(export.likedSongs.length, 'liked song')}'
                '${export.accountName == null ? '' : ' · ${export.accountName}'}',
                style: theme.textTheme.bodySmall,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            TextButton(
              onPressed: enabled ? onToggleAll : null,
              child: Text(allChosen ? 'Select none' : 'Select all'),
            ),
          ],
        ),
        for (final warning in export.warnings)
          Text(
            warning,
            style: theme.textTheme.bodySmall
                ?.copyWith(color: context.colors.warning),
          ),
        const Divider(height: XSpace.md),
        Expanded(
          child: XScrollbar(
            builder: (context, controller) => ListView(
              controller: controller,
              primary: false,
              children: [
                if (export.likedSongs.isNotEmpty)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: includeLiked,
                    onChanged: enabled
                        ? (value) => onIncludeLiked(value ?? false)
                        : null,
                    secondary: const Icon(Icons.favorite_border, size: 18),
                    title: const Text('Liked Songs'),
                    subtitle: Text(
                      Fmt.count(export.likedSongs.length, 'track'),
                    ),
                  ),
                for (final (index, playlist) in export.playlists.indexed)
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: chosen.contains(index),
                    onChanged:
                        enabled ? (_) => onToggle(index) : null,
                    secondary:
                        const Icon(Icons.queue_music_outlined, size: 18),
                    title: Text(
                      playlist.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      [
                        Fmt.count(playlist.length, 'track'),
                        if (playlist.skippedItems > 0)
                          '${playlist.skippedItems} skipped',
                        if (playlist.lastModified != null)
                          'edited ${Fmt.date(playlist.lastModified!)}',
                      ].join(' · '),
                    ),
                  ),
              ],
            ),
          ),
        ),
        const Divider(height: XSpace.md),
        if (includeLiked)
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            value: likedAsPlaylist,
            onChanged: enabled ? onLikedAsPlaylist : null,
            title: Text(
              'Keep Liked Songs as a playlist',
              style: theme.textTheme.labelLarge,
            ),
            subtitle: Text(
              'Off puts the tracks in your library and nowhere else.',
              style: theme.textTheme.bodySmall,
            ),
          ),
        SwitchListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          value: startDownloads,
          onChanged: enabled ? onStartDownloads : null,
          title: Text(
            'Start downloading now',
            style: theme.textTheme.labelLarge,
          ),
          subtitle: Text(
            'Off imports the track lists only. To fetch them later, select '
            'them in your library and choose Download again.',
            style: theme.textTheme.bodySmall,
          ),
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
        padding: const EdgeInsets.all(XSpace.sm),
        decoration: BoxDecoration(
          color: context.colors.surfaceRaised,
          borderRadius: XRadius.allSmall,
          border: Border.all(color: context.colors.error),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              failure.message,
              style: Theme.of(context)
                  .textTheme
                  .labelLarge
                  ?.copyWith(color: context.colors.error),
            ),
            if (failure.hint != null)
              Text(
                failure.hint!,
                style: Theme.of(context).textTheme.bodySmall,
              ),
          ],
        ),
      );
}
