import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../providers.dart';
import '../../ui/widgets/selection_toolbar.dart';
import '../../ui/widgets/track_row.dart';
import '../../ui/widgets/x_scrollbar.dart';
import '../downloads/wrong_matches_view.dart';
import '../player/now_playing_screen.dart';
import '../playlists/add_to_playlist.dart';
import 'bulk_actions.dart';
import 'collection_screen.dart';
import 'filter_bar.dart';
import 'library_menu.dart';
import 'selection_menu.dart';
import 'track_menu.dart';

/// The library: everything in one list, narrowed with filters.
class LibraryScreen extends ConsumerStatefulWidget {
  const LibraryScreen({super.key});

  @override
  ConsumerState<LibraryScreen> createState() => _LibraryScreenState();
}

class _LibraryScreenState extends ConsumerState<LibraryScreen> {
  /// Ticked track ids. Kept as ids rather than tracks so a selection survives
  /// the list being re-queried under it, which happens on every download.
  final Set<String> _selected = {};

  bool _selecting = false;

  /// Where the last tick happened, so shift-click can fill in the run between
  /// there and the next one — the gesture anyone who has used a file manager
  /// will try first.
  int? _anchor;

  void _startSelecting(int index, String trackId) {
    setState(() {
      _selecting = true;
      _selected.add(trackId);
      _anchor = index;
    });
  }

  void _toggle(int index, String trackId, List<Track> tracks) {
    final extend = HardwareKeyboard.instance.isShiftPressed;
    setState(() {
      if (extend && _anchor != null) {
        final from = _anchor! < index ? _anchor! : index;
        final to = _anchor! < index ? index : _anchor!;
        for (var i = from; i <= to; i++) {
          _selected.add(tracks[i].id);
        }
      } else if (!_selected.remove(trackId)) {
        _selected.add(trackId);
      }
      _anchor = index;
      _selecting = _selected.isNotEmpty;
    });
  }

  void _clearSelection() {
    setState(() {
      _selecting = false;
      _selected.clear();
      _anchor = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    final tracks = ref.watch(libraryTracksProvider);
    final query = ref.watch(libraryQueryProvider);
    final player = ref.watch(playerProvider);
    final showAdded = showsAddedColumn(context);

    // Anything filtered out or deleted since the last build leaves the
    // selection, so a bulk action can never touch a row that is not on screen.
    final visible = {for (final track in tracks) track.id};
    _selected.removeWhere((id) => !visible.contains(id));

    final chosen = [
      for (final track in tracks)
        if (_selected.contains(track.id)) track,
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_selecting)
          SelectionToolbar(
            count: _selected.length,
            total: tracks.length,
            onSelectAll: () => setState(() {
              if (_selected.length >= tracks.length) {
                _selected.clear();
                _selecting = false;
              } else {
                _selected
                  ..clear()
                  ..addAll(visible);
              }
            }),
            onClear: _clearSelection,
            actions: [
              SelectionAction(
                icon: Icons.playlist_add,
                label: 'Add to playlist',
                onPressed: chosen.isEmpty
                    ? null
                    : () => showAddToPlaylistSheet(
                          context,
                          ref,
                          [for (final track in chosen) track.id],
                        ),
              ),
              SelectionAction(
                icon: Icons.download,
                label: 'Download again',
                onPressed: chosen.isEmpty
                    ? null
                    : () => BulkActions.redownload(context, ref, chosen),
              ),
              SelectionAction(
                icon: Icons.image_search,
                label: 'Find artwork and lyrics',
                onPressed: chosen.isEmpty
                    ? null
                    : () =>
                        BulkActions.findArtworkAndLyrics(context, ref, chosen),
              ),
              SelectionAction(
                icon: Icons.delete_outline,
                label: 'Remove',
                destructive: true,
                onPressed: chosen.isEmpty
                    ? null
                    : () async {
                        if (await BulkActions.delete(context, ref, chosen)) {
                          _clearSelection();
                        }
                      },
              ),
            ],
          )
        else
          _Header(onSelect: () => setState(() => _selecting = true)),
        const FilterBar(),
        const Divider(height: 1),
        if (tracks.isNotEmpty && showAdded) const TrackColumnTitles(),
        Expanded(
          child: tracks.isEmpty
              ? _EmptyState(hasFilters: query.hasFilters)
              : XScrollbar(
                  builder: (context, controller) => ListView.builder(
                    controller: controller,
                    primary: false,
                    itemCount: tracks.length,
                    itemExtent: XSpace.rowHeight,
                    // A fixed extent lets the list skip layout for off-screen
                    // rows entirely, which is what keeps a 10k-track library
                    // scrolling at full frame rate.
                    itemBuilder: (context, index) {
                      final track = tracks[index];
                      return TrackRow(
                        track: track,
                        showAdded: showAdded,
                        addedAt: track.addedAt,
                        isCurrent: player.currentTrack?.id == track.id,
                        isPlaying: player.isPlaying,
                        selectable: _selecting,
                        selected: _selected.contains(track.id),
                        onToggleSelected: () =>
                            _toggle(index, track.id, tracks),
                        onLongPress: () => _startSelecting(index, track.id),
                        onTap: () => player.playAll(tracks, startIndex: index),
                        onArtworkTap: () => NowPlayingScreen.open(context),
                        onArtistTap: (artist) => openCollection(
                          context,
                          ArtistCollection(artist),
                        ),
                        onToggleFavorite: () {
                          ref.read(libraryProvider).setFavorite(
                                track.id,
                                favorite: !track.favorite,
                              );
                          invalidateLibraryFrom(ref);
                        },
                        onMenu: (position) =>
                            _openMenu(context, index, track, position),
                        onContextMenu: (position) =>
                            _openMenu(context, index, track, position),
                      );
                    },
                  ),
                ),
        ),
      ],
    );
  }

  /// A right-click on a ticked row is about the whole selection, not the one
  /// row under the pointer.
  void _openMenu(
    BuildContext context,
    int index,
    Track track,
    Offset position,
  ) {
    if (_selecting && _selected.contains(track.id)) {
      final tracks = ref.read(libraryTracksProvider);
      showSelectionMenu(
        context,
        ref,
        [
          for (final candidate in tracks)
            if (_selected.contains(candidate.id)) candidate,
        ],
        position: position,
        onClearSelection: _clearSelection,
      );
      return;
    }

    showTrackMenu(
      context,
      ref,
      track,
      position: position,
      onSelect: () => _startSelecting(index, track.id),
    );
  }
}

class _Header extends ConsumerWidget {
  const _Header({required this.onSelect});

  final VoidCallback onSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tracks = ref.watch(libraryTracksProvider);
    final query = ref.watch(libraryQueryProvider);
    final player = ref.watch(playerProvider);
    // Sort, Play, Shuffle and a labelled Select come to a little under 500,
    // and the heading beside them needs the rest: below this the label goes
    // and Select falls back to its icon. Narrower still — a phone — and even
    // Shuffle's label has to go, or the four controls run off the edge on
    // their own.
    final width =
        XSpace.contentWidth(context, rail: ref.watch(railWidthProvider));
    final isWide = width >= 620;
    final labelledShuffle = width >= 440;

    final totalDuration = tracks.fold(
      Duration.zero,
      (sum, track) => sum + track.duration,
    );

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        XSpace.lg,
        XSpace.lg,
        XSpace.lg,
        XSpace.md,
      ),
      child: Row(
        children: [
          // Flexible rather than followed by a Spacer: on a phone the heading
          // and four controls do not both fit, and it is the heading that can
          // give way.
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  'Library',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                Text(
                  tracks.isEmpty
                      ? 'Nothing here yet'
                      : '${Fmt.count(tracks.length, 'track')} · '
                          '${Fmt.durationLong(totalDuration)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
          if (tracks.isNotEmpty) ...[
            // Labelled where there is room, not a bare icon. As
            // `Icons.checklist` it was a tick with a line under it and no
            // explanation, and a control nobody can name is a control nobody
            // uses. On a phone the label does not fit beside Shuffle and Play,
            // and there the always-visible tick boxes in the list are the
            // discoverable way in.
            if (isWide) ...[
              Tooltip(
                message: 'Select tracks',
                child: OutlinedButton.icon(
                  onPressed: onSelect,
                  icon: const Icon(Icons.check_box_outlined, size: 17),
                  label: const Text('Select'),
                ),
              ),
              const SizedBox(width: XSpace.sm),
            ] else
              IconButton(
                tooltip: 'Select tracks',
                iconSize: 19,
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.check_box_outlined),
                onPressed: onSelect,
              ),
            if (labelledShuffle)
              OutlinedButton.icon(
                onPressed: () {
                  player
                    ..setShuffle(ShuffleMode.random)
                    ..playAll(tracks);
                },
                icon: const Icon(Icons.shuffle, size: 17),
                label: const Text('Shuffle'),
              )
            else
              IconButton(
                tooltip: 'Shuffle',
                iconSize: 19,
                visualDensity: VisualDensity.compact,
                icon: const Icon(Icons.shuffle),
                onPressed: () {
                  player
                    ..setShuffle(ShuffleMode.random)
                    ..playAll(tracks);
                },
              ),
            const SizedBox(width: XSpace.sm),
            FilledButton.icon(
              onPressed: () => player.playAll(tracks),
              icon: const Icon(Icons.play_arrow, size: 19),
              label: const Text('Play'),
            ),
          ],
          const SizedBox(width: XSpace.sm),
          // The list's own menu. Everything in it is a job about the whole
          // library — finding the covers that are missing, above all — and
          // until it existed the only way to ask for one was to tick every row
          // by hand.
          _LibraryMenuButton(tracks: tracks, filtered: query.hasFilters,
              onSelect: onSelect),
          PopupMenuButton<TrackSort>(
            tooltip: 'Sort',
            initialValue: query.sort,
            icon: const Icon(Icons.sort),
            onSelected: (sort) {
              ref.read(libraryQueryProvider.notifier).state =
                  query.copyWith(sort: sort);
              ref
                  .read(settingsControllerProvider)
                  .update((current) => current.copyWith(librarySort: sort));
            },
            itemBuilder: (context) => [
              for (final sort in TrackSort.values)
                PopupMenuItem(value: sort, child: Text(sort.label)),
            ],
          ),
        ],
      ),
    );
  }
}

/// The `⋯` beside Sort, anchored so its menu opens beneath it.
class _LibraryMenuButton extends ConsumerStatefulWidget {
  const _LibraryMenuButton({
    required this.tracks,
    required this.filtered,
    required this.onSelect,
  });

  final List<Track> tracks;
  final bool filtered;
  final VoidCallback onSelect;

  @override
  ConsumerState<_LibraryMenuButton> createState() => _LibraryMenuButtonState();
}

class _LibraryMenuButtonState extends ConsumerState<_LibraryMenuButton> {
  final GlobalKey _anchor = GlobalKey();

  /// How many tracks the loudness scan still has to do, or zero where it
  /// cannot be done at all. Asked once, when the button is built, because the
  /// answer is a COUNT over the library and an await on the audio backend.
  int _unmeasured = 0;

  @override
  void initState() {
    super.initState();
    final service = ref.read(loudnessProvider);
    unawaited(
      service.isSupported.then((supported) {
        if (!supported || !mounted) return;
        setState(() => _unmeasured = service.pendingCount);
      }),
    );
  }

  @override
  Widget build(BuildContext context) => IconButton(
        key: _anchor,
        // "Library options", not "More": a track row and the player bar both
        // have a `⋯` called More, and a third one that means something else
        // entirely would make the name ambiguous — to a reader of the screen
        // and to a test looking for a button by what it says.
        tooltip: 'Library options',
        icon: const Icon(Icons.more_horiz),
        onPressed: () {
          final box = _anchor.currentContext?.findRenderObject() as RenderBox?;
          showLibraryMenu(
            context,
            ref,
            widget.tracks,
            filtered: widget.filtered,
            unmeasured: _unmeasured,
            flaggedMatches: ref.read(wrongMatchCountProvider),
            onSelect: widget.onSelect,
            position: box == null
                ? Offset.zero
                : box.localToGlobal(box.size.bottomLeft(Offset.zero)),
          );
        },
      );
}

class _EmptyState extends ConsumerWidget {
  const _EmptyState({required this.hasFilters});

  final bool hasFilters;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                hasFilters ? Icons.filter_alt_off_outlined : Icons.library_music,
                size: 34,
                color: context.colors.textTertiary,
              ),
              const SizedBox(height: XSpace.lg),
              Text(
                hasFilters
                    ? 'No tracks match these filters'
                    : 'Your library is empty',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: XSpace.sm),
              Text(
                hasFilters
                    ? 'Try removing a filter, or clear them all.'
                    : 'Import from Spotify or YouTube, or add your own files, '
                        'in Find music.',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              const SizedBox(height: XSpace.lg),
              if (hasFilters)
                OutlinedButton(
                  onPressed: () =>
                      ref.read(libraryQueryProvider.notifier).state =
                          ref.read(libraryQueryProvider).cleared(),
                  child: const Text('Clear filters'),
                ),
            ],
          ),
        ),
      );
}
