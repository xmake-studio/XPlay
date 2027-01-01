import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:xplay_core/xplay_core.dart';

import '../../core/app_log.dart';
import '../../core/formatting.dart';
import '../../core/system_accent.dart';
import '../../core/theme.dart';
import '../../data/settings/app_settings.dart';
import '../../data/storage/library_relocator.dart';
import '../../data/storage/media_store.dart';
import '../../providers.dart';
import '../../ui/navigation.dart';
import '../../update/update_ui.dart';
import '../../ui/widgets/x_scrollbar.dart';
import 'browser_extension_section.dart';
import 'lan_sync_section.dart';
import 'manual_sync_section.dart';
import 'sources_section.dart';
import 'sync_section.dart';
import 'youtube_section.dart';

/// The groups settings are split into.
enum SettingsCategory {
  appearance('Appearance', Icons.palette_outlined, 'Theme and accent colour'),
  playback('Playback', Icons.volume_up_outlined, 'Volume'),
  downloads('Downloads', Icons.download_outlined, 'Quality, speed, YouTube'),
  sources('Sources', Icons.travel_explore, 'Where music is found, Spotify'),
  browser('Browser extension', Icons.extension_outlined, 'Save from the browser'),
  library(
    'Library',
    Icons.library_music_outlined,
    'Folder, storage, lyrics and artwork',
  ),
  sync('Sync', Icons.sync, 'Other devices, server, files'),
  updates('Updates', Icons.system_update_alt, 'Version, automatic updates'),
  diagnostics('Diagnostics', Icons.bug_report_outlined, 'Log');

  const SettingsCategory(this.label, this.icon, this.hint);

  final String label;
  final IconData icon;

  /// What is inside, for the list a narrow window shows.
  final String hint;
}

/// The category on screen, or null for none chosen yet: the list of them on a
/// narrow window, the first one on a wide one.
final settingsCategoryProvider =
    StateProvider<SettingsCategory?>((ref) => null);

/// Settings, one category at a time.
///
/// Side by side where there is room, and a list that opens into a page where
/// there is not.
class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  /// Below this the list of categories leaves too little for the settings.
  static const double _twoPanes = 640;

  /// Lines longer than this are hard to read, and a switch too far from its
  /// label is hard to match to it.
  static const double _pageWidth = 720;

  /// Finds one category's entry in the list, for tests.
  static Key keyFor(SettingsCategory category) =>
      ValueKey('settings-${category.name}');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final chosen = ref.watch(settingsCategoryProvider);
    void open(SettingsCategory? category) =>
        ref.read(settingsCategoryProvider.notifier).state = category;

    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxWidth >= _twoPanes) {
          final category = chosen ?? SettingsCategory.values.first;
          return Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: 210,
                child: _CategoryList(selected: category, onOpen: open),
              ),
              const VerticalDivider(width: 1),
              Expanded(child: _page(category)),
            ],
          );
        }
        if (chosen == null) {
          return _CategoryList(onOpen: open, showHints: true);
        }
        return PopScope(
          // The screen stays mounted behind the others; only its own back press
          // is its to answer.
          canPop: ref.watch(selectedSectionProvider) != AppSection.settings,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop) open(null);
          },
          child: _page(chosen, onBack: () => open(null)),
        );
      },
    );
  }

  // Keyed, so each category starts at its own top.
  Widget _page(SettingsCategory category, {VoidCallback? onBack}) => ListView(
        key: PageStorageKey('settings-page-${category.name}'),
        primary: false,
        padding: const EdgeInsets.all(XSpace.lg),
        children: [
          Align(
            alignment: Alignment.topLeft,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: _pageWidth),
              child: _CategoryPage(category: category, onBack: onBack),
            ),
          ),
        ],
      );
}

class _CategoryList extends StatelessWidget {
  const _CategoryList({
    required this.onOpen,
    this.selected,
    this.showHints = false,
  });

  final SettingsCategory? selected;
  final ValueChanged<SettingsCategory> onOpen;
  final bool showHints;

  @override
  Widget build(BuildContext context) => ListView(
        primary: false,
        padding: const EdgeInsets.all(XSpace.sm),
        children: [
          Padding(
            padding: const EdgeInsets.all(XSpace.sm),
            child: Text(
              'Settings',
              style: Theme.of(context).textTheme.titleLarge,
            ),
          ),
          for (final category in SettingsCategory.values)
            _CategoryTile(
              key: SettingsScreen.keyFor(category),
              category: category,
              selected: category == selected,
              showHint: showHints,
              onTap: () => onOpen(category),
            ),
        ],
      );
}

/// One entry in the list. Not a [ListTile], which fades its colours.
class _CategoryTile extends StatelessWidget {
  const _CategoryTile({
    required this.category,
    required this.selected,
    required this.showHint,
    required this.onTap,
    super.key,
  });

  final SettingsCategory category;
  final bool selected;
  final bool showHint;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
        color: selected ? context.colors.accentWash : Colors.transparent,
        borderRadius: XRadius.allMedium,
        child: InkWell(
          onTap: onTap,
          borderRadius: XRadius.allMedium,
          hoverColor: context.colors.surfaceHover,
          child: Padding(
            padding: EdgeInsets.symmetric(
              horizontal: XSpace.sm,
              vertical: showHint ? XSpace.md : 10,
            ),
            child: Row(
              children: [
                Icon(
                  category.icon,
                  size: 18,
                  color: selected
                      ? context.colors.accent
                      : context.colors.textSecondary,
                ),
                const SizedBox(width: XSpace.md),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        category.label,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w500,
                          color: selected
                              ? context.colors.accent
                              : context.colors.textPrimary,
                        ),
                      ),
                      if (showHint)
                        Text(
                          category.hint,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                    ],
                  ),
                ),
                if (showHint)
                  Icon(
                    Icons.chevron_right,
                    size: 18,
                    color: context.colors.textTertiary,
                  ),
              ],
            ),
          ),
        ),
      );
}

/// Everything in one category.
class _CategoryPage extends ConsumerWidget {
  const _CategoryPage({required this.category, this.onBack});

  final SettingsCategory category;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (onBack != null)
                IconButton(
                  tooltip: 'All settings',
                  iconSize: 20,
                  icon: const Icon(Icons.arrow_back),
                  onPressed: onBack,
                ),
              Expanded(
                child: Text(
                  category.label,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
            ],
          ),
          const SizedBox(height: XSpace.lg),
          ...switch (category) {
            SettingsCategory.appearance => [_appearance(context, ref)],
            SettingsCategory.playback => [_playback(context, ref)],
            SettingsCategory.downloads => [
                _downloads(context, ref),
                const _SectionTitle('YouTube'),
                const _Card(child: YoutubeSection()),
              ],
            SettingsCategory.sources => const [
                _Card(child: SourcesSection()),
                _SectionTitle('Spotify'),
                _Card(child: SpotifySection()),
              ],
            SettingsCategory.browser => const [
                _Card(child: BrowserExtensionSection()),
              ],
            SettingsCategory.library => [
                _storage(context, ref),
                const _SectionTitle('Lyrics and artwork'),
                _lyrics(context, ref),
              ],
            SettingsCategory.sync => const [
                _SectionTitle('Devices on this network'),
                _Card(child: LanSyncSection()),
                _SectionTitle('Server'),
                _Card(child: SyncSection()),
                _SectionTitle('File'),
                _Card(child: ManualSyncSection()),
              ],
            SettingsCategory.updates => const [_Card(child: UpdatesSection())],
            SettingsCategory.diagnostics => [_diagnostics(context, ref)],
          },
          const SizedBox(height: XSpace.xxl),
        ],
      );

  Widget _appearance(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final controller = ref.watch(settingsControllerProvider);
    return _Card(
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
          if (SystemAccent.isSupported) ...[
            const Divider(height: XSpace.xl),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: settings.followSystemAccent,
              onChanged: (value) => controller.update(
                (current) => current.copyWith(followSystemAccent: value),
              ),
              title: const Text('Use the Windows accent colour'),
              subtitle: Text(
                'Adjusted where needed to stay readable. Off brings back '
                "XPlay's orange.",
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _playback(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final player = ref.watch(playerProvider);
    return _Card(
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
    );
  }

  Widget _downloads(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final controller = ref.watch(settingsControllerProvider);
    return _Card(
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
                    title: Wrap(
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: XSpace.sm,
                      children: [
                        Text(quality.label),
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
    );
  }

  Widget _storage(BuildContext context, WidgetRef ref) {
    final stats = ref.watch(libraryStatsProvider);
    return _Card(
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
          const _LibraryFolder(),
        ],
      ),
    );
  }

  Widget _lyrics(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final controller = ref.watch(settingsControllerProvider);
    return _Card(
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
    );
  }

  Widget _diagnostics(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final controller = ref.watch(settingsControllerProvider);
    return _Card(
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
          Wrap(
            spacing: XSpace.sm,
            runSpacing: XSpace.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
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
              OutlinedButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (context) => const _LogDialog(),
                ),
                child: const Text('View log'),
              ),
            ],
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: settings.verboseLogging,
            onChanged: (value) => controller.update(
              (current) => current.copyWith(verboseLogging: value),
            ),
            title: const Text('Record debug detail'),
            subtitle: Text(
              'Keeps the step-by-step lines as well as the summary — '
              'which route each download took, and why. Worth turning on '
              'before reproducing a problem, and off again afterwards.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ],
      ),
    );
  }
}

/// Where downloads and covers are kept, and how to move them somewhere else.
///
/// Every path in the database is stored relative to this root, so moving the
/// library is a matter of moving the files and telling the store where they
/// went — no rows are rewritten and no restart is needed. The moving itself is
/// [LibraryRelocator]'s job, including putting everything back if it fails
/// half way; this is only the part the user presses.
class _LibraryFolder extends ConsumerWidget {
  const _LibraryFolder();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final isCustom = settings.mediaRootOverride != null;
    // Watched, not read: the store is not a listenable, and this is what
    // rebuilds the path above once a move has finished changing it.
    final relocator = ref.watch(libraryRelocatorProvider);
    final currentPath = ref.watch(servicesProvider).storage.root.path;
    final busy = relocator.isMoving;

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
          'Downloads and covers live here. Pick somewhere else and XPlay moves '
          'them across for you, then carries on playing from the new folder.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: XSpace.sm),
        Wrap(
          spacing: XSpace.sm,
          runSpacing: XSpace.sm,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton.icon(
              onPressed: busy ? null : () => _choose(context, ref),
              icon: const Icon(Icons.drive_file_move_outlined, size: 16),
              label: const Text('Move folder'),
            ),
            if (isCustom) ...[
              TextButton(
                onPressed: busy ? null : () => _moveToDefault(context, ref),
                child: const Text('Move back to the default'),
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
    await _confirmAndMove(context, ref, chosen);
  }

  Future<void> _moveToDefault(BuildContext context, WidgetRef ref) async {
    final destination = await MediaStore.defaultRootPath();
    if (!context.mounted) return;
    await _confirmAndMove(context, ref, destination);
  }

  /// Says what is about to happen, then does it.
  ///
  /// The confirmation is worth a click: a move of a large library takes a
  /// while, and the folder the file picker returns is not always the one the
  /// user thought they had highlighted.
  Future<void> _confirmAndMove(
    BuildContext context,
    WidgetRef ref,
    String destination,
  ) async {
    final storage = ref.read(servicesProvider).storage;
    if (p.equals(storage.root.path, destination)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('The library is already there')),
      );
      return;
    }

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Move the library?'),
        content: Text(
          'Everything in\n\n${storage.root.path}\n\nwill be moved to\n\n'
          '$destination\n\nPlayback and downloads pause while it runs, and '
          'nothing is deleted until its copy has arrived.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Move'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;

    final result = await showDialog<_MoveResult>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _MoveProgressDialog(destination: destination),
    );
    if (result == null || !context.mounted) return;

    // Artwork is drawn from absolute paths resolved when the widget built, so
    // the lists need to be told to resolve them again.
    invalidateLibraryFrom(ref);

    final failure = result.failure;
    if (failure != null) {
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: Text(failure.message),
          content: Text(failure.hint ?? ''),
          actions: [
            FilledButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Close'),
            ),
          ],
        ),
      );
      return;
    }

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          switch (result.outcome) {
            MoveOutcome.moved => 'Library moved to $destination',
            MoveOutcome.cancelled =>
              'Move cancelled — the library is still where it was',
            _ => 'The library is already there',
          },
        ),
      ),
    );
  }
}

/// What a finished move has to tell the screen that started it.
class _MoveResult {
  const _MoveResult({this.outcome, this.failure});

  final MoveOutcome? outcome;
  final XPlayFailure? failure;
}

/// Runs the move and shows how far along it is.
///
/// The dialog owns the move rather than being shown alongside one: a move that
/// finished before its dialog appeared would otherwise leave the dialog up
/// with nothing left to close it.
class _MoveProgressDialog extends ConsumerStatefulWidget {
  const _MoveProgressDialog({required this.destination});

  final String destination;

  @override
  ConsumerState<_MoveProgressDialog> createState() =>
      _MoveProgressDialogState();
}

class _MoveProgressDialogState extends ConsumerState<_MoveProgressDialog> {
  @override
  void initState() {
    super.initState();
    // After the first frame, so the dialog is on screen before the work that
    // it is reporting on begins.
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  Future<void> _run() async {
    final relocator = ref.read(libraryRelocatorProvider);
    _MoveResult result;
    try {
      result = _MoveResult(outcome: await relocator.moveTo(widget.destination));
    } on XPlayFailure catch (failure) {
      result = _MoveResult(failure: failure);
    } on Object catch (error, stackTrace) {
      log.error('storage', 'library move failed', error, stackTrace);
      result = _MoveResult(
        failure: StorageFailure.moveFailed(
          path: ref.read(servicesProvider).storage.root.path,
          cause: error,
          stackTrace: stackTrace,
        ),
      );
    }
    if (mounted) Navigator.pop(context, result);
  }

  @override
  Widget build(BuildContext context) {
    final progress = ref.watch(libraryRelocatorProvider).progress;
    final measuring = progress == null || progress.stage == MoveStage.measuring;

    return AlertDialog(
      title: const Text('Moving the library'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.destination,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: XSpace.md),
            LinearProgressIndicator(value: progress?.fraction),
            const SizedBox(height: XSpace.sm),
            Text(
              measuring
                  ? 'Working out what there is to move…'
                  : '${progress.filesDone} of ${progress.filesTotal} files  ·  '
                      '${Fmt.bytes(progress.bytesDone)} of '
                      '${Fmt.bytes(progress.bytesTotal)}',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 2),
            // Fixed height, so the dialog does not jitter as file names of
            // different lengths go past.
            SizedBox(
              height: 18,
              child: Text(
                progress?.stage == MoveStage.finishing
                    ? 'Tidying up…'
                    : progress?.currentFile ?? '',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: progress?.stage == MoveStage.moving
              ? ref.read(libraryRelocatorProvider).cancel
              : null,
          child: const Text('Cancel'),
        ),
      ],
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
