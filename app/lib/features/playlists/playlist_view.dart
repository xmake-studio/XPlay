import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../providers.dart';
import '../../ui/navigation.dart';
import '../../ui/widgets/playlist_artwork.dart';
import '../../ui/widgets/selection_toolbar.dart';
import '../../ui/widgets/track_row.dart';
import '../library/bulk_actions.dart';
import '../library/collection_screen.dart';
import '../library/filter_bar.dart';
import '../library/selection_menu.dart';
import '../library/track_menu.dart';
import '../player/now_playing_screen.dart';
import 'add_to_playlist.dart';
import 'playlist_actions.dart';

/// One playlist: its tracks, in order, with everything you can do to them.
///
/// Part of the shell rather than a route pushed over it. As a route it covered
/// the navigation *and* the player bar, so opening a playlist took away the
/// transport controls for the music it was about to start — the one screen
/// where they are most likely to be wanted.
class PlaylistView extends ConsumerStatefulWidget {
  const PlaylistView({required this.playlistId, super.key});

  final String playlistId;

  @override
  ConsumerState<PlaylistView> createState() => _PlaylistViewState();
}

class _PlaylistViewState extends ConsumerState<PlaylistView> {
  final Set<String> _selected = {};
  bool _selecting = false;

  void _toggle(String trackId) {
    setState(() {
      if (!_selected.remove(trackId)) _selected.add(trackId);
      if (_selected.isEmpty) _selecting = false;
    });
  }

  void _startSelecting(String trackId) {
    setState(() {
      _selecting = true;
      _selected.add(trackId);
    });
  }

  void _clearSelection() {
    setState(() {
      _selecting = false;
      _selected.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final playlist = ref.watch(playlistProvider(widget.playlistId)).playlist;
    // The filtered list throughout: every count, every button and every bulk
    // action is about the tracks the user can actually see. Acting on the
    // hidden ones is how "select all" deletes forty songs that are not on
    // screen.
    final tracks = ref.watch(filteredPlaylistTracksProvider(widget.playlistId));
    final query = ref.watch(playlistQueryProvider(widget.playlistId));
    final total = ref.watch(playlistTracksProvider(widget.playlistId)).length;

    if (playlist == null) {
      return const Center(child: Text('This playlist is gone'));
    }

    // A track deleted from the library while the selection was open must not
    // stay in it, or a bulk action operates on something that no longer exists.
    final visible = tracks.map((track) => track.id).toSet();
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
              } else {
                _selected
                  ..clear()
                  ..addAll(visible);
              }
            }),
            onClear: _clearSelection,
            actions: [
              // In Liked Songs the way out is the like, so that is what the
              // button does. Everywhere else it takes the tracks out of the
              // playlist and leaves them liked or not as they were.
              if (playlist.isLiked)
                SelectionAction(
                  icon: Icons.favorite_border,
                  label: 'Unlike',
                  onPressed: chosen.isEmpty
                      ? null
                      : () {
                          ref
                              .read(libraryProvider)
                              .setFavorites(
                                chosen.map((track) => track.id),
                                favorite: false,
                              );
                          invalidateLibraryFrom(ref);
                          _clearSelection();
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                'Unstarred ${Fmt.count(chosen.length, 'track')}',
                              ),
                            ),
                          );
                        },
                )
              else
                SelectionAction(
                  icon: Icons.playlist_remove,
                  label: 'Remove from playlist',
                  onPressed: chosen.isEmpty
                      ? null
                      : () {
                          final removed = ref
                              .read(libraryProvider)
                              .removeFromPlaylist(
                                playlist.id,
                                chosen.map((track) => track.id),
                              );
                          invalidateLibraryFrom(ref);
                          _clearSelection();
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                'Removed ${Fmt.count(removed, 'track')} from '
                                '"${playlist.name}"',
                              ),
                            ),
                          );
                        },
                ),
              SelectionAction(
                icon: Icons.playlist_add,
                label: 'Add to playlist',
                onPressed: chosen.isEmpty
                    ? null
                    : () => showAddToPlaylistSheet(context, ref, [
                        for (final track in chosen) track.id,
                      ], excludePlaylistId: playlist.id),
              ),
              SelectionAction(
                icon: Icons.download,
                label: 'Download again',
                onPressed: chosen.isEmpty
                    ? null
                    : () => BulkActions.redownload(context, ref, chosen),
              ),
              // The library offered this and a playlist did not, which made no
              // sense: a playlist is where a missing cover is most visible.
              SelectionAction(
                icon: Icons.image_search,
                label: 'Find artwork and lyrics',
                onPressed: chosen.isEmpty
                    ? null
                    : () => BulkActions.findArtworkAndLyrics(
                        context,
                        ref,
                        chosen,
                      ),
              ),
              SelectionAction(
                icon: Icons.delete_outline,
                label: 'Delete',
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
          _Header(
            playlist: playlist,
            tracks: tracks,
            total: total,
            onSelect: tracks.isEmpty
                ? null
                : () => setState(() => _selecting = true),
          ),
        // Below the header rather than above it, exactly as in the library, and
        // always present: a playlist of four hundred imported tracks is as
        // unsearchable as a library of them was.
        if (total > 0) FilterBar(playlistId: widget.playlistId),
        const Divider(height: 1),
        if (tracks.isNotEmpty && showsAddedColumn(context)) const TrackColumnTitles(),
        Expanded(
          child: tracks.isEmpty
              ? _EmptyState(playlist: playlist, filtered: query.hasFilters)
              : _TrackList(
                  playlist: playlist,
                  tracks: tracks,
                  reorderable: !query.hasFilters,
                  selecting: _selecting,
                  selected: _selected,
                  onToggle: _toggle,
                  onStartSelecting: _startSelecting,
                  onClearSelection: _clearSelection,
                ),
        ),
      ],
    );
  }
}

class _Header extends ConsumerWidget {
  const _Header({
    required this.playlist,
    required this.tracks,
    required this.total,
    required this.onSelect,
  });

  final Playlist playlist;

  /// The tracks on screen, which is the whole playlist unless it is filtered.
  final List<Track> tracks;

  /// How many tracks the playlist holds in all, so a filtered view can say so.
  final int total;

  final VoidCallback? onSelect;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final player = ref.watch(playerProvider);
    final isWide = MediaQuery.sizeOf(context).width >= XSpace.compactBreakpoint;
    final totalDuration = tracks.fold(
      Duration.zero,
      (sum, track) => sum + track.duration,
    );
    final filtered = tracks.length != total;

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        XSpace.lg,
        XSpace.md,
        XSpace.lg,
        XSpace.md,
      ),
      child: Row(
        children: [
          // The sidebar is the way back on a wide window; on a narrow one this
          // is the only one there is.
          if (!isWide) ...[
            IconButton(
              tooltip: 'All playlists',
              iconSize: 20,
              icon: const Icon(Icons.arrow_back),
              onPressed: () => closePlaylist(ref),
            ),
            const SizedBox(width: XSpace.xs),
          ],
          PlaylistArtwork(playlist: playlist, size: 56),
          const SizedBox(width: XSpace.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  playlist.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                Text(
                  tracks.isEmpty
                      ? (filtered
                            ? 'No matches · ${playlist.origin.label}'
                            : 'Empty · ${playlist.origin.label}')
                      : '${filtered ? '${tracks.length} of $total tracks' : Fmt.count(tracks.length, 'track')} · '
                            '${Fmt.durationLong(totalDuration)} · '
                            '${playlist.origin.label}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ],
            ),
          ),
          if (tracks.isNotEmpty) ...[
            // Selecting and shuffling are reachable from the row menu and the
            // playlist menu on a narrow window, where four controls and a name
            // do not fit beside each other.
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
              OutlinedButton.icon(
                onPressed: () {
                  player
                    ..setShuffle(ShuffleMode.random)
                    ..playAll(tracks, collectionId: playlist.id);
                },
                icon: const Icon(Icons.shuffle, size: 17),
                label: const Text('Shuffle'),
              ),
              const SizedBox(width: XSpace.sm),
            ],
            FilledButton.icon(
              onPressed: () =>
                  player.playAll(tracks, collectionId: playlist.id),
              icon: const Icon(Icons.play_arrow, size: 19),
              label: const Text('Play'),
            ),
          ],
          PlaylistMenuButton(playlist: playlist, ref: ref),
        ],
      ),
    );
  }
}

/// The ordered list.
///
/// Reorderable while nothing is selected, and a plain list once something is:
/// dragging a row you are also ticking is ambiguous, and the drag handle would
/// sit exactly where the tick box goes. Liked Songs is never reorderable: its
/// order is the order things were starred in, and it is not the user's to
/// rearrange. Nor is a filtered list: the rows are numbered by what is on
/// screen, and the library reorders by position in the whole playlist, so
/// dropping row three onto row one would move two tracks nobody can see.
class _TrackList extends ConsumerWidget {
  const _TrackList({
    required this.playlist,
    required this.tracks,
    required this.reorderable,
    required this.selecting,
    required this.selected,
    required this.onToggle,
    required this.onStartSelecting,
    required this.onClearSelection,
  });

  final Playlist playlist;
  final List<Track> tracks;
  final bool reorderable;
  final bool selecting;
  final Set<String> selected;
  final void Function(String trackId) onToggle;
  final void Function(String trackId) onStartSelecting;
  final VoidCallback onClearSelection;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final player = ref.watch(playerProvider);
    final playlistId = playlist.id;
    final showAdded = showsAddedColumn(context);

    Widget rowFor(int index, {Widget? handle}) {
      final track = tracks[index];
      return TrackRow(
        key: ValueKey('${track.id}-$index'),
        track: track,
        isCurrent: player.currentTrack?.id == track.id,
        isPlaying: player.isPlaying,
        selectable: selecting,
        selected: selected.contains(track.id),
        onToggleSelected: () => onToggle(track.id),
        onLongPress: () => onStartSelecting(track.id),
        leading: handle,
        showAdded: showAdded,
        addedAt: playlist.addedDates[track.id],
        // The heart is the whole of the membership control in Liked Songs, and
        // in any other playlist it is the same heart the library shows — there
        // was no reason it only existed on one screen.
        onToggleFavorite: () {
          ref
              .read(libraryProvider)
              .setFavorite(track.id, favorite: !track.favorite);
          invalidateLibraryFrom(ref);
        },
        onTap: () =>
            player.playAll(tracks, startIndex: index, collectionId: playlistId),
        onArtworkTap: () => NowPlayingScreen.open(context),
        onArtistTap: (artist) =>
            openCollection(context, ArtistCollection(artist)),
        onMenu: (position) => _openMenu(context, ref, track, position),
        onContextMenu: (position) => _openMenu(context, ref, track, position),
      );
    }

    if (selecting || playlist.isLiked || !reorderable) {
      return ListView.builder(
        primary: false,
        itemCount: tracks.length,
        itemExtent: XSpace.rowHeight,
        itemBuilder: (context, index) => rowFor(index),
      );
    }

    return ReorderableListView.builder(
      primary: false,
      buildDefaultDragHandles: false,
      itemCount: tracks.length,
      itemBuilder: (context, index) => rowFor(
        index,
        handle: ReorderableDragStartListener(
          index: index,
          child: Padding(
            padding: const EdgeInsets.only(right: XSpace.xs),
            child: Icon(
              Icons.drag_indicator,
              size: 17,
              color: context.colors.textTertiary,
            ),
          ),
        ),
      ),
      // `onReorderItem` rather than the older `onReorder`: it reports the
      // destination in the list as it will be *after* the row is lifted out,
      // so a downward move does not need the off-by-one correction that the
      // deprecated callback demanded.
      onReorderItem: (from, to) {
        ref.read(libraryProvider).reorderPlaylist(playlistId, from, to);
        invalidateLibraryFrom(ref);
      },
    );
  }

  /// A right-click on a ticked row is about the whole selection, not the one
  /// row under the pointer: acting on a single song there would silently
  /// ignore the nineteen others that are highlighted.
  void _openMenu(
    BuildContext context,
    WidgetRef ref,
    Track track,
    Offset position,
  ) {
    if (selecting && selected.contains(track.id)) {
      showSelectionMenu(
        context,
        ref,
        [
          for (final candidate in tracks)
            if (selected.contains(candidate.id)) candidate,
        ],
        position: position,
        playlistId: playlist.id,
        onClearSelection: onClearSelection,
      );
      return;
    }

    showTrackMenu(
      context,
      ref,
      track,
      position: position,
      playlistId: playlist.id,
      onSelect: () => onStartSelecting(track.id),
    );
  }
}

class _EmptyState extends ConsumerWidget {
  const _EmptyState({required this.playlist, required this.filtered});

  final Playlist playlist;

  /// Whether the playlist has tracks and the filter is hiding all of them,
  /// which needs a different offer than a playlist that is genuinely empty.
  final bool filtered;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (filtered) {
      return Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.filter_alt_off_outlined,
                size: 34,
                color: context.colors.textTertiary,
              ),
              const SizedBox(height: XSpace.lg),
              Text(
                'No tracks in "${playlist.name}" match',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: XSpace.sm),
              Text(
                'Try removing a filter, or clear them all.',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
              const SizedBox(height: XSpace.lg),
              OutlinedButton(
                onPressed: () {
                  final notifier = ref.read(
                    playlistQueryProvider(playlist.id).notifier,
                  );
                  notifier.state = notifier.state.cleared();
                },
                child: const Text('Clear filters'),
              ),
            ],
          ),
        ),
      );
    }

    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              playlist.isLiked ? Icons.favorite_border : Icons.queue_music,
              size: 34,
              color: context.colors.textTertiary,
            ),
            const SizedBox(height: XSpace.lg),
            Text(
              playlist.isLiked
                  ? 'Nothing liked yet'
                  : 'Nothing in "${playlist.name}" yet',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.titleSmall,
            ),
            const SizedBox(height: XSpace.sm),
            Text(
              playlist.isLiked
                  ? 'Like a track anywhere in XPlay and it appears here. '
                        'Remove the like and it leaves.'
                  : 'Select tracks in your library and choose '
                        '"Add to playlist".',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ],
        ),
      ),
    );
  }
}
