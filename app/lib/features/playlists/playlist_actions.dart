import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../providers.dart';
import '../../ui/navigation.dart';
import '../../ui/widgets/context_menu.dart';
import '../library/bulk_actions.dart';
import 'add_to_playlist.dart';

/// Starts a playlist without opening it.
///
/// The sidebar and the list of playlists both offer this, because wanting to
/// hear a playlist and wanting to look at one are different intentions and
/// only one of them should cost a navigation.
void playPlaylist(WidgetRef ref, String playlistId, {bool shuffle = false}) {
  final tracks = ref.read(libraryProvider).playlistTracks(playlistId);
  if (tracks.isEmpty) return;
  final player = ref.read(playerProvider);
  if (shuffle) player.setShuffle(ShuffleMode.random);
  player.playAll(tracks, collectionId: playlistId);
}

/// Asks for a name, creates the playlist and shows it.
Future<void> createPlaylistAndOpen(BuildContext context, WidgetRef ref) async {
  final name = await promptForPlaylistName(context);
  if (name == null || !context.mounted) return;
  final playlist = ref.read(libraryProvider).createPlaylist(name: name);
  invalidateLibraryFrom(ref);
  openPlaylist(ref, playlist.id);
}

Future<void> renamePlaylist(
  BuildContext context,
  WidgetRef ref,
  Playlist playlist,
) async {
  final name = await promptForPlaylistName(
    context,
    initial: playlist.name,
    title: 'Rename playlist',
    action: 'Rename',
  );
  if (name == null) return;
  ref.read(libraryProvider).renamePlaylist(playlist.id, name);
  invalidateLibraryFrom(ref);
}

/// Deletes a playlist. The tracks in it are untouched.
void deletePlaylist(WidgetRef ref, Playlist playlist) {
  ref.read(libraryProvider).deletePlaylist(playlist.id);
  // Whatever was showing it has to stop: the shell keeps the open playlist as
  // an id, and an id with no playlist behind it renders nothing at all.
  if (ref.read(openPlaylistProvider) == playlist.id) closePlaylist(ref);
  invalidateLibraryFrom(ref);
}

/// The row menu, shared by the sidebar and the list of playlists so a playlist
/// offers the same things wherever it is looked at.
///
/// A popup anchored at [position] rather than a bottom sheet, so a right-click
/// opens it where the cursor is — the gesture every desktop user tries first,
/// and the one this app had no answer for at all.
Future<void> showPlaylistMenu(
  BuildContext context,
  WidgetRef ref,
  Playlist playlist, {
  required Offset position,
}) {
  final tracks = ref.read(libraryProvider).playlistTracks(playlist.id);

  return showContextMenu(
    context,
    position: position,
    header: _PlaylistHeader(playlist: playlist),
    entries: [
      ContextMenuEntry(
        icon: Icons.play_arrow,
        label: 'Play',
        enabled: tracks.isNotEmpty,
        onSelected: () => playPlaylist(ref, playlist.id),
      ),
      ContextMenuEntry(
        icon: Icons.shuffle,
        label: 'Shuffle',
        enabled: tracks.isNotEmpty,
        onSelected: () => playPlaylist(ref, playlist.id, shuffle: true),
      ),
      ContextMenuEntry(
        icon: Icons.image_search,
        label: 'Find artwork and lyrics',
        detail: 'For every track in this playlist',
        enabled: tracks.isNotEmpty,
        onSelected: () =>
            BulkActions.findArtworkAndLyrics(context, ref, tracks),
      ),
      // Liked Songs is the app's, not the user's: there is no name to change
      // and nothing to delete, since unstarring is what empties it.
      if (!playlist.isLiked) ...[
        ContextMenuEntry(
          icon: Icons.drive_file_rename_outline,
          label: 'Rename',
          onSelected: () => renamePlaylist(context, ref, playlist),
        ),
        ContextMenuEntry(
          icon: Icons.delete_outline,
          label: 'Delete playlist',
          detail: 'The tracks stay in your library',
          destructive: true,
          onSelected: () => deletePlaylist(ref, playlist),
        ),
      ],
    ],
  );
}

/// The `⋯` button beside a playlist, which reports where it is so the menu
/// opens beneath it, and opens the same menu on a right-click.
///
/// Takes its caller's [ref] rather than owning one. The sidebar only builds
/// this button while the row is hovered, and opening the menu moves the pointer
/// onto the popup — so the button is disposed while its own menu is still on
/// screen, and a callback that then reached for its `ref` threw "cannot use ref
/// after the widget was disposed" instead of deleting the playlist. The row
/// outlives the menu; the button does not.
class PlaylistMenuButton extends StatelessWidget {
  const PlaylistMenuButton({
    required this.playlist,
    required this.ref,
    this.iconSize = 19,
    this.style,
    super.key,
  });

  final Playlist playlist;
  final WidgetRef ref;
  final double iconSize;
  final ButtonStyle? style;

  @override
  Widget build(BuildContext context) => IconButton(
        tooltip: 'Playlist options',
        iconSize: iconSize,
        style: style,
        icon: const Icon(Icons.more_horiz),
        onPressed: () {
          final box = context.findRenderObject() as RenderBox?;
          showPlaylistMenu(
            context,
            ref,
            playlist,
            position: box == null
                ? Offset.zero
                : box.localToGlobal(box.size.bottomLeft(Offset.zero)),
          );
        },
      );
}

class _PlaylistHeader extends StatelessWidget {
  const _PlaylistHeader({required this.playlist});

  final Playlist playlist;

  @override
  Widget build(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            playlist.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.titleSmall,
          ),
          Text(
            '${Fmt.count(playlist.length, 'track')} · '
            '${playlist.origin.label}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      );
}
