import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../providers.dart';
import '../../ui/navigation.dart';
import '../../ui/widgets/context_menu.dart';
import 'bulk_actions.dart';

/// The library's own `⋯` menu: the jobs that are about the list rather than
/// about one row in it.
///
/// A playlist has had this since it had a sidebar; the library never did, so
/// the only way to ask for something across every track was to turn on
/// selection mode and tick ten thousand rows — and "find the covers that are
/// missing" was, in practice, unreachable.
///
/// [tracks] is what is on screen, filters and all, which is deliberate: with
/// nothing filtered it is the whole library, and with a filter up the menu
/// should mean what the list in front of it means. Every entry says how many
/// tracks it is about so the difference is never a guess.
Future<void> showLibraryMenu(
  BuildContext context,
  WidgetRef ref,
  List<Track> tracks, {
  required Offset position,
  required bool filtered,

  /// Downloaded tracks with no loudness measurement, or zero on a backend
  /// that cannot measure. Passed in rather than read here because answering it
  /// means asking libmpv, which is a future and this is not.
  int unmeasured = 0,

  /// Findings the match check is holding, or zero when it has never run.
  ///
  /// Passed in for the same reason [unmeasured] is: the number comes from a
  /// query, and the caller has already made it to draw its own badge.
  int flaggedMatches = 0,

  /// Turns on selection mode, which is otherwise only reachable by a long
  /// press or the button beside this one.
  VoidCallback? onSelect,
}) {
  final missingArtwork =
      tracks.where((track) => track.artworkPath == null).toList();
  final notDownloaded =
      tracks.where((track) => !track.isDownloaded).toList();

  // See [showPlaylistMenu]: entries run after the menu has closed, and the
  // button that opened it may be gone by then.
  final navigator = Navigator.of(context, rootNavigator: true).context;
  final scope = filtered ? 'in this filtered view' : 'in your library';

  return showContextMenu(
    context,
    position: position,
    header: _Header(count: tracks.length, filtered: filtered),
    entries: [
      if (onSelect != null)
        ContextMenuEntry(
          icon: Icons.check_box_outlined,
          label: 'Select tracks',
          onSelected: onSelect,
        ),
      // The entry this menu exists for. Narrow on purpose: a library of ten
      // thousand where forty have no cover should cost forty lookups, not ten
      // thousand lookups and a lyrics search apiece.
      ContextMenuEntry(
        icon: Icons.image_search,
        label: missingArtwork.isEmpty
            ? 'Find missing artwork'
            : 'Find missing artwork '
                '(${Fmt.count(missingArtwork.length, 'track')})',
        detail: missingArtwork.isEmpty
            ? 'Every track $scope has a cover'
            : 'Only the tracks without one',
        enabled: missingArtwork.isNotEmpty,
        onSelected: () =>
            BulkActions.findMissingArtwork(navigator, ref, missingArtwork),
      ),
      ContextMenuEntry(
        icon: Icons.lyrics_outlined,
        label: 'Find artwork and lyrics',
        detail: 'For all ${Fmt.count(tracks.length, 'track')} $scope',
        enabled: tracks.isNotEmpty,
        onSelected: () =>
            BulkActions.findArtworkAndLyrics(navigator, ref, tracks),
      ),
      // Only offered where it is possible and where there is something to do:
      // on a backend with no meter, and on a library that has already been
      // through, an entry that can only say "no" is worse than no entry.
      if (unmeasured > 0)
        ContextMenuEntry(
          icon: Icons.equalizer,
          label: 'Measure loudness (${Fmt.count(unmeasured, 'track')})',
          detail: 'So the loudness match knows what to correct',
          onSelected: () => _measureLoudness(navigator, ref),
        ),
      // Not scoped to the filtered view, unlike everything above it: the check
      // is about the library's *matched* tracks, which is a set the filter bar
      // cannot express, and a review list that quietly held back half its
      // findings because a genre chip was up would be worse than no list.
      ContextMenuEntry(
        icon: Icons.fact_check_outlined,
        label: flaggedMatches > 0
            ? 'Wrong matches (${Fmt.count(flaggedMatches, 'track')})'
            : 'Check for wrong matches',
        detail: flaggedMatches > 0
            ? 'Recordings that may not be the song they are filed under'
            : 'Checks the recordings XPlay picked for imported tracks',
        onSelected: () => showWrongMatches(ref),
      ),
      ContextMenuEntry(
        icon: Icons.download,
        label: notDownloaded.isEmpty
            ? 'Download what is missing'
            : 'Download what is missing '
                '(${Fmt.count(notDownloaded.length, 'track')})',
        detail: notDownloaded.isEmpty
            ? 'Everything $scope is downloaded'
            : 'Queues the tracks with no audio yet',
        enabled: notDownloaded.isNotEmpty,
        onSelected: () => _queueMissing(navigator, ref, notDownloaded),
      ),
    ],
  );
}

/// Queues everything with no audio, leaving what is downloaded alone.
///
/// Not [BulkActions.redownload], which throws the file away first: this is for
/// the tracks that never had one — an import taken as a track list — and
/// re-fetching the rest would be hours of transfers nobody asked for.
void _queueMissing(BuildContext context, WidgetRef ref, List<Track> tracks) {
  ref.read(downloadManagerProvider).enqueueAll(
        tracks,
        quality: ref.read(settingsProvider).downloadQuality,
      );
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(content: Text('Queued ${Fmt.count(tracks.length, 'track')}')),
  );
}

/// Starts the background scan, and says so.
///
/// Not awaited: the scan is minutes long on a large library, and the panel in
/// the effects sheet is where its progress is drawn.
void _measureLoudness(BuildContext context, WidgetRef ref) {
  final service = ref.read(loudnessProvider);
  if (service.progress.value.running) return;
  unawaited(service.scanAll());
  ScaffoldMessenger.of(context).showSnackBar(
    const SnackBar(
      content: Text(
        'Measuring loudness in the background. Effects shows how far it is.',
      ),
    ),
  );
}

class _Header extends StatelessWidget {
  const _Header({required this.count, required this.filtered});

  final int count;
  final bool filtered;

  @override
  Widget build(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Library', style: Theme.of(context).textTheme.titleSmall),
          Text(
            filtered
                ? '${Fmt.count(count, 'track')} shown by the filters'
                : Fmt.count(count, 'track'),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      );
}
