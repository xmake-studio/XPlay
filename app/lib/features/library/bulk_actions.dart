import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../providers.dart';

/// What the selection toolbar does once the user picks an action.
///
/// Kept out of the screens because the library and the playlist screen offer
/// the same operations on the same selection, and because "delete twenty
/// tracks" is worth confirming in exactly one place rather than two.
abstract final class BulkActions {
  /// Removes tracks from the library, files and all, after confirming.
  ///
  /// Returns true when the deletion went ahead.
  static Future<bool> delete(
    BuildContext context,
    WidgetRef ref,
    List<Track> tracks,
  ) async {
    if (tracks.isEmpty) return false;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Remove ${Fmt.count(tracks.length, 'track')}?'),
        content: const Text(
          'They are taken out of your library and any downloaded audio is '
          'deleted. Tracks that share a file with something you are keeping '
          'leave that file alone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true) return false;

    final library = ref.read(libraryProvider);
    for (final track in tracks) {
      await library.delete(track.id);
    }
    if (!context.mounted) return true;
    invalidateLibraryFrom(ref);
    _say(context, 'Removed ${Fmt.count(tracks.length, 'track')}');
    return true;
  }

  /// Throws away the downloaded audio and queues it again.
  ///
  /// This is what "re-import" means for something already in the library: the
  /// entry, its playlists, its play count and its lyrics survive; only the
  /// file is fetched afresh, which is the fix for a truncated or wrong-song
  /// download.
  static Future<void> redownload(
    BuildContext context,
    WidgetRef ref,
    List<Track> tracks,
  ) async {
    if (tracks.isEmpty) return;

    final library = ref.read(libraryProvider);
    final downloads = ref.read(downloadManagerProvider);
    final quality = ref.read(settingsProvider).downloadQuality;

    // Only what actually has a file needs clearing, and the queuing happens in
    // one batch at the end. Selecting a whole imported library and pressing
    // this is a realistic thing to do — that is how you start the downloads
    // for an import you took track lists only — and per-track queuing meant a
    // write, a notification and a full rebuild of the queue view apiece.
    final requeued = <Track>[];
    for (final track in tracks) {
      if (track.isDownloaded) await library.removeDownload(track.id);
      final refreshed = library.track(track.id);
      if (refreshed == null) continue;
      // The file is only half of what "wrong song" means. The other half is the
      // recording the matcher picked, which outlives the file and would be
      // fetched again unchanged — see [DownloadManager.forgetMatch].
      requeued.add(downloads.forgetMatch(refreshed));
    }
    downloads.enqueueAll(requeued, quality: quality);

    if (!context.mounted) return;
    invalidateLibraryFrom(ref);
    _say(context, 'Queued ${Fmt.count(tracks.length, 'track')} again');
  }

  /// Deletes the audio but keeps the library entry, for freeing space.
  static Future<void> removeDownloads(
    BuildContext context,
    WidgetRef ref,
    List<Track> tracks,
  ) async {
    final downloaded = tracks.where((track) => track.isDownloaded).toList();
    if (downloaded.isEmpty) {
      _say(context, 'None of those are downloaded');
      return;
    }

    final library = ref.read(libraryProvider);
    for (final track in downloaded) {
      await library.removeDownload(track.id);
    }
    if (!context.mounted) return;
    invalidateLibraryFrom(ref);
    _say(
      context,
      'Freed the audio for ${Fmt.count(downloaded.length, 'track')}',
    );
  }

  /// Looks up cover art and lyrics for anything still missing them.
  static Future<void> findArtworkAndLyrics(
    BuildContext context,
    WidgetRef ref,
    List<Track> tracks,
  ) async {
    if (tracks.isEmpty) return;
    _say(context, 'Looking up artwork and lyrics');
    // Forced: the user pressed a button, so the automatic lookups being off is
    // not an answer to what they asked.
    await ref.read(downloadManagerProvider).enrichMissing(tracks, force: true);
    if (!context.mounted) return;
    invalidateLibraryFrom(ref);
  }

  /// Finds covers for the tracks that have none, and leaves the rest alone.
  ///
  /// The narrow version of [findArtworkAndLyrics], which is what a playlist
  /// actually needs: a hundred tracks where four are missing a cover should
  /// cost four lookups, not a hundred lookups plus a lyrics search apiece.
  static Future<void> findMissingArtwork(
    BuildContext context,
    WidgetRef ref,
    List<Track> tracks,
  ) async {
    final missing = tracks.where((track) => track.artworkPath == null).toList();
    if (missing.isEmpty) {
      _say(context, 'Every track here already has a cover');
      return;
    }

    _say(
      context,
      'Looking for artwork for ${Fmt.count(missing.length, 'track')}',
    );
    final found = await ref.read(downloadManagerProvider).findMissingArtwork(
          missing,
        );
    if (!context.mounted) return;
    invalidateLibraryFrom(ref);
    _say(
      context,
      found == 0
          ? 'No artwork found for ${Fmt.count(missing.length, 'track')}'
          : 'Found artwork for ${Fmt.count(found, 'track')}'
              '${found < missing.length ? ' of ${missing.length}' : ''}',
    );
  }

  /// Throws away the stored cover and lyrics and searches again.
  ///
  /// The difference from [findArtworkAndLyrics] is the whole point: this is
  /// what someone reaches for when the cover on screen is the wrong picture,
  /// and a pass that skips tracks which already have one would do nothing at
  /// all for them.
  static Future<void> refetchArtworkAndLyrics(
    BuildContext context,
    WidgetRef ref,
    List<Track> tracks,
  ) async {
    if (tracks.isEmpty) return;
    _say(context, 'Searching for artwork and lyrics again');
    final found =
        await ref.read(downloadManagerProvider).refetchArtworkAndLyrics(tracks);
    if (!context.mounted) return;
    invalidateLibraryFrom(ref);
    if (found > 0) _say(context, 'Finished searching');
  }

  static void _say(BuildContext context, String message) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }
}
