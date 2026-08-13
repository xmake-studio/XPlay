import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../providers.dart';
import '../../ui/navigation.dart';
import '../../ui/widgets/context_menu.dart';
import '../../ui/widgets/playing_bars.dart';
import '../../ui/widgets/playlist_artwork.dart';
import '../../ui/widgets/x_scrollbar.dart';
import 'playlist_actions.dart';
import 'playlist_view.dart';

/// The playlists section: one playlist, or all of them.
///
/// On a wide window the sidebar is the list, so this is nearly always showing
/// a playlist. On a phone there is no sidebar, and this is both.
class PlaylistsScreen extends ConsumerWidget {
  const PlaylistsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final openId = ref.watch(openPlaylistProvider);
    if (openId != null && ref.watch(playlistProvider(openId)) != null) {
      // Keyed by id so switching playlists starts with an empty selection
      // rather than one carried over from the last one.
      return PlaylistView(playlistId: openId, key: ValueKey(openId));
    }
    return const _AllPlaylists();
  }
}

class _AllPlaylists extends ConsumerWidget {
  const _AllPlaylists();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final playlists = ref.watch(playlistsProvider);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            XSpace.lg,
            XSpace.lg,
            XSpace.lg,
            XSpace.md,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      'Playlists',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleLarge,
                    ),
                    Text(
                      playlists.isEmpty
                          ? 'None yet'
                          : Fmt.count(playlists.length, 'playlist'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
              FilledButton.icon(
                onPressed: () => createPlaylistAndOpen(context, ref),
                icon: const Icon(Icons.add, size: 17),
                label: const Text('New playlist'),
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: playlists.isEmpty
              ? const _EmptyState()
              : XScrollbar(
                  builder: (context, controller) =>
                      ReorderableListView.builder(
                    scrollController: controller,
                    primary: false,
                    buildDefaultDragHandles: false,
                    itemExtent: 64,
                    itemCount: playlists.length,
                    itemBuilder: (context, index) => _PlaylistRow(
                      playlist: playlists[index],
                      index: index,
                      key: ValueKey(playlists[index].id),
                    ),
                    onReorderItem: (from, to) {
                      ref.read(libraryProvider).reorderPlaylists(from, to);
                      invalidateLibraryFrom(ref);
                    },
                  ),
                ),
        ),
      ],
    );
  }
}

class _PlaylistRow extends ConsumerWidget {
  const _PlaylistRow({
    required this.playlist,
    required this.index,
    super.key,
  });

  final Playlist playlist;
  final int index;

  @override
  Widget build(BuildContext context, WidgetRef ref) => ContextMenuRegion(
        onRequested: (position) =>
            showPlaylistMenu(context, ref, playlist, position: position),
        longPressOpens: true,
        child: SizedBox(
        height: 64,
        child: InkWell(
          onTap: () => openPlaylist(ref, playlist.id),
          hoverColor: context.colors.surfaceHover,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: XSpace.lg),
            child: Row(
              children: [
                // Liked Songs is pinned to the top, so it shows no handle —
                // and the space is still reserved, or its cover would sit a
                // handle's width to the left of every other playlist's.
                if (playlist.isLiked)
                  const SizedBox(width: 17 + XSpace.xs)
                else
                  ReorderableDragStartListener(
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
                PlaylistArtwork(playlist: playlist, size: 44),
                const SizedBox(width: XSpace.md),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              playlist.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                fontSize: 14,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                          if (ref.watch(playingPlaylistIdProvider) ==
                              playlist.id) ...[
                            const SizedBox(width: XSpace.sm),
                            PlayingBars(
                              animate: ref.watch(isPlayingProvider),
                              size: 13,
                            ),
                          ],
                        ],
                      ),
                      const SizedBox(height: 1),
                      Text(
                        '${Fmt.count(playlist.length, 'track')} · '
                        '${playlist.origin.label}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: context.colors.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  iconSize: 18,
                  tooltip: 'Play',
                  icon: const Icon(Icons.play_arrow),
                  onPressed: () => playPlaylist(ref, playlist.id),
                ),
                PlaylistMenuButton(playlist: playlist, ref: ref, iconSize: 18),
              ],
            ),
          ),
        ),
        ),
      );
}

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.queue_music,
                size: 34,
                color: context.colors.textTertiary,
              ),
              const SizedBox(height: XSpace.lg),
              Text(
                'No playlists yet',
                style: Theme.of(context).textTheme.titleSmall,
              ),
              const SizedBox(height: XSpace.sm),
              Text(
                'Make one here, or import a YouTube or Spotify playlist with '
                '"Create a playlist" left on.',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodyMedium,
              ),
            ],
          ),
        ),
      );
}
