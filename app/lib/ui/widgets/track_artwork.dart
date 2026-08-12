import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/theme.dart';
import '../../providers.dart';

/// A track's cover art, or a placeholder note when it has none.
///
/// Artwork paths are stored relative to the media root so the library stays
/// portable, which means nothing can render one without asking the store where
/// the root is. That indirection is why the track list and the player bar drew
/// a music-note icon and nothing else for so long: they had the track, but not
/// the store, and a relative path handed to [Image.file] silently resolves
/// against the process working directory and fails.
class TrackArtwork extends ConsumerWidget {
  const TrackArtwork({
    required this.track,
    required this.size,
    this.radius = XRadius.allSmall,
    this.placeholder,
    super.key,
  });

  final Track? track;
  final double size;
  final BorderRadius radius;

  /// Drawn instead of the note when there is no cover — the playing indicator
  /// in a track row, for instance.
  final Widget? placeholder;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Watched, not read: the cover usually arrives a few seconds after the
    // track does, once the download queue has finished enriching it.
    ref.watch(libraryChangedProvider);

    final relative = track?.artworkPath;
    File? file;
    if (relative != null) {
      final absolute = ref.watch(servicesProvider).storage.absolutePath(relative);
      final candidate = File(absolute);
      if (candidate.existsSync()) file = candidate;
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
      child: file != null
          ? Image.file(
              file,
              fit: BoxFit.cover,
              width: size,
              height: size,
              // The list rebuilds constantly; without this every rebuild
              // flashes the frame blank while the decode is re-run.
              gaplessPlayback: true,
              // Decoded once at the size actually drawn rather than at the
              // cover's own 1000-odd pixels, which is what keeps a screenful
              // of rows out of the image cache's limits.
              cacheWidth: (size * MediaQuery.devicePixelRatioOf(context)).round(),
              errorBuilder: (context, error, stackTrace) => _Fallback(
                size: size,
                child: placeholder,
              ),
            )
          : _Fallback(size: size, child: placeholder),
    );
  }
}

class _Fallback extends StatelessWidget {
  const _Fallback({required this.size, this.child});

  final double size;
  final Widget? child;

  @override
  Widget build(BuildContext context) =>
      child ??
      Icon(
        Icons.music_note,
        size: size * 0.42,
        color: context.colors.textTertiary,
      );
}
