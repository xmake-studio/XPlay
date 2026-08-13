import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../providers.dart';
import '../../ui/widgets/context_menu.dart';
import '../playlists/add_to_playlist.dart';
import 'bulk_actions.dart';

/// The menu a *selection* offers, wherever tracks are ticked.
///
/// The toolbar was the only way to act on a selection, and on a narrow window
/// it is a row of unlabelled icons — so right-clicking a ticked row, the thing
/// everyone tries, opened the single-track menu and quietly acted on one song
/// instead of the twenty that were highlighted. This is the same set of
/// actions, named, anchored where the pointer is.
Future<void> showSelectionMenu(
  BuildContext context,
  WidgetRef ref,
  List<Track> tracks, {
  required Offset position,

  /// Set when the selection lives inside a playlist, which adds "remove from
  /// this playlist" and keeps that playlist out of the "add to" sheet.
  String? playlistId,

  /// Leaves selection mode, for the entries that make the selection moot.
  VoidCallback? onClearSelection,
}) {
  if (tracks.isEmpty) return Future.value();
  final player = ref.read(playerProvider);

  // Starring a mixed selection stars the lot; only when every one of them is
  // already starred does the entry become the way to take them out again. Any
  // other rule turns one menu entry into a coin toss.
  final allStarred = tracks.every((track) => track.favorite);

  return showContextMenu(
    context,
    position: position,
    header: _Header(tracks: tracks),
    entries: [
      ContextMenuEntry(
        icon: Icons.play_arrow,
        label: 'Play',
        onSelected: () => player.playAll(tracks, collectionId: playlistId),
      ),
      ContextMenuEntry(
        icon: Icons.playlist_play,
        label: 'Play next',
        // Reversed: each one is inserted directly after the current track, so
        // pushing them in back-to-front leaves them in the order they were
        // ticked in.
        onSelected: () {
          for (final track in tracks.reversed) {
            player.playNext(track);
          }
        },
      ),
      ContextMenuEntry(
        icon: Icons.queue_music,
        label: 'Add to queue',
        onSelected: () {
          for (final track in tracks) {
            player.addToQueue(track);
          }
        },
      ),
      ContextMenuEntry(
        icon: allStarred ? Icons.star_border : Icons.star,
        label: allStarred ? 'Remove star' : 'Star',
        detail: allStarred
            ? 'Takes them out of Liked Songs'
            : 'Puts them in Liked Songs',
        onSelected: () {
          ref.read(libraryProvider).setFavorites(
                [for (final track in tracks) track.id],
                favorite: !allStarred,
              );
          invalidateLibraryFrom(ref);
          // Unstarring inside Liked Songs empties the selection of everything
          // it was about, so the mode goes with it.
          if (allStarred && playlistId == Playlist.likedId) {
            onClearSelection?.call();
          }
        },
      ),
      ContextMenuEntry(
        icon: Icons.playlist_add,
        label: 'Add to playlist',
        onSelected: () => showAddToPlaylistSheet(
          context,
          ref,
          [for (final track in tracks) track.id],
          excludePlaylistId: playlistId,
        ),
      ),
      ContextMenuEntry(
        icon: Icons.image_search,
        label: 'Find artwork and lyrics',
        onSelected: () =>
            BulkActions.findArtworkAndLyrics(context, ref, tracks),
      ),
      ContextMenuEntry(
        icon: Icons.download,
        label: 'Download again',
        onSelected: () => BulkActions.redownload(context, ref, tracks),
      ),
      // Liked Songs has no "remove": the star entry above is it.
      if (playlistId != null && playlistId != Playlist.likedId)
        ContextMenuEntry(
          icon: Icons.playlist_remove,
          label: 'Remove from this playlist',
          onSelected: () {
            ref.read(libraryProvider).removeFromPlaylist(
                  playlistId,
                  [for (final track in tracks) track.id],
                );
            invalidateLibraryFrom(ref);
            onClearSelection?.call();
          },
        ),
      ContextMenuEntry(
        icon: Icons.delete_outline,
        label: 'Remove from library',
        destructive: true,
        onSelected: () async {
          if (await BulkActions.delete(context, ref, tracks)) {
            onClearSelection?.call();
          }
        },
      ),
      if (onClearSelection != null)
        ContextMenuEntry(
          icon: Icons.close,
          label: 'Clear selection',
          onSelected: onClearSelection,
        ),
    ],
  );
}

class _Header extends StatelessWidget {
  const _Header({required this.tracks});

  final List<Track> tracks;

  @override
  Widget build(BuildContext context) {
    final total = tracks.fold(
      Duration.zero,
      (sum, track) => sum + track.duration,
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${Fmt.count(tracks.length, 'track')} selected',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.titleSmall,
        ),
        Text(
          Fmt.durationLong(total),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}
