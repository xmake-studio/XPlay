import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../providers.dart';
import '../../ui/widgets/context_menu.dart';
import '../downloads/source_picker_sheet.dart';
import '../player/variants_sheet.dart';
import '../playlists/add_to_playlist.dart';
import 'bulk_actions.dart';

/// The menu a track offers, wherever it is looked at.
///
/// One definition rather than one per screen: the library and a playlist show
/// the same song, and the only honest difference between them is that a
/// playlist can also take it out again. Everything else being identical is
/// what makes the right-click predictable.
Future<void> showTrackMenu(
  BuildContext context,
  WidgetRef ref,
  Track track, {
  required Offset position,

  /// Set when the menu is opened from inside a playlist, which adds "remove
  /// from this playlist" and keeps that playlist out of the "add to" sheet.
  String? playlistId,

  /// Starts a selection at this track, for the "Select" entry.
  VoidCallback? onSelect,
}) {
  final player = ref.read(playerProvider);

  return showContextMenu(
    context,
    position: position,
    header: _Header(track: track),
    entries: [
      if (onSelect != null)
        ContextMenuEntry(
          icon: Icons.check_box_outlined,
          label: 'Select',
          onSelected: onSelect,
        ),
      ContextMenuEntry(
        icon: Icons.playlist_play,
        label: 'Play next',
        onSelected: () => player.playNext(track),
      ),
      ContextMenuEntry(
        icon: Icons.queue_music,
        label: 'Add to queue',
        onSelected: () => player.addToQueue(track),
      ),
      ContextMenuEntry(
        icon: track.favorite ? Icons.favorite_border : Icons.favorite,
        label: track.favorite ? 'Unlike' : 'Like',
        detail: track.favorite
            ? 'Takes it out of Liked Songs'
            : 'Puts it in Liked Songs',
        onSelected: () {
          ref
              .read(libraryProvider)
              .setFavorite(track.id, favorite: !track.favorite);
          invalidateLibraryFrom(ref);
        },
      ),
      ContextMenuEntry(
        icon: Icons.playlist_add,
        label: 'Add to playlist',
        onSelected: () => showAddToPlaylistSheet(
          context,
          ref,
          [track.id],
          excludePlaylistId: playlistId,
        ),
      ),
      // The one thing there was no way to ask for at all: a track that came
      // down with a video still for a cover, or with none, had to be selected
      // in the library and bulk-enriched to get another look.
      ContextMenuEntry(
        icon: Icons.image_search,
        label: 'Find artwork and lyrics again',
        detail: track.artworkPath == null
            ? 'This track has no cover yet'
            : 'Looks the cover and lyrics up afresh',
        onSelected: () => BulkActions.refetchArtworkAndLyrics(
          context,
          ref,
          [track],
        ),
      ),
      ContextMenuEntry(
        icon: Icons.auto_awesome_motion_outlined,
        label: 'Other versions',
        onSelected: () => showVariantsSheet(context, track),
      ),
      ContextMenuEntry(
        icon: Icons.download,
        label: 'Download again',
        onSelected: () => BulkActions.redownload(context, ref, [track]),
      ),
      // Also here, not only on the failed row in the queue: the row is easy to
      // dismiss, and the complaint about a wrong or missing download is far
      // more often made while looking at the track itself.
      ContextMenuEntry(
        icon: Icons.playlist_add_check_circle_outlined,
        label: 'Pick a source…',
        detail: 'Choose which recording to download',
        onSelected: () => showSourcePicker(context, track),
      ),
      // Not offered inside Liked Songs: the heart above is what takes a track
      // out of it, and a second entry claiming to do the same thing another way
      // would be a lie.
      if (playlistId != null && playlistId != Playlist.likedId)
        ContextMenuEntry(
          icon: Icons.playlist_remove,
          label: 'Remove from this playlist',
          onSelected: () {
            ref.read(libraryProvider).removeFromPlaylist(
              playlistId,
              [track.id],
            );
            invalidateLibraryFrom(ref);
          },
        ),
      ContextMenuEntry(
        icon: Icons.delete_outline,
        label: 'Remove from library',
        destructive: true,
        onSelected: () => BulkActions.delete(context, ref, [track]),
      ),
    ],
  );
}

class _Header extends StatelessWidget {
  const _Header({required this.track});

  final Track track;

  @override
  Widget build(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            track.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.titleSmall,
          ),
          Text(
            '${track.displayArtist} · ${Fmt.duration(track.duration)}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      );
}
