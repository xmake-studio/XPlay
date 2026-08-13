import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/theme.dart';
import '../../data/storage/media_store.dart';
import '../../providers.dart';

/// A playlist's cover, in the three forms a playlist can have one.
///
/// First the cover the playlist itself was imported with — the YouTube or
/// Spotify thumbnail, cached to disk when the import ran. Failing that, a
/// mosaic of the first four *different* covers among its tracks: four copies
/// of one compilation still is not a mosaic, it is a mistake, so a playlist
/// whose tracks all share a cover shows that cover whole. Failing that, the
/// placeholder.
class PlaylistArtwork extends ConsumerWidget {
  const PlaylistArtwork({
    required this.playlist,
    required this.size,
    this.radius = XRadius.allSmall,
    super.key,
  });

  final Playlist playlist;
  final double size;
  final BorderRadius radius;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Liked Songs is the app's own playlist and wears the app's own cover: one
    // heart, always the same, so it is recognisable at the top of the sidebar
    // without reading its name. A mosaic of whatever four songs were starred
    // first would say nothing about what the playlist is.
    if (playlist.isLiked) return _LikedCover(size: size, radius: radius);

    // Watched, not read: covers arrive track by track as the download queue
    // enriches them, long after the playlist itself was written.
    ref.watch(libraryChangedProvider);
    final storage = ref.watch(servicesProvider).storage;

    final own = _resolve(playlist.artworkPath, storage);
    final covers = <File>[];
    if (own != null) {
      covers.add(own);
    } else {
      for (final path in ref.watch(playlistCoversProvider(playlist.id))) {
        final file = _resolve(path, storage);
        if (file != null) covers.add(file);
      }
    }

    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: context.colors.surfaceRaised,
        borderRadius: radius,
      ),
      clipBehavior: Clip.antiAlias,
      alignment: Alignment.center,
      child: switch (covers.length) {
        0 => Icon(
            Icons.queue_music,
            size: size * 0.42,
            color: context.colors.textTertiary,
          ),
        >= 4 => _Mosaic(files: covers.take(4).toList(), size: size),
        _ => _Cover(file: covers.first, size: size),
      },
    );
  }

  /// The file behind a stored path, or null if it is not on disk.
  ///
  /// Paths are relative to the media root so the library stays portable, and a
  /// relative path handed to [Image.file] silently resolves against the process
  /// working directory and draws nothing.
  static File? _resolve(String? relativePath, MediaStore storage) {
    if (relativePath == null) return null;
    final file = File(storage.absolutePath(relativePath));
    return file.existsSync() ? file : null;
  }
}

/// The heart tile Liked Songs wears everywhere.
class _LikedCover extends StatelessWidget {
  const _LikedCover({required this.size, required this.radius});

  final double size;
  final BorderRadius radius;

  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              context.colors.accent,
              // Toward the darker end of the accent rather than a second hue,
              // so the tile belongs to whatever theme is on.
              Color.lerp(context.colors.accent, Colors.black, 0.45)!,
            ],
          ),
          borderRadius: radius,
        ),
        alignment: Alignment.center,
        child: Icon(
          Icons.favorite,
          size: size * 0.5,
          color: context.colors.textOnAccent,
        ),
      );
}

/// Two by two, in playlist order, reading left to right.
class _Mosaic extends StatelessWidget {
  const _Mosaic({required this.files, required this.size});

  final List<File> files;
  final double size;

  @override
  Widget build(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (var row = 0; row < 2; row++)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var column = 0; column < 2; column++)
                  _Cover(file: files[row * 2 + column], size: size / 2),
              ],
            ),
        ],
      );
}

class _Cover extends StatelessWidget {
  const _Cover({required this.file, required this.size});

  final File file;
  final double size;

  @override
  Widget build(BuildContext context) => Image.file(
        file,
        width: size,
        height: size,
        fit: BoxFit.cover,
        // The sidebar rebuilds on hover; without this every rebuild flashes
        // the tile blank while the decode is re-run.
        gaplessPlayback: true,
        cacheWidth: (size * MediaQuery.devicePixelRatioOf(context)).round(),
        errorBuilder: (context, error, stackTrace) => SizedBox(
          width: size,
          height: size,
          child: Icon(
            Icons.queue_music,
            size: size * 0.42,
            color: context.colors.textTertiary,
          ),
        ),
      );
}
