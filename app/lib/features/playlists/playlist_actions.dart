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

/// Deletes a playlist and everything in it, after confirming.
///
/// Confirmed and the plain [deletePlaylist] is not: this one takes audio off
/// the disk and cannot be undone, and it sits directly beneath the harmless
/// delete in the same menu.
Future<void> deletePlaylistWithTracks(
  BuildContext context,
  WidgetRef ref,
  Playlist playlist,
) async {
  final confirmed = await showDialog<bool>(
    context: context,
    builder: (dialogContext) => AlertDialog(
      title: Text('Delete "${playlist.name}" and its tracks?'),
      content: Text(
        '${Fmt.count(playlist.length, 'track')} are taken out of your library '
        'and any downloaded audio is deleted. Tracks that share a file with '
        'something you are keeping leave that file alone.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialogContext, false),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialogContext, true),
          child: const Text('Delete'),
        ),
      ],
    ),
  );
  if (confirmed != true) return;

  await ref.read(libraryProvider).deletePlaylistWithTracks(playlist.id);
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
  final missingArtwork =
      tracks.where((track) => track.artworkPath == null).length;

  // The navigator's own context, not the caller's. Entries run after the menu
  // closes, and the widget that opened it may be gone by then — the sidebar's
  // `⋯` button only exists while its row is hovered, and moving the pointer
  // onto the popup disposes it. A dialog pushed from a defunct context does
  // nothing at all, which is exactly how "Delete playlist and tracks" looked.
  final navigator = Navigator.of(context, rootNavigator: true).context;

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
      // Two entries, because they are two different sizes of job. The common
      // one is the first: a handful of tracks in a long playlist show the
      // placeholder note, and picking them out of the list by hand to select
      // them was the only way to ask about just those.
      ContextMenuEntry(
        icon: Icons.image_search,
        label: missingArtwork == 0
            ? 'Find missing artwork'
            : 'Find missing artwork '
                '(${Fmt.count(missingArtwork, 'track')})',
        detail: missingArtwork == 0
            ? 'Every track here has a cover'
            : 'Only the tracks without one',
        enabled: missingArtwork > 0,
        onSelected: () => BulkActions.findMissingArtwork(
          navigator,
          ref,
          tracks,
        ),
      ),
      ContextMenuEntry(
        icon: Icons.lyrics_outlined,
        label: 'Find artwork and lyrics',
        detail: 'For every track in this playlist',
        enabled: tracks.isNotEmpty,
        onSelected: () =>
            BulkActions.findArtworkAndLyrics(navigator, ref, tracks),
      ),
      // Liked Songs is the app's, not the user's: there is no name to change
      // and nothing to delete, since unstarring is what empties it.
      if (!playlist.isLiked) ...[
        ContextMenuEntry(
          icon: Icons.drive_file_rename_outline,
          label: 'Rename',
          onSelected: () => renamePlaylist(navigator, ref, playlist),
        ),
        ContextMenuEntry(
          icon: Icons.delete_outline,
          label: 'Delete playlist',
          detail: 'The tracks stay in your library',
          destructive: true,
          onSelected: () => deletePlaylist(ref, playlist),
        ),
        ContextMenuEntry(
          icon: Icons.delete_forever_outlined,
          label: 'Delete playlist and tracks',
          detail: 'Removes its tracks from your library too',
          enabled: tracks.isNotEmpty,
          destructive: true,
          onSelected: () => deletePlaylistWithTracks(navigator, ref, playlist),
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
