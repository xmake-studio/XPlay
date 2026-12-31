import 'dart:convert';
import 'dart:io';

import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../sources/source_models.dart';
import '../sources/spotify_account.dart';

/// Reads a Liked Songs list captured from the Spotify web player.
///
/// The third way in, and the one that needs nothing set up: `tool/
/// spotify_liked_songs.js` is pasted into the browser console on the Liked
/// Songs page and writes a file, which this reads. It exists because the two
/// other routes each fall short — the account-data export has no dates in it
/// and lists the songs in an order unrelated to the real one, and the Web API
/// has both but wants a developer app registered first.
///
/// What comes out is exactly what [SpotifyAccount.savedTracks] produces, so
/// everything downstream — recognising what the library already has, starring,
/// ordering — is the same code either way.
abstract final class SpotifyLikedList {
  static const String _tag = 'spotify-liked-list';

  /// Reads the captured file at [path].
  static Future<List<SpotifySavedTrack>> read(String path) async {
    final file = File(path);
    if (!file.existsSync()) {
      throw StorageFailure.io(operation: 'read $path');
    }
    return parse(await file.readAsString());
  }

  /// Parses the captured JSON.
  ///
  /// Tolerant about shape on purpose: a hand-edited file, or one from an older
  /// version of the snippet, should still import. A bare array works as well
  /// as the wrapped object, `artist` as well as `artists`, and a missing date
  /// is simply a date this cannot report — it is the *order* that matters, and
  /// that is the order the entries are in.
  static List<SpotifySavedTrack> parse(String source) {
    final Object? decoded;
    try {
      decoded = jsonDecode(source);
    } on FormatException {
      throw ImportFailure.notALikedSongsList(what: 'that file');
    }

    final entries = switch (decoded) {
      final List<Object?> list => list,
      final Map<String, Object?> map when map['tracks'] is List =>
        map['tracks']! as List<Object?>,
      _ => throw ImportFailure.notALikedSongsList(what: 'that file'),
    };

    return parseEntries(entries);
  }

  /// Reads the entries themselves, as the browser extension sends them.
  static List<SpotifySavedTrack> parseEntries(Object? entries) {
    if (entries is! List) {
      throw ImportFailure.notALikedSongsList(what: 'that page');
    }
    final saved = <SpotifySavedTrack>[];
    final seen = <String>{};
    var skipped = 0;

    for (final entry in entries) {
      if (entry is! Map) {
        skipped++;
        continue;
      }
      final parsed = _one(entry.cast<String, Object?>());
      // The same song cannot be liked twice, so a repeat is a capture that
      // saw one row under two positions. Keeping the first preserves the
      // order; keeping both would put a duplicate in Liked Songs.
      if (parsed == null || !seen.add(parsed.track.ref.id)) {
        skipped++;
        continue;
      }
      saved.add(parsed);
    }

    if (saved.isEmpty) {
      throw ImportFailure.notALikedSongsList(what: 'that file');
    }

    // `position` is what the page's own "#" column said. Sorting by it means a
    // file whose entries were written out of order still imports in the order
    // the list was in.
    saved.sort((a, b) => a.position.compareTo(b.position));

    log.info(
      _tag,
      'captured list: ${saved.length} liked songs'
      '${skipped > 0 ? ', $skipped entries skipped' : ''}',
    );
    return saved;
  }

  static SpotifySavedTrack? _one(Map<String, Object?> json) {
    final id = (json['id'] as String?)?.trim();
    // Without an id there is nothing to match on but a name, and a row with
    // neither is not a song.
    final title = (json['title'] ?? json['name']) as String?;
    if (id == null || id.isEmpty) return null;

    final artists = switch (json['artists']) {
      final List<Object?> list => [
          for (final artist in list)
            if (artist is String && artist.trim().isNotEmpty) artist.trim(),
        ],
      final String single when single.trim().isNotEmpty => [single.trim()],
      _ => const <String>[],
    };
    final artist = (json['artist'] as String?)?.trim();

    final album = (json['album'] as String?)?.trim();
    final position = switch (json['position']) {
      final num value => value.toInt(),
      _ => 1 << 30,
    };

    return SpotifySavedTrack(
      track: SourceTrack(
        ref: SourceRef(
          provider: 'spotify',
          id: id,
          url: 'https://open.spotify.com/track/$id',
        ),
        title: title?.trim().isNotEmpty ?? false ? title!.trim() : 'Unknown title',
        artist: artists.isNotEmpty
            ? artists.first
            : (artist?.isNotEmpty ?? false ? artist! : 'Unknown artist'),
        album: album == null || album.isEmpty ? null : album,
        // Zero is "unknown" to the matcher, and anything else a claim to check
        // candidates against. The console snippet never recorded one.
        duration: Duration(
          milliseconds: (json['durationMs'] as num?)?.round() ?? 0,
        ),
      ),
      addedAt: _date(json['addedAt'] ?? json['added_at']) ??
          DateTime.now().toUtc(),
      position: position,
    );
  }

  /// Reads a date, accepting the ISO form the snippet writes.
  ///
  /// The page's own wording — "3 weeks ago", "26 Sept 2020" — is deliberately
  /// not parsed here: it is localised, so a browser in another language would
  /// silently produce nonsense dates. Order does not depend on it.
  static DateTime? _date(Object? raw) =>
      raw is String ? DateTime.tryParse(raw)?.toUtc() : null;
}
