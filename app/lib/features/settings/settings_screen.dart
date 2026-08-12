import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/app_log.dart';
import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../data/settings/app_settings.dart';
import '../../providers.dart';
import '../../ui/widgets/x_scrollbar.dart';
import 'sync_section.dart';

class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final controller = ref.watch(settingsControllerProvider);
    final player = ref.watch(playerProvider);
    final stats = ref.watch(libraryStatsProvider);
    final services = ref.watch(servicesProvider);

    return ListView(
      primary: false,
      padding: const EdgeInsets.all(XSpace.lg),
      children: [
        Text('Settings', style: Theme.of(context).textTheme.titleLarge),
        const SizedBox(height: XSpace.xl),

        // ---- Appearance ---------------------------------------------------
        const _SectionTitle('Appearance'),
        _Card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.only(bottom: XSpace.sm),
                child: Text(
                  'Theme',
                  style: Theme.of(context).textTheme.labelLarge,
                ),
              ),
              RadioGroup<AppThemeMode>(
                groupValue: settings.themeMode,
                onChanged: (value) => controller.update(
                  (current) => current.copyWith(themeMode: value),
                ),
                child: Column(
                  children: [
                    for (final mode in AppThemeMode.values)
                      RadioListTile<AppThemeMode>(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        value: mode,
                        title: Text(mode.label),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: XSpace.xl),

        // ---- Downloads ----------------------------------------------------
        const _SectionTitle('Downloads'),
        _Card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.only(bottom: XSpace.sm),
                child: Text(
                  'Default quality',
                  style: Theme.of(context).textTheme.labelLarge,
                ),
              ),
              RadioGroup<AudioQuality>(
                groupValue: settings.downloadQuality,
                onChanged: (value) => controller.update(
                  (current) => current.copyWith(downloadQuality: value),
                ),
                child: Column(
                  children: [
                    for (final quality in AudioQuality.values)
                      RadioListTile<AudioQuality>(
                        contentPadding: EdgeInsets.zero,
                        dense: true,
                        value: quality,
                        title: Row(
                          children: [
                            Text(quality.label),
                            const SizedBox(width: XSpace.sm),
                            Text(
                              '~${quality.nominalKbps} kbps',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ),
                        subtitle: Text(
                          quality.blurb,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ),
                  ],
                ),
              ),
              const Divider(height: XSpace.xl),
              _Stepper(
                label: 'Downloads at once',
                value: settings.maxConcurrentDownloads,
                min: 1,
                max: 8,
                onChanged: (value) => controller.update(
                  (current) => current.copyWith(maxConcurrentDownloads: value),
                ),
              ),
            ],
          ),
        ),

        // ---- Playback -----------------------------------------------------
        const _SectionTitle('Playback'),
        _Card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Volume curve',
                style: Theme.of(context).textTheme.labelLarge,
              ),
              Text(
                'How steeply the volume slider drops off. A wider range gives '
                'finer control when listening quietly.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: XSpace.sm),
              Row(
                children: [
                  Expanded(
                    child: Slider(
                      value: settings.volumeRangeDb,
                      min: 30,
                      max: 90,
                      divisions: 12,
                      onChanged: player.setVolumeCurveRange,
                    ),
                  ),
                  SizedBox(
                    width: 64,
                    child: Text(
                      '${settings.volumeRangeDb.round()} dB',
                      textAlign: TextAlign.right,
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                  ),
                ],
              ),
              Text(
                'Slider at 50% is currently '
                '${settings.volumeCurve.formatDecibels(0.5)}.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),

        // ---- Lyrics and metadata -------------------------------------------
        const _SectionTitle('Lyrics and artwork'),
        _Card(
          child: Column(
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: settings.autoFetchLyrics,
                onChanged: (value) => controller.update(
                  (current) => current.copyWith(autoFetchLyrics: value),
                ),
                title: const Text('Find lyrics automatically'),
                subtitle: Text(
                  'Looks up synced lyrics for each track as it is added.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                value: settings.autoFetchArtwork,
                onChanged: (value) => controller.update(
                  (current) => current.copyWith(autoFetchArtwork: value),
                ),
                title: const Text('Find cover art automatically'),
                subtitle: Text(
                  'Downloads album art when a track has none.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ],
          ),
        ),

        // ---- Sync -----------------------------------------------------------
        const _SectionTitle('Sync'),
        const _Card(child: SyncSection()),

        // ---- Imports --------------------------------------------------------
        const _SectionTitle('Imports'),
        const _Card(child: SpotifySection()),

        // ---- Storage --------------------------------------------------------
        const _SectionTitle('Storage'),
        _Card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _StatRow(
                label: 'Tracks in library',
                value: '${stats.trackCount}',
              ),
              _StatRow(
                label: 'Downloaded',
                value: '${stats.downloadedCount}',
              ),
              _StatRow(
                label: 'Audio files',
                value: Fmt.bytes(stats.audioBytes),
              ),
              _StatRow(
                label: 'Database',
                value: Fmt.bytes(stats.databaseBytes),
              ),
              const Divider(height: XSpace.xl),
              _LibraryFolder(currentPath: services.storage.root.path),
            ],
          ),
        ),

        // ---- Diagnostics ----------------------------------------------------
        const _SectionTitle('Diagnostics'),
        _Card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'If something goes wrong, the log below is what to share.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              // The on-disk copy is the one that survives a crash: the buffer
              // below only holds this session, and a session that ended badly
              // takes it with it.
              if (log.logFilePath != null) ...[
                const SizedBox(height: XSpace.xs),
                SelectableText(
                  'Kept across restarts at ${log.logFilePath}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
              const SizedBox(height: XSpace.sm),
              Row(
                children: [
                  OutlinedButton.icon(
                    onPressed: () async {
                      await Clipboard.setData(
                        ClipboardData(text: log.dump()),
                      );
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Log copied')),
                        );
                      }
                    },
                    icon: const Icon(Icons.copy, size: 16),
                    label: const Text('Copy log'),
                  ),
                  const SizedBox(width: XSpace.sm),
                  OutlinedButton(
                    onPressed: () => showDialog<void>(
                      context: context,
                      builder: (context) => const _LogDialog(),
                    ),
                    child: const Text('View log'),
                  ),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: XSpace.xxl),
      ],
    );
  }
}

/// Where downloads and covers are kept, and how to point that somewhere else.
///
/// Every path in the database is stored relative to this root, which is what
/// makes moving the library a matter of moving a folder and saying where it
/// went. The app deliberately does not copy anything itself: a music library is
/// tens of gigabytes, the move is the file manager's job, and a copy that ran
/// out of disk halfway would be far worse than an instruction.
class _LibraryFolder extends ConsumerWidget {
  const _LibraryFolder({required this.currentPath});

  final String currentPath;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final isCustom = settings.mediaRootOverride != null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Library folder', style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 2),
        SelectableText(
          currentPath,
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: XSpace.sm),
        Text(
          'Downloads, covers and the database all live here. Moving it takes '
          'effect the next time XPlay starts, so copy the folder across first '
          'and then point this at where you put it.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: XSpace.sm),
        Row(
          children: [
            OutlinedButton.icon(
              onPressed: () => _choose(context, ref),
              icon: const Icon(Icons.folder_open, size: 16),
              label: const Text('Change folder'),
            ),
            if (isCustom) ...[
              const SizedBox(width: XSpace.sm),
              TextButton(
                onPressed: () => _apply(context, ref, null),
                child: const Text('Use the default'),
              ),
            ],
          ],
        ),
      ],
    );
  }

  Future<void> _choose(BuildContext context, WidgetRef ref) async {
    final chosen = await FilePicker.platform.getDirectoryPath(
      dialogTitle: 'Choose a folder for the XPlay library',
    );
    if (chosen == null || !context.mounted) return;
    await _apply(context, ref, chosen);
  }

  Future<void> _apply(
    BuildContext context,
    WidgetRef ref,
    String? path,
  ) async {
    ref
        .read(settingsControllerProvider)
        .update((current) => current.copyWith(mediaRootOverride: path));
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Restart XPlay to finish'),
        content: Text(
          path == null
              ? 'The library will go back to its default folder when XPlay '
                  'next starts. Move the existing folder\'s contents there '
                  'before restarting, or the tracks will look missing.'
              : 'The library will be read from:\n\n$path\n\nCopy the contents '
                  'of the old folder there before restarting, or the tracks '
                  'will look missing.',
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Got it'),
          ),
        ],
      ),
    );
  }
}

class _LogDialog extends StatelessWidget {
  const _LogDialog();

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: const Text('Recent log'),
        content: SizedBox(
          width: 640,
          height: 420,
          child: XScrollbar(
            builder: (context, controller) => ListView(
              controller: controller,
              primary: false,
              children: [
                for (final entry in log.entries.reversed)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 3),
                    child: Text(
                      entry.format(),
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 11,
                        color: switch (entry.level) {
                          LogLevel.error => context.colors.error,
                          LogLevel.warn => context.colors.warning,
                          _ => context.colors.textSecondary,
                        },
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      );
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: XSpace.sm, top: XSpace.lg),
        child: Text(
          text.toUpperCase(),
          style: Theme.of(context).textTheme.labelSmall,
        ),
      );
}

class _Card extends StatelessWidget {
  const _Card({required this.child});

  final Widget child;

  // A Material rather than a Container: ListTile and SwitchListTile paint
  // their background and selection onto the nearest Material ancestor, and a
  // DecoratedBox in between hides them.
  @override
  Widget build(BuildContext context) => Material(
        color: context.colors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: XRadius.allLarge,
          side: BorderSide(color: context.colors.divider),
        ),
        child: Padding(
          padding: const EdgeInsets.all(XSpace.lg),
          child: child,
        ),
      );
}

class _StatRow extends StatelessWidget {
  const _StatRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(label, style: Theme.of(context).textTheme.bodyMedium),
            Text(value, style: Theme.of(context).textTheme.labelLarge),
          ],
        ),
      );
}

class _Stepper extends StatelessWidget {
  const _Stepper({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
  });

  final String label;
  final int value;
  final int min;
  final int max;
  final ValueChanged<int> onChanged;

  @override
  Widget build(BuildContext context) => Row(
        children: [
          Expanded(
            child: Text(label, style: Theme.of(context).textTheme.bodyLarge),
          ),
          IconButton(
            iconSize: 17,
            onPressed: value > min ? () => onChanged(value - 1) : null,
            icon: const Icon(Icons.remove),
          ),
          SizedBox(
            width: 26,
            child: Text(
              '$value',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.labelLarge,
            ),
          ),
          IconButton(
            iconSize: 17,
            onPressed: value < max ? () => onChanged(value + 1) : null,
            icon: const Icon(Icons.add),
          ),
        ],
      );
}
