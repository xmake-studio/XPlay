import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../providers.dart';
import '../../ui/widgets/track_artwork.dart';
import '../../ui/widgets/track_row.dart';
import '../../ui/widgets/x_scrollbar.dart';
import '../player/now_playing_screen.dart';
import '../player/player_bar.dart';
import '../playlists/add_to_playlist.dart';
import 'track_menu.dart';

/// One artist, or one album.
///
/// The two are the same page with a different question behind it — a cover, a
/// name, a count and a list of tracks with everything the library can do to
/// them — so they are one screen rather than two that would drift apart.
///
/// Scoped to the library. This shows the tracks you *have* by an artist, not
/// their catalogue: browsing what you do not own means being able to play what
/// you have not downloaded, which is the listen-before-adding cache and does
/// not exist yet.
sealed class Collection {
  const Collection();

  /// Everything this collection holds, newest information each time.
  List<Track> tracks(WidgetRef ref);

  String get name;
  String get kindLabel;

  /// The line under the name: who, or how many.
  String subtitle(List<Track> tracks);
}

class ArtistCollection extends Collection {
  const ArtistCollection(this.artist);

  final String artist;

  @override
  String get name => artist;

  @override
  String get kindLabel => 'Artist';

  @override
  List<Track> tracks(WidgetRef ref) => ref.watch(artistTracksProvider(artist));

  @override
  String subtitle(List<Track> tracks) {
    final albums = {
      for (final track in tracks)
        if (track.album != null) track.album!.toLowerCase(),
    }.length;
    return [
      Fmt.count(tracks.length, 'track'),
      if (albums > 0) Fmt.count(albums, 'album'),
    ].join(' · ');
  }
}

class AlbumCollection extends Collection {
  const AlbumCollection(this.album, {this.artist});

  final String album;

  /// Narrows to one act's copy of an album title many records share.
  final String? artist;

  @override
  String get name => album;

  @override
  String get kindLabel => 'Album';

  @override
  List<Track> tracks(WidgetRef ref) =>
      ref.watch(albumTracksProvider((album: album, artist: artist)));

  @override
  String subtitle(List<Track> tracks) {
    final year = tracks.map((track) => track.year).whereType<int>().fold<int?>(
          null,
          (best, year) => best == null || year < best ? year : best,
        );
    return [
      ?artist,
      if (year != null) '$year',
      Fmt.count(tracks.length, 'track'),
    ].join(' · ');
  }
}

/// Opens [collection] as a screen of its own.
///
/// Pushed rather than made a section of the shell: it is somewhere you go from
/// a track and come back from, and the sidebar and player bar stay where they
/// were underneath.
Future<void> openCollection(BuildContext context, Collection collection) =>
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => CollectionScreen(collection: collection),
      ),
    );

/// Opens the page for whoever [track] is credited to.
///
/// With more than one name on the track it asks which, rather than guessing at
/// the first: on a collaboration the main artist is an accident of who was
/// listed first by whoever uploaded it.
Future<void> openArtistOf(
  BuildContext context,
  WidgetRef ref,
  Track track,
) async {
  final names = <String>{track.artist, ...track.additionalArtists}
      .where((name) => name.trim().isNotEmpty)
      .toList();
  if (names.isEmpty) return;
  if (names.length == 1) {
    return openCollection(context, ArtistCollection(names.first));
  }

  final chosen = await showDialog<String>(
    context: context,
    builder: (context) => SimpleDialog(
      backgroundColor: context.colors.surfaceRaised,
      title: const Text('Which artist?'),
      children: [
        for (final name in names)
          SimpleDialogOption(
            onPressed: () => Navigator.of(context).pop(name),
            child: Text(name),
          ),
      ],
    ),
  );
  if (chosen == null || !context.mounted) return;
  return openCollection(context, ArtistCollection(chosen));
}

class CollectionScreen extends ConsumerWidget {
  const CollectionScreen({required this.collection, super.key});

  final Collection collection;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tracks = collection.tracks(ref);
    final player = ref.watch(playerProvider);

    return Scaffold(
      appBar: AppBar(
        title: Text(collection.name, overflow: TextOverflow.ellipsis),
      ),
      // The transport, because this page is pushed over the shell and covers
      // the one down there. Losing it meant that opening an artist from the
      // song you were listening to took away every control for it — pause
      // included — until you navigated back out.
      bottomNavigationBar: const Column(
        mainAxisSize: MainAxisSize.min,
        children: [Divider(height: 1), PlayerBar()],
      ),
      body: tracks.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(XSpace.xl),
                child: Text(
                  'Nothing by ${collection.name} is in your library any more.',
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _Header(collection: collection, tracks: tracks),
                const Divider(height: 1),
                Expanded(
                  child: XScrollbar(
                    builder: (context, controller) => ListView.builder(
                      controller: controller,
                      primary: false,
                      itemCount: tracks.length,
                      itemExtent: XSpace.rowHeight,
                      itemBuilder: (context, index) {
                        final track = tracks[index];
                        return TrackRow(
                          track: track,
                          isCurrent: player.currentTrack?.id == track.id,
                          isPlaying: player.isPlaying,
                          onTap: () => player.playAll(tracks, startIndex: index),
                          onArtworkTap: () => NowPlayingScreen.open(context),
                          // A guest on this page's record has a page of their
                          // own, and this is the shortest way to it.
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
                          onMenu: (position) => showTrackMenu(
                            context,
                            ref,
                            track,
                            position: position,
                          ),
                          onContextMenu: (position) => showTrackMenu(
                            context,
                            ref,
                            track,
                            position: position,
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ],
            ),
    );
  }
}

/// Cover, name, counts and the two buttons that start it.
class _Header extends ConsumerWidget {
  const _Header({required this.collection, required this.tracks});

  final Collection collection;
  final List<Track> tracks;

  static const double _coverSize = 128;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final player = ref.watch(playerProvider);
    final total = tracks.fold(
      Duration.zero,
      (sum, track) => sum + track.duration,
    );

    return Padding(
      padding: const EdgeInsets.all(XSpace.lg),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // The first track's cover stands in for the collection. For an album
          // that is the album's own artwork; for an artist it is one of their
          // records, which is what a face would have been if the catalogue
          // gave us one.
          TrackArtwork(track: tracks.first, size: _coverSize),
          const SizedBox(width: XSpace.lg),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  collection.kindLabel.toUpperCase(),
                  style: Theme.of(context).textTheme.labelSmall,
                ),
                Text(
                  collection.name,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                const SizedBox(height: XSpace.xs),
                Text(
                  '${collection.subtitle(tracks)} · ${Fmt.durationLong(total)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: XSpace.md),
                Wrap(
                  spacing: XSpace.sm,
                  runSpacing: XSpace.sm,
                  children: [
                    FilledButton.icon(
                      onPressed: () => player.playAll(tracks),
                      icon: const Icon(Icons.play_arrow, size: 18),
                      label: const Text('Play'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () {
                        player.setShuffle(ShuffleMode.random);
                        player.playAll(tracks);
                      },
                      icon: const Icon(Icons.shuffle, size: 17),
                      label: const Text('Shuffle'),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => showAddToPlaylistSheet(
                        context,
                        ref,
                        [for (final track in tracks) track.id],
                      ),
                      icon: const Icon(Icons.playlist_add, size: 17),
                      label: const Text('Add to playlist'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
