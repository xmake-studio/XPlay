import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../domain/download_job.dart';
import '../../providers.dart';

/// Live view of the download queue.
///
/// Watches the manager rather than the database revision so progress updates
/// reach the UI as they happen.
final downloadQueueProvider = Provider<List<DownloadJob>>(
  (ref) => ref.watch(downloadManagerProvider).jobs,
);

final downloadSummaryProvider = Provider<DownloadQueueSummary>(
  (ref) => ref.watch(downloadManagerProvider).summary,
);

class DownloadsScreen extends ConsumerWidget {
  const DownloadsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final jobs = ref.watch(downloadQueueProvider);
    final summary = ref.watch(downloadSummaryProvider);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.all(XSpace.lg),
          child: Row(
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    'Downloads',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  Text(
                    summary.isIdle
                        ? 'Queue is empty'
                        : '${Fmt.count(summary.remaining, 'track')} left · '
                            '${Fmt.bytes(summary.bytesTotal - summary.bytesDone)} '
                            'to go',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
              const Spacer(),
              if (summary.failed > 0)
                TextButton(
                  onPressed: () =>
                      ref.read(downloadManagerProvider).retryAllFailed(),
                  child: Text('Retry ${summary.failed} failed'),
                ),
              if (!summary.isIdle)
                IconButton(
                  tooltip: ref.watch(downloadManagerProvider).isPaused
                      ? 'Resume downloads'
                      : 'Pause downloads',
                  icon: Icon(
                    ref.watch(downloadManagerProvider).isPaused
                        ? Icons.play_arrow
                        : Icons.pause,
                  ),
                  onPressed: () {
                    final manager = ref.read(downloadManagerProvider);
                    manager.isPaused ? manager.resume() : manager.pause();
                  },
                ),
              if (summary.completed > 0)
                TextButton(
                  onPressed: () =>
                      ref.read(downloadManagerProvider).clearFinished(),
                  child: const Text('Clear finished'),
                ),
            ],
          ),
        ),
        if (summary.progress != null)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: XSpace.lg),
            child: LinearProgressIndicator(value: summary.progress),
          ),
        const SizedBox(height: XSpace.md),
        const Divider(height: 1),
        Expanded(
          child: jobs.isEmpty
              ? const _EmptyQueue()
              : ListView.builder(
                  primary: false,
                  itemCount: jobs.length,
                  itemBuilder: (context, index) =>
                      _JobRow(job: jobs[index]),
                ),
        ),
      ],
    );
  }
}

class _EmptyQueue extends StatelessWidget {
  const _EmptyQueue();

  @override
  Widget build(BuildContext context) => Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.download_outlined,
              size: 32,
              color: context.colors.textTertiary,
            ),
            const SizedBox(height: XSpace.lg),
            Text(
              'No downloads in progress',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: XSpace.sm),
            Text(
              'Anything you import will queue up here.',
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ],
        ),
      );
}

class _JobRow extends ConsumerWidget {
  const _JobRow({required this.job});

  final DownloadJob job;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final track = ref.watch(libraryProvider).track(job.trackId);
    final failure = job.failure;

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: XSpace.lg,
        vertical: XSpace.sm,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  track == null
                      ? 'Unknown track'
                      : '${track.artist} - ${track.title}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.labelLarge,
                ),
              ),
              const SizedBox(width: XSpace.sm),
              Text(
                job.state.label,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: FontWeight.w600,
                  color: switch (job.state) {
                    DownloadState.failed => context.colors.error,
                    DownloadState.completed => context.colors.success,
                    _ => context.colors.textTertiary,
                  },
                ),
              ),
              // Every row that is not already finished gets a way out. Only
              // failed rows used to offer one, so a queued track the user no
              // longer wanted could not be taken off the list at all.
              if (!job.state.isTerminal && failure == null)
                IconButton(
                  iconSize: 16,
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Cancel this download',
                  icon: const Icon(Icons.close),
                  onPressed: () =>
                      ref.read(downloadManagerProvider).remove(job.id),
                ),
            ],
          ),
          if (job.state.isActive) ...[
            const SizedBox(height: 5),
            LinearProgressIndicator(value: job.progress),
            const SizedBox(height: 3),
            Text(
              job.bytesTotal > 0
                  ? '${Fmt.bytes(job.bytesDone)} of ${Fmt.bytes(job.bytesTotal)}'
                  : 'Starting',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          if (failure != null) ...[
            const SizedBox(height: 4),
            Text(
              failure.message,
              style: TextStyle(fontSize: 12, color: context.colors.error),
            ),
            if (failure.hint != null)
              Text(
                failure.hint!,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            const SizedBox(height: XSpace.xs),
            Row(
              children: [
                OutlinedButton(
                  onPressed: () =>
                      ref.read(downloadManagerProvider).retry(job.id),
                  child: const Text('Try again'),
                ),
                const SizedBox(width: XSpace.sm),
                // Takes the track out of the library and every playlist, not
                // just off this list. Dropping the queue row alone left a
                // library entry with no audio, which the next thing to touch it
                // — pressing play, opening the playlist it is in — queued
                // straight back up, to fail in exactly the same way.
                TextButton(
                  onPressed: () => _giveUpOn(context, ref, job),
                  child: const Text('Remove from library'),
                ),
                const SizedBox(width: XSpace.sm),
                TextButton(
                  onPressed: () =>
                      ref.read(downloadManagerProvider).remove(job.id),
                  child: const Text('Dismiss'),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  /// Drops the job *and* the track it was for.
  Future<void> _giveUpOn(
    BuildContext context,
    WidgetRef ref,
    DownloadJob job,
  ) async {
    final library = ref.read(libraryProvider);
    final track = library.track(job.trackId);

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Remove this track?'),
        content: Text(
          track == null
              ? 'The download will be dropped from the queue.'
              : '"${track.artist} - ${track.title}" is taken out of your '
                  'library and out of every playlist it is in, and XPlay will '
                  'stop trying to download it.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    ref.read(downloadManagerProvider).remove(job.id);
    await library.delete(job.trackId);
    if (!context.mounted) return;
    invalidateLibraryFrom(ref);
  }
}
