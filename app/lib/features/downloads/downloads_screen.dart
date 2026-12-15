import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../domain/download_job.dart';
import '../../domain/source_attempt.dart';
import '../../providers.dart';
import '../../ui/navigation.dart';
import '../../ui/widgets/lan_transfers.dart';
import 'source_picker_sheet.dart';
import 'wrong_matches_view.dart';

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

/// What every source said about each track that failed, for the whole visible
/// queue at once.
///
/// One query per rebuild rather than one per row. The rows themselves are the
/// obvious place to ask from, and it is the wrong one: the manager announces
/// progress five times a second while a transfer runs, and a screen holding a
/// few dozen failures would put a few dozen queries behind every one of those
/// announcements to draw text that has not changed since the failure.
final downloadAttemptsProvider =
    Provider<Map<String, List<SourceAttempt>>>((ref) {
  final manager = ref.watch(downloadManagerProvider);
  return manager.attemptsForTracks([
    for (final job in manager.jobs)
      if (job.failure != null) job.trackId,
  ]);
});

/// The Downloads section: the queue, and the review list for recordings that
/// turned out to be the wrong song.
///
/// Two tabs rather than two sections in the sidebar. Everything the review list
/// offers ends in a download — re-match, pick another recording — so it belongs
/// beside the queue those land in; and the badge on the tab is what makes a
/// hundred wrong matches discoverable at all, which a menu entry buried in the
/// library's `⋯` would not be.
class DownloadsScreen extends ConsumerWidget {
  const DownloadsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final flagged = ref.watch(wrongMatchCountProvider);
    final tab = ref.watch(downloadsTabProvider);
    final reviewing = tab == DownloadsTab.wrongMatches;
    void select(DownloadsTab picked) =>
        ref.read(downloadsTabProvider.notifier).state = picked;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(XSpace.lg, XSpace.lg, XSpace.lg, 0),
          child: Row(
            children: [
              _Tab(
                label: 'Queue',
                selected: !reviewing,
                onTap: () => select(DownloadsTab.queue),
              ),
              const SizedBox(width: XSpace.sm),
              _Tab(
                label: 'Wrong matches',
                badge: flagged,
                selected: reviewing,
                onTap: () => select(DownloadsTab.wrongMatches),
              ),
            ],
          ),
        ),
        if (!reviewing)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: XSpace.lg),
            child: LanTransfers(),
          ),
        Expanded(
          child: reviewing ? const WrongMatchesView() : const _QueueView(),
        ),
      ],
    );
  }
}

/// One of the two tabs at the top of the section.
class _Tab extends StatelessWidget {
  const _Tab({
    required this.label,
    required this.selected,
    required this.onTap,
    this.badge = 0,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  /// Drawn beside the label when it is not zero. Deliberately loud: it is the
  /// only thing in the app that says the library may be holding the wrong
  /// music, and nobody goes looking for a tab they have no reason to suspect.
  final int badge;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return InkWell(
      onTap: onTap,
      borderRadius: XRadius.allMedium,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: XSpace.md,
          vertical: XSpace.sm,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: TextStyle(
                fontSize: 13,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                color: selected ? colors.textPrimary : colors.textSecondary,
              ),
            ),
            if (badge > 0) ...[
              const SizedBox(width: XSpace.sm),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: colors.error.withValues(alpha: 0.16),
                  borderRadius: XRadius.allSmall,
                ),
                child: Text(
                  '$badge',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w600,
                    color: colors.error,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Live view of the download queue.
class _QueueView extends ConsumerWidget {
  const _QueueView();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final jobs = ref.watch(downloadQueueProvider);
    final summary = ref.watch(downloadSummaryProvider);
    final manager = ref.watch(downloadManagerProvider);
    final hidden = summary.total - jobs.length;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.all(XSpace.lg),
          child: Row(
            children: [
              // No heading of its own: the tab above says "Queue", and a
              // second word saying the same thing was costing a line of a
              // screen whose whole job is showing as much of the queue as
              // possible.
              Text(
                summary.isIdle
                    ? 'Queue is empty'
                    : '${Fmt.count(summary.remaining, 'track')} left · '
                        '${Fmt.bytes(summary.bytesRemaining)} to go',
                style: Theme.of(context).textTheme.bodySmall,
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
        if (manager.isRateLimited || manager.isThrottled)
          const Padding(
            padding: EdgeInsets.fromLTRB(XSpace.lg, 0, XSpace.lg, XSpace.md),
            child: _RateLimitNotice(),
          )
        // A deliberately slow queue and a stuck one look identical, and stuck
        // is the reading people reach for. Saying the pace out loud is what
        // makes it legible as a decision.
        else if (manager.isPacing)
          Padding(
            padding: const EdgeInsets.fromLTRB(XSpace.lg, 0, XSpace.lg, XSpace.md),
            child: _PaceNotice(text: manager.paceDescription),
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
                  // The list is the head of the queue, not all of it — see
                  // [DownloadManager.queueViewLimit]. The extra row says so,
                  // rather than letting a 1200-track import look like a
                  // 150-track one.
                  itemCount: jobs.length + (hidden > 0 ? 1 : 0),
                  itemBuilder: (context, index) => index < jobs.length
                      ? _JobRow(job: jobs[index])
                      : _MoreQueued(count: hidden),
                ),
        ),
      ],
    );
  }
}

/// Says that the queue is going slowly on purpose.
///
/// Quieter than [_RateLimitNotice] on purpose too: nothing is wrong, nothing
/// needs doing, and the only job here is to stop a patient queue from reading
/// as a broken one.
class _PaceNotice extends StatelessWidget {
  const _PaceNotice({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Row(
        children: [
          Icon(Icons.speed_outlined, size: 15, color: context.colors.textTertiary),
          const SizedBox(width: XSpace.sm),
          Expanded(
            child: Text(
              '$text — imports are paced so YouTube does not start refusing. '
              'Anything you click on downloads at full speed.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ],
      );
}

/// Explains a queue that has slowed itself down, and counts the wait out.
///
/// The whole queue backs off together when a provider starts refusing
/// requests, which without a word of explanation looks exactly like a queue
/// that has silently stopped. The countdown is the point: it says the pause is
/// deliberate, bounded, and nothing the user has to act on.
class _RateLimitNotice extends ConsumerStatefulWidget {
  const _RateLimitNotice();

  @override
  ConsumerState<_RateLimitNotice> createState() => _RateLimitNoticeState();
}

class _RateLimitNoticeState extends ConsumerState<_RateLimitNotice> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    // Only while this is on screen, and only once a second: the manager itself
    // has nothing new to say between ticks.
    _tick = Timer.periodic(
      const Duration(seconds: 1),
      (_) => setState(() {}),
    );
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final manager = ref.watch(downloadManagerProvider);
    final remaining = manager.cooldownRemaining;
    final resting = manager.restingSources;

    return Container(
      padding: const EdgeInsets.all(XSpace.sm),
      decoration: BoxDecoration(
        color: context.colors.surfaceRaised,
        borderRadius: XRadius.allSmall,
        border: Border.all(color: context.colors.warning),
      ),
      child: Row(
        children: [
          Icon(Icons.hourglass_bottom,
              size: 18, color: context.colors.warning),
          const SizedBox(width: XSpace.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  remaining == null
                      ? '${_and(resting)} resting'
                      : 'Waiting out a limit — '
                          '${Fmt.duration(remaining)} to go',
                  style: Theme.of(context).textTheme.labelLarge,
                ),
                Text(
                  remaining == null
                      ? '${_and(resting)} started refusing requests, so XPlay '
                          'is fetching from the other sources meanwhile and '
                          'will go back to it on its own.'
                      : 'Every source is refusing requests, so the queue is '
                          'waiting — asking again now only makes the block '
                          'last longer.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
          TextButton(
            onPressed: manager.resumeNow,
            child: const Text('Try now'),
          ),
        ],
      ),
    );
  }

  /// "YouTube", or "YouTube and SoundCloud".
  static String _and(List<String> names) => switch (names.length) {
        0 => 'A source',
        1 => names.first,
        _ => '${names.take(names.length - 1).join(', ')} and ${names.last}',
      };
}

/// Stands in for the tail of a queue too long to draw.
class _MoreQueued extends StatelessWidget {
  const _MoreQueued({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: XSpace.lg,
          vertical: XSpace.md,
        ),
        child: Text(
          '${Fmt.count(count, 'more track')} waiting in the queue.',
          style: Theme.of(context)
              .textTheme
              .bodySmall
              ?.copyWith(color: context.colors.textTertiary),
        ),
      );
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

    // Tracks cut out of one long video all point at the same recording, so one
    // of them fetches it and the rest attach to the file it produced. Without
    // a word about it the queue reads as broken: the first row shows a
    // two-hour video's worth of bytes against a four-minute song, the other
    // nineteen sit there apparently doing nothing, and then all nineteen jump
    // to done at once. Every part of that is correct and none of it is legible.
    final isShared = track?.source?.isClip ?? false;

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
                      '${isShared ? ' — the whole video, shared by every '
                          'track split out of it' : ''}'
                  : 'Starting',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ] else if (isShared && job.state == DownloadState.queued) ...[
            const SizedBox(height: 3),
            Text(
              'Waiting for the video it was split from — it is downloaded '
              'once, then every track on it is ready together.',
              style: Theme.of(context)
                  .textTheme
                  .bodySmall
                  ?.copyWith(color: context.colors.textTertiary),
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
            _SourcesTried(trackId: job.trackId),
            const SizedBox(height: XSpace.xs),
            Row(
              children: [
                OutlinedButton(
                  onPressed: () =>
                      ref.read(downloadManagerProvider).retry(job.id),
                  child: const Text('Try again'),
                ),
                const SizedBox(width: XSpace.sm),
                // "Try again" is the wrong offer for a track nothing could be
                // matched to: trying again runs the same rules over the same
                // results and refuses in the same way, which is what made the
                // error look like a dead end. This is the way out of it.
                TextButton(
                  onPressed: () => _pickSourceFor(context, ref, job),
                  child: const Text('Pick a source'),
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

  /// Opens the recording picker for the track this job is for.
  void _pickSourceFor(BuildContext context, WidgetRef ref, DownloadJob job) {
    final track = ref.read(libraryProvider).track(job.trackId);
    if (track == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('That track is no longer in the library')),
      );
      return;
    }
    unawaited(showSourcePicker(context, track));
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

/// What each source said about a track that failed everywhere.
///
/// The gap this fills: a failed row used to show one sentence, and for the
/// common case that sentence was "Nothing found for "X - Y"". That is the
/// verdict of the *matcher*, which asked several catalogues, and it collapses
/// four different situations a person would act on differently — the song is
/// not on any of them, one of them is refusing this device, one is rate
/// limited, one broke. The distinction between "does not exist" and "the one
/// catalogue that has it would not talk to us today" is the whole difference
/// between giving up and waiting, and it was recorded nowhere.
///
/// So the queue writes down what each source answered — see [SourceAttempt] —
/// and this reads it back. Nothing is drawn when there is nothing on file,
/// which is every failure that happened before this existed and every one that
/// never reached a source at all.
class _SourcesTried extends ConsumerWidget {
  const _SourcesTried({required this.trackId});

  final String trackId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final attempts = ref.watch(downloadAttemptsProvider)[trackId] ?? const [];
    if (attempts.isEmpty) return const SizedBox.shrink();

    final colors = context.colors;
    return Padding(
      padding: const EdgeInsets.only(top: XSpace.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final attempt in attempts)
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // A permanent verdict and a temporary one look different at a
                  // glance, because they are different instructions: one means
                  // stop looking here, the other means this may work later.
                  Icon(
                    attempt.permanent
                        ? Icons.remove_circle_outline
                        : Icons.schedule,
                    size: 12,
                    color: colors.textTertiary,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      attempt.summary,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: colors.textTertiary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
