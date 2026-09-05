import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../domain/match_report.dart';
import '../../providers.dart';
import '../../sources/match_audit.dart';
import '../../ui/widgets/track_artwork.dart';
import '../library/bulk_actions.dart';
import 'source_picker_sheet.dart';

/// Everything the check has flagged, worst first.
///
/// Re-read on any library change, which covers all three ways the list shrinks
/// — a track re-matched, a track hand-picked, a row dismissed — without each
/// of them having to know about this screen.
final matchProblemsProvider = Provider<List<MatchProblem>>((ref) {
  ref.watch(libraryChangedProvider);
  return ref.watch(matchAuditProvider).problems();
});

/// How many findings are waiting. Drives the tab's badge.
final wrongMatchCountProvider = Provider<int>((ref) {
  ref.watch(libraryChangedProvider);
  return ref.watch(matchAuditProvider).openCount;
});

/// The review list for recordings that are probably not the song they are
/// filed under.
///
/// ## Why this is a list and not a button
///
/// The obvious thing to build was "re-download everything that looks wrong",
/// and it is the wrong thing. Measured on a real library, roughly one flagged
/// track in three is actually fine: a Russian title the channel spells in
/// transliteration, a `CCMusicFactoryVEVO` that is exactly the right upload
/// under a name the artist check cannot see, an artist's own cover of the song
/// they are credited with. Re-downloading those replaces correct files with a
/// second guess, and does it silently.
///
/// So the screen shows both halves of every disagreement — what the library
/// says, and what was actually downloaded — because a person reading those two
/// lines settles it in about a second, which is the whole trick. The bulk
/// button is there for once they trust the list.
class WrongMatchesView extends ConsumerStatefulWidget {
  const WrongMatchesView({super.key});

  @override
  ConsumerState<WrongMatchesView> createState() => _WrongMatchesViewState();
}

class _WrongMatchesViewState extends ConsumerState<WrongMatchesView> {
  /// The kind of problem being shown, or null for all of them.
  MatchIssue? _filter;

  /// How far the running scan had got when the list was last re-read.
  int _shownUpTo = 0;

  /// Held rather than read through `ref` each time: `dispose` runs after the
  /// element is gone, and reading a provider there throws.
  late final MatchAudit _audit = ref.read(matchAuditProvider);

  @override
  void initState() {
    super.initState();
    _audit.progress.addListener(_scanAdvanced);
  }

  @override
  void dispose() {
    _audit.progress.removeListener(_scanAdvanced);
    super.dispose();
  }

  /// Re-reads the list as the scan writes to it.
  ///
  /// Without this the screen counts findings in the header while showing an
  /// empty list under it, for however long the scan takes — which on nine
  /// hundred tracks is a minute of the app looking broken. The service writes
  /// a batch at a time, so this fires about once every fifty tracks rather
  /// than once per track.
  void _scanAdvanced() {
    if (!mounted) return;
    final progress = _audit.progress.value;
    if (progress.done == _shownUpTo) return;
    _shownUpTo = progress.done;
    invalidateLibraryFrom(ref);
  }

  Future<void> _scan() async {
    final audit = ref.read(matchAuditProvider);
    if (audit.progress.value.running) {
      audit.stop();
      return;
    }
    await audit.scanAll();
    if (!mounted) return;
    invalidateLibraryFrom(ref);
  }

  /// Plays the file so the user can hear what is actually in it.
  ///
  /// From a third of the way in rather than the start. A wrong match is
  /// hardest to hear over an intro — half the uploads that turn out to be the
  /// wrong recording open with the same few seconds of quiet as the right one
  /// — and the middle of a song is where it is instantly obvious.
  Future<void> _preview(Track track) async {
    final player = ref.read(playerProvider);
    await player.playTrack(track);
    if (track.duration > Duration.zero) {
      await player.seek(track.duration ~/ 3);
    }
  }

  Future<void> _rematch(List<Track> tracks) async {
    await BulkActions.redownload(context, ref, tracks);
  }

  void _keep(MatchProblem problem) {
    ref.read(matchAuditProvider).accept(problem.track.id);
    invalidateLibraryFrom(ref);
  }

  @override
  Widget build(BuildContext context) {
    final audit = ref.watch(matchAuditProvider);
    final problems = ref.watch(matchProblemsProvider);

    // Counts per kind, for the chips. Computed from the same list the chips
    // filter, so a chip can never offer a number the list cannot produce.
    final counts = <MatchIssue, int>{};
    for (final problem in problems) {
      if (problem.issue case final issue?) {
        counts[issue] = (counts[issue] ?? 0) + 1;
      }
    }

    final shown = _filter == null
        ? problems
        : [
            for (final problem in problems)
              if (problem.issue == _filter) problem,
          ];

    return ValueListenableBuilder<AuditProgress>(
      valueListenable: audit.progress,
      builder: (context, progress, _) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Header(
            problems: problems,
            progress: progress,
            pending: audit.pendingCount,
            checkable: audit.checkableCount,
            onScan: _scan,
            onRematchAll: problems.isEmpty
                ? null
                : () => _rematchAll(context, problems),
          ),
          if (progress.running)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: XSpace.lg),
              child: LinearProgressIndicator(
                value: progress.total == 0 ? null : progress.fraction,
              ),
            ),
          const SizedBox(height: XSpace.md),
          if (problems.isNotEmpty)
            _IssueChips(
              counts: counts,
              total: problems.length,
              selected: _filter,
              onSelected: (issue) => setState(() => _filter = issue),
            ),
          const Divider(height: 1),
          Expanded(
            child: problems.isEmpty
                ? _Empty(
                    progress: progress,
                    pending: audit.pendingCount,
                    checkable: audit.checkableCount,
                    onScan: _scan,
                  )
                : ListView.separated(
                    primary: false,
                    itemCount: shown.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (context, index) => _ProblemRow(
                      problem: shown[index],
                      onPreview: () => _preview(shown[index].track),
                      onRematch: () => _rematch([shown[index].track]),
                      onPick: () =>
                          showSourcePicker(context, shown[index].track),
                      onKeep: () => _keep(shown[index]),
                    ),
                  ),
          ),
        ],
      ),
    );
  }

  /// Re-matches every flagged track, after saying how many that is.
  ///
  /// Worth confirming rather than doing: it throws away that many files and
  /// starts that many downloads, and on a big library it is hours of transfer.
  Future<void> _rematchAll(
    BuildContext context,
    List<MatchProblem> problems,
  ) async {
    final tracks = [for (final problem in problems) problem.track];
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Re-match ${Fmt.count(tracks.length, 'track')}?'),
        content: const Text(
          'Each one loses its downloaded audio and goes back through the '
          'matcher from the name it was imported under, so it can land on a '
          'different recording this time.\n\n'
          'Anything in this list that is actually right will be re-downloaded '
          'too. If you have not read the list, "Keep" the ones that look fine '
          'first.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Re-match'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    await _rematch(tracks);
  }
}

/// Title, counts, and the two buttons that act on the whole list.
class _Header extends StatelessWidget {
  const _Header({
    required this.problems,
    required this.progress,
    required this.pending,
    required this.checkable,
    required this.onScan,
    required this.onRematchAll,
  });

  final List<MatchProblem> problems;
  final AuditProgress progress;
  final int pending;
  final int checkable;
  final VoidCallback onScan;
  final VoidCallback? onRematchAll;

  @override
  Widget build(BuildContext context) {
    final String subtitle;
    if (progress.running) {
      subtitle = 'Checking ${progress.done} of ${progress.total} — '
          '${Fmt.count(progress.found, 'problem')} so far';
    } else if (problems.isNotEmpty) {
      subtitle = '${Fmt.count(problems.length, 'track')} of $checkable '
          'may be the wrong recording'
          '${pending > 0 ? ' · $pending not checked yet' : ''}';
    } else if (pending > 0) {
      subtitle = '${Fmt.count(pending, 'track')} to check';
    } else {
      subtitle = 'Every matched track has been checked';
    }

    return Padding(
      padding: const EdgeInsets.all(XSpace.lg),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Wrong matches',
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                Text(subtitle, style: Theme.of(context).textTheme.bodySmall),
              ],
            ),
          ),
          if (onRematchAll != null && !progress.running)
            TextButton(
              onPressed: onRematchAll,
              child: Text('Re-match all ${problems.length}'),
            ),
          const SizedBox(width: XSpace.sm),
          FilledButton.tonal(
            onPressed: onScan,
            child: Text(
              progress.running
                  ? 'Stop'
                  : pending > 0
                      ? 'Check ${Fmt.count(pending, 'track')}'
                      : 'Check again',
            ),
          ),
        ],
      ),
    );
  }
}

/// One chip per kind of problem, with how many there are.
///
/// The list is long and the kinds are not equally worth acting on — sixty
/// wrong versions are one repetitive job, four deleted uploads are another —
/// so being able to take them a kind at a time is most of what makes a
/// hundred-row list workable.
class _IssueChips extends StatelessWidget {
  const _IssueChips({
    required this.counts,
    required this.total,
    required this.selected,
    required this.onSelected,
  });

  final Map<MatchIssue, int> counts;
  final int total;
  final MatchIssue? selected;
  final ValueChanged<MatchIssue?> onSelected;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.fromLTRB(
          XSpace.lg,
          0,
          XSpace.lg,
          XSpace.md,
        ),
        child: Row(
          children: [
            _Chip(
              label: 'All $total',
              selected: selected == null,
              onTap: () => onSelected(null),
            ),
            // In enum order, which is worst first — see [MatchIssue].
            for (final issue in MatchIssue.values)
              if (counts[issue] case final count?) ...[
                const SizedBox(width: XSpace.sm),
                _Chip(
                  label: '${issue.label} $count',
                  selected: selected == issue,
                  onTap: () => onSelected(issue),
                ),
              ],
          ],
        ),
      );
}

class _Chip extends StatelessWidget {
  const _Chip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    return InkWell(
      onTap: onTap,
      borderRadius: XRadius.allLarge,
      child: Container(
        padding: const EdgeInsets.symmetric(
          horizontal: XSpace.md,
          vertical: XSpace.xs + 2,
        ),
        decoration: BoxDecoration(
          color: selected ? colors.accentWash : colors.surfaceRaised,
          borderRadius: XRadius.allLarge,
          border: Border.all(
            color: selected ? colors.accent : colors.divider,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
            color: selected ? colors.accent : colors.textSecondary,
          ),
        ),
      ),
    );
  }
}

/// One finding: what the library claims, what was downloaded, and four ways
/// out.
///
/// The two lines are stacked rather than put in columns because the comparison
/// is vertical — the eye runs down the left edge and the difference between
/// "Каспер — ФСБ" and "Каспер - Ночь" jumps out. In columns it does not.
class _ProblemRow extends StatelessWidget {
  const _ProblemRow({
    required this.problem,
    required this.onPreview,
    required this.onRematch,
    required this.onPick,
    required this.onKeep,
  });

  final MatchProblem problem;
  final VoidCallback onPreview;
  final VoidCallback onRematch;
  final VoidCallback onPick;
  final VoidCallback onKeep;

  /// Below this the four buttons leave too little room for the two lines the
  /// row exists to show, so they move underneath them.
  ///
  /// The same reasoning as the source picker's table: a comparison whose text
  /// has been ellipsed to "Autumn Fe..." is not a comparison.
  static const double _minimumInlineWidth = 560;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, constraints) =>
            _row(context, wide: constraints.maxWidth >= _minimumInlineWidth),
      );

  Widget _row(BuildContext context, {required bool wide}) {
    final colors = context.colors;
    final track = problem.track;
    final report = problem.report;
    final issue = problem.issue;

    final actions = _Actions(
      onPreview: onPreview,
      onRematch: onRematch,
      onPick: onPick,
      onKeep: onKeep,
    );

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: XSpace.lg,
        vertical: XSpace.md,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TrackArtwork(track: track, size: 40),
          const SizedBox(width: XSpace.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                // ---- what the library says this is ----
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '${track.artist} — ${track.title}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                          color: colors.textPrimary,
                        ),
                      ),
                    ),
                    if (track.duration > Duration.zero)
                      Text(
                        Fmt.duration(track.duration),
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.textTertiary,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 3),
                // ---- and what is actually in the file ----
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 1, right: XSpace.xs),
                      child: Icon(
                        Icons.subdirectory_arrow_right,
                        size: 13,
                        color: colors.textTertiary,
                      ),
                    ),
                    Expanded(
                      child: Text(
                        _downloadedLine(report),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.textSecondary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: XSpace.xs + 2),
                Wrap(
                  spacing: XSpace.sm,
                  runSpacing: XSpace.xs,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (issue != null) _IssueTag(issue: issue),
                    // The rest of the findings, named but not explained. The
                    // headline carries the sentence; these are here so a row
                    // with three things wrong does not look like a row with
                    // one.
                    for (final other in report.issues)
                      if (other != issue)
                        Text(
                          other.label.toLowerCase(),
                          style: TextStyle(
                            fontSize: 11,
                            color: colors.textTertiary,
                          ),
                        ),
                  ],
                ),
                if (issue != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    issue.detail,
                    style: TextStyle(fontSize: 11, color: colors.textTertiary),
                  ),
                ],
                if (!wide)
                  Align(alignment: Alignment.centerLeft, child: actions),
              ],
            ),
          ),
          if (wide) ...[
            const SizedBox(width: XSpace.md),
            actions,
          ],
        ],
      ),
    );
  }

  /// The "what you actually got" line: the upload, who put it up, and how long
  /// it is where that is known.
  static String _downloadedLine(MatchReport report) {
    final parts = <String>[report.uploadLine];
    if (report.uploadUploader case final uploader?
        when uploader.isNotEmpty &&
            !report.uploadLine.toLowerCase().contains(uploader.toLowerCase())) {
      parts.add(uploader);
    }
    if (report.uploadDuration case final length?) {
      parts.add(Fmt.duration(length));
    }
    return parts.join(' · ');
  }
}

/// The headline finding, coloured by how sure it is.
class _IssueTag extends StatelessWidget {
  const _IssueTag({required this.issue});

  final MatchIssue issue;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;
    // Certain findings are facts about the recording; the rest are readings of
    // two names, and a person may well disagree. Colouring them differently is
    // what stops the list looking like a hundred equally confident accusations.
    final colour = issue.isCertain ? colors.error : colors.warning;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: XSpace.sm, vertical: 1),
      decoration: BoxDecoration(
        color: colour.withValues(alpha: 0.14),
        borderRadius: XRadius.allSmall,
      ),
      child: Text(
        issue.label,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: colour,
        ),
      ),
    );
  }
}

/// The four ways out of a row.
///
/// In the order somebody actually uses them: hear it, let the matcher try
/// again, choose by hand, or decide it was right all along.
class _Actions extends StatelessWidget {
  const _Actions({
    required this.onPreview,
    required this.onRematch,
    required this.onPick,
    required this.onKeep,
  });

  final VoidCallback onPreview;
  final VoidCallback onRematch;
  final VoidCallback onPick;
  final VoidCallback onKeep;

  @override
  Widget build(BuildContext context) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: 'Play it, from the middle',
            icon: const Icon(Icons.play_arrow, size: 18),
            visualDensity: VisualDensity.compact,
            onPressed: onPreview,
          ),
          IconButton(
            tooltip: 'Find it again automatically',
            icon: const Icon(Icons.refresh, size: 18),
            visualDensity: VisualDensity.compact,
            onPressed: onRematch,
          ),
          IconButton(
            tooltip: 'Pick the recording yourself',
            icon: const Icon(Icons.manage_search, size: 18),
            visualDensity: VisualDensity.compact,
            onPressed: onPick,
          ),
          IconButton(
            tooltip: 'This one is right — stop flagging it',
            icon: const Icon(Icons.check, size: 18),
            visualDensity: VisualDensity.compact,
            onPressed: onKeep,
          ),
        ],
      );
}

/// What the screen says when the list is empty, which is three different
/// things.
class _Empty extends StatelessWidget {
  const _Empty({
    required this.progress,
    required this.pending,
    required this.checkable,
    required this.onScan,
  });

  final AuditProgress progress;
  final int pending;
  final int checkable;
  final VoidCallback onScan;

  @override
  Widget build(BuildContext context) {
    final colors = context.colors;

    // Nothing has been checked yet: the interesting case, and the one the
    // screen exists to invite. Says what the check will do and what it costs,
    // because "we are about to make nine hundred requests" is a thing to
    // mention before making them.
    final never = pending > 0 && progress.done == 0 && !progress.running;

    final String title;
    final String body;
    if (progress.running) {
      title = 'Checking…';
      body = 'Nothing wrong so far.';
    } else if (never) {
      title = 'Check what was downloaded';
      body = 'XPlay picked the recording for '
          '${Fmt.count(checkable, 'track')} that came in by name — from '
          'Spotify, or from a track list. This looks up what each of those '
          'recordings is actually called and flags the ones that are not the '
          'song they are filed under.\n\n'
          'It reads titles only, so it is quick and it downloads nothing.';
    } else if (pending > 0) {
      title = 'Nothing wrong so far';
      body = '${Fmt.count(pending, 'track')} still to check.';
    } else if (checkable == 0) {
      title = 'Nothing to check';
      body = 'Every track here is one you chose yourself. This list is for '
          'the ones XPlay picked a recording for — imported by name, from '
          'Spotify or a track list.';
    } else {
      title = 'Everything checks out';
      body = 'All ${Fmt.count(checkable, 'track')} XPlay matched are the '
          'songs they say they are.';
    }

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: Padding(
          padding: const EdgeInsets.all(XSpace.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                never ? Icons.fact_check_outlined : Icons.done_all,
                size: 34,
                color: colors.textTertiary,
              ),
              const SizedBox(height: XSpace.md),
              Text(title, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: XSpace.sm),
              Text(
                body,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (never) ...[
                const SizedBox(height: XSpace.lg),
                FilledButton(
                  onPressed: onScan,
                  child: Text('Check ${Fmt.count(pending, 'track')}'),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
