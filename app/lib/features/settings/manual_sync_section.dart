import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:xplay_core/xplay_core.dart';

import '../../core/app_log.dart';
import '../../core/theme.dart';
import '../../providers.dart';
import '../../sync/library_archive.dart';

/// Export and import of the library as a zip file.
///
/// The server's job, done by hand: the same track rows and playlists a sync
/// would carry, written to a file the user moves themselves. Importing merges
/// it in exactly as a pull is merged — it is not a restore and never replaces
/// anything, so the archive missing a song does not remove it, and where both
/// libraries changed the same song the newer change wins.
class ManualSyncSection extends ConsumerStatefulWidget {
  const ManualSyncSection({super.key});

  @override
  ConsumerState<ManualSyncSection> createState() => _ManualSyncSectionState();
}

class _ManualSyncSectionState extends ConsumerState<ManualSyncSection> {
  bool _busy = false;
  XPlayFailure? _failure;

  /// Runs [action], keeping the buttons disabled while it does.
  Future<void> _run(Future<void> Function(LibraryArchive archive) action) async {
    setState(() {
      _busy = true;
      _failure = null;
    });
    try {
      await action(ref.read(libraryArchiveProvider));
    } on XPlayFailure catch (failure) {
      if (mounted) setState(() => _failure = failure);
    } on Object catch (error, stackTrace) {
      log.error('archive', 'manual sync failed', error, stackTrace);
      if (mounted) {
        setState(
          () => _failure = StorageFailure.io(
            operation: 'read or write the library archive',
            cause: error,
            stackTrace: stackTrace,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ----------------------------------------------------------------- export

  Future<void> _export() => _run((archive) async {
        final bytes = archive.export();

        // `bytes` are handed to the picker rather than written here: on
        // Android the file lives behind a content URI that only the picker can
        // write to, and on Windows passing them makes it save the file too.
        final saved = await FilePicker.platform.saveFile(
          dialogTitle: 'Save your library archive',
          fileName: archive.suggestedFileName(),
          type: FileType.custom,
          allowedExtensions: const ['zip'],
          bytes: bytes,
        );
        if (saved == null || !mounted) return;

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Library archive saved to $saved')),
        );
      });

  // ----------------------------------------------------------------- import

  Future<void> _import() async {
    final picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['zip'],
      dialogTitle: 'Choose a library archive',
      // Android hands back a content URI rather than a path, so the bytes have
      // to come with it.
      withData: true,
    );
    final file = picked?.files.singleOrNull;
    if (file == null || !mounted) return;

    final name = file.name;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Merge this archive?'),
        content: Text(
          '$name will be merged into your library, the same way a sync with a '
          'server is.\n\nNothing is replaced: songs and playlists you have '
          'here stay, songs the archive adds are added, and where both sides '
          'changed the same song the newer change wins. Audio files are not '
          'in the archive — anything that arrives without one here starts '
          'downloading by itself.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Merge'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    await _run((archive) async {
      final path = file.path;
      final bytes = file.bytes ??
          (path == null ? null : await File(path).readAsBytes());
      if (bytes == null) throw StorageFailure.io(operation: 'read $name');

      final report = archive.merge(
        Uint8List.fromList(bytes),
        what: path == null ? name : p.basename(path),
      );

      if (!mounted) return;
      // Every list in the app is drawn from a read that happened before this.
      invalidateLibraryFrom(ref);
      await showDialog<void>(
        context: context,
        builder: (_) => _ReportDialog(report: report, fileName: name),
      );
    });
  }

  // ------------------------------------------------------------------- view

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'Move your library between devices without a server. The archive '
            'holds the same thing a sync does — your tracks, what you have '
            'starred and played, and your playlists — and importing one merges '
            'it in rather than replacing what is here.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: XSpace.xs),
          Text(
            'Audio files stay where they are; a track that arrives without one '
            'is queued for download as soon as it lands.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: XSpace.md),
          Wrap(
            spacing: XSpace.sm,
            runSpacing: XSpace.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton.icon(
                onPressed: _busy ? null : _export,
                icon: const Icon(Icons.archive_outlined, size: 17),
                label: const Text('Export library'),
              ),
              OutlinedButton.icon(
                onPressed: _busy ? null : _import,
                icon: const Icon(Icons.unarchive_outlined, size: 17),
                label: const Text('Import archive'),
              ),
            ],
          ),
          if (_failure != null) ...[
            const SizedBox(height: XSpace.md),
            _FailureNote(failure: _failure!),
          ],
        ],
      );
}

/// What the merge did, in the terms the user thinks in.
class _ReportDialog extends StatelessWidget {
  const _ReportDialog({required this.report, required this.fileName});

  final ArchiveMergeReport report;
  final String fileName;

  @override
  Widget build(BuildContext context) {
    final from = report.deviceName;
    return AlertDialog(
      title: Text(report.changedNothing ? 'Already up to date' : 'Merged'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            from == null ? fileName : '$fileName, from $from',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: XSpace.md),
          if (report.changedNothing)
            const Text('Nothing in the archive was new to this library.')
          else ...[
            _Line('Tracks added', report.tracksAdded),
            _Line('Tracks updated', report.tracksUpdated),
            _Line('Playlists added', report.playlistsAdded),
            _Line('Playlists updated', report.playlistsUpdated),
          ],
          if (report.tracksQueued > 0) ...[
            const SizedBox(height: XSpace.sm),
            Text(
              '${report.tracksQueued} of them had no audio here and are '
              'downloading now.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          if (report.tracksRecognised > 0) ...[
            const SizedBox(height: XSpace.sm),
            Text(
              '${report.tracksRecognised} of them were already here under a '
              'different id and were merged rather than duplicated.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          if (report.tracksSkipped > 0) ...[
            const SizedBox(height: XSpace.sm),
            Text(
              '${report.tracksSkipped} entries could not be read and were '
              'skipped.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ],
      ),
      actions: [
        FilledButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Close'),
        ),
      ],
    );
  }
}

class _Line extends StatelessWidget {
  const _Line(this.label, this.value);

  final String label;
  final int value;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Text(label, style: Theme.of(context).textTheme.bodyMedium),
            Text('$value', style: Theme.of(context).textTheme.labelLarge),
          ],
        ),
      );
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
              Text(failure.hint!, style: Theme.of(context).textTheme.bodySmall),
            ],
          ],
        ),
      );
}
