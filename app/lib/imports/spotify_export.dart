import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../sources/source_models.dart';
import '../sources/spotify_source.dart';

/// One song as it appears in a Spotify account-data export.
///
/// The export is metadata only: a name, an artist, an album and a URI, and
/// never a length or a cover. That is enough to find the song on a source that
/// does provide audio, which is the same route a pasted Spotify link takes.
@immutable
class SpotifyExportTrack {
  const SpotifyExportTrack({
    required this.title,
    required this.artist,
    this.album,
    this.uri,
    this.addedDate,
  });

  final String title;
  final String artist;
  final String? album;

  /// `spotify:track:<id>` as written in the export, when there was one.
  final String? uri;

  final DateTime? addedDate;

  /// The bare track id, or null for a local file the user had added.
  String? get spotifyId {
    final value = uri;
    if (value == null) return null;
    final match = RegExp(r'^spotify:track:([A-Za-z0-9]+)$').firstMatch(value);
    return match?.group(1);
  }

  /// A stable key for spotting the same song twice inside one export.
  String get dedupeKey =>
      spotifyId ?? '${artist.toLowerCase()}|${title.toLowerCase()}';

  /// Turns this into something the import pipeline understands.
  ///
  /// Tracks with a real Spotify id keep it, so an export and a pasted link to
  /// the same playlist recognise each other's rows instead of importing
  /// everything twice. A local file the user had dropped into a Spotify
  /// playlist has no id at all; those become pending refs to be matched by
  /// name at download time, keyed on the name so they stay distinct.
  ///
  /// The duration is zero because the export does not carry one. Both the
  /// matcher and the size estimate treat a zero length as "unknown" rather
  /// than as a claim, which is what makes that honest.
  SourceTrack toSourceTrack() {
    final id = spotifyId;
    return SourceTrack(
      ref: id != null
          ? SourceRef(
              provider: 'spotify',
              id: id,
              url: 'https://open.spotify.com/track/$id',
            )
          : SourceRef.pending('spotify-export-$dedupeKey'),
      title: title,
      artist: artist,
      album: album,
      duration: Duration.zero,
      addedAt: addedDate == null
          ? null
          : spotifyDate('${addedDate!.toIso8601String().split('T').first}T00:00Z'),
    );
  }
}

/// A playlist read out of an export.
@immutable
class SpotifyExportPlaylist {
  const SpotifyExportPlaylist({
    required this.name,
    required this.tracks,
    this.description,
    this.lastModified,
    this.skippedItems = 0,
  });

  final String name;
  final String? description;
  final DateTime? lastModified;
  final List<SpotifyExportTrack> tracks;

  /// Entries that could not be imported: podcast episodes, and rows where
  /// Spotify wrote a null track because the song is no longer on the service.
  final int skippedItems;

  int get length => tracks.length;
}

/// Everything importable that an export contains.
@immutable
class SpotifyExport {
  const SpotifyExport({
    required this.sourcePath,
    required this.playlists,
    required this.likedSongs,
    this.accountName,
    this.warnings = const [],
  });

  /// The zip or folder this was read from.
  final String sourcePath;

  final List<SpotifyExportPlaylist> playlists;

  /// `YourLibrary.json`'s tracks, which is what Spotify calls Liked Songs.
  final List<SpotifyExportTrack> likedSongs;

  final String? accountName;

  /// Things worth telling the user about that did not stop the read: a file
  /// that would not parse, a playlist with nothing importable in it.
  final List<String> warnings;

  bool get isEmpty => playlists.isEmpty && likedSongs.isEmpty;

  int get totalTracks =>
      likedSongs.length +
      playlists.fold(0, (sum, playlist) => sum + playlist.length);
}

/// Reads a Spotify "Account data" or "Extended streaming history" export.
///
/// Spotify emails a zip; most people unpack it. Both are accepted, as is the
/// `Spotify Account Data` folder inside either one, so whatever the user
/// happens to point at works.
abstract final class SpotifyExportReader {
  static const String _tag = 'spotify-export';

  /// Files Spotify writes playlists into: `Playlist1.json`, `Playlist_2.json`.
  static final RegExp _playlistFile =
      RegExp(r'^Playlist_?\d*\.json$', caseSensitive: false);

  static final RegExp _libraryFile =
      RegExp(r'^YourLibrary\.json$', caseSensitive: false);

  static final RegExp _identityFile =
      RegExp(r'^Identity\.json$', caseSensitive: false);

  /// How large a file inside the zip may be before it is skipped.
  ///
  /// The files this reads are a few hundred kilobytes; the streaming history
  /// in the same zip can be tens of megabytes and is of no interest here.
  /// Refusing to decompress an implausible file also keeps a hand-crafted zip
  /// from filling memory.
  static const int _maxFileBytes = 64 * 1024 * 1024;

  /// Reads the export at [path], which may be a zip, the export folder, or the
  /// `Spotify Account Data` folder inside it.
  static Future<SpotifyExport> read(String path) async {
    final directory = Directory(path);
    if (directory.existsSync()) return _readDirectory(directory);

    final file = File(path);
    if (!file.existsSync()) {
      throw StorageFailure.io(operation: 'read $path');
    }
    if (p.extension(path).toLowerCase() == '.zip') {
      return _readZip(file);
    }
    throw ImportFailure.notAnExport(what: p.basename(path));
  }

  // ------------------------------------------------------------- containers

  static Future<SpotifyExport> _readDirectory(Directory directory) async {
    final entries = <String, Uint8List>{};

    await for (final entity in directory.list(recursive: true)) {
      if (entity is! File) continue;
      final name = p.basename(entity.path);
      if (!_isInteresting(name)) continue;
      final length = await entity.length();
      if (length > _maxFileBytes) continue;
      entries[entity.path] = await entity.readAsBytes();
    }

    return _assemble(directory.path, entries);
  }

  static Future<SpotifyExport> _readZip(File file) async {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(await file.readAsBytes());
    } on Object catch (error) {
      log.warn(_tag, 'could not open ${p.basename(file.path)}: $error');
      throw ImportFailure.unreadableArchive(what: p.basename(file.path));
    }

    final entries = <String, Uint8List>{};
    for (final entry in archive.files) {
      if (!entry.isFile) continue;
      final name = p.basename(entry.name);
      if (!_isInteresting(name)) continue;
      if (entry.size > _maxFileBytes) continue;
      final bytes = entry.readBytes();
      if (bytes != null) entries[entry.name] = bytes;
    }

    return _assemble(file.path, entries);
  }

  static bool _isInteresting(String basename) =>
      _playlistFile.hasMatch(basename) ||
      _libraryFile.hasMatch(basename) ||
      _identityFile.hasMatch(basename);

  // -------------------------------------------------------------- assembling

  static SpotifyExport _assemble(String sourcePath, Map<String, Uint8List> entries) {
    final playlists = <SpotifyExportPlaylist>[];
    final liked = <SpotifyExportTrack>[];
    final warnings = <String>[];
    String? accountName;

    // Sorted so Playlist1 comes before Playlist2 whichever order the
    // filesystem or the zip index happened to hand them over in.
    final paths = entries.keys.toList()..sort();

    for (final path in paths) {
      final basename = p.basename(path);
      final Map<String, Object?> json;
      try {
        json = _decode(entries[path]!);
      } on Object catch (error) {
        warnings.add('$basename could not be read ($error)');
        continue;
      }

      if (_playlistFile.hasMatch(basename)) {
        playlists.addAll(_playlistsFrom(json, basename, warnings));
      } else if (_libraryFile.hasMatch(basename)) {
        liked.addAll(_likedFrom(json));
      } else if (_identityFile.hasMatch(basename)) {
        accountName = json['displayName'] as String?;
      }
    }

    if (playlists.isEmpty && liked.isEmpty) {
      throw ImportFailure.notAnExport(what: p.basename(sourcePath));
    }

    log.info(
      _tag,
      'read ${playlists.length} playlists and ${liked.length} liked songs '
      'from ${p.basename(sourcePath)}',
    );

    return SpotifyExport(
      sourcePath: sourcePath,
      playlists: playlists,
      likedSongs: liked,
      accountName: accountName,
      warnings: warnings,
    );
  }

  /// Decodes UTF-8 JSON, tolerating the byte-order mark Spotify sometimes
  /// writes and any stray invalid bytes, which must not lose a whole file.
  static Map<String, Object?> _decode(Uint8List bytes) {
    final text = const Utf8Decoder(allowMalformed: true).convert(bytes);
    final decoded = jsonDecode(text.startsWith('﻿') ? text.substring(1) : text);
    if (decoded is! Map) {
      throw const FormatException('expected a JSON object');
    }
    return decoded.cast<String, Object?>();
  }

  static List<SpotifyExportPlaylist> _playlistsFrom(
    Map<String, Object?> json,
    String basename,
    List<String> warnings,
  ) {
    final raw = json['playlists'];
    if (raw is! List) {
      warnings.add('$basename has no playlists in it');
      return const [];
    }

    final playlists = <SpotifyExportPlaylist>[];
    for (final entry in raw) {
      if (entry is! Map) continue;

      final items = entry['items'];
      final tracks = <SpotifyExportTrack>[];
      var skipped = 0;

      if (items is List) {
        for (final item in items) {
          if (item is! Map) {
            skipped++;
            continue;
          }
          final track = _trackFrom(item['track'], addedRaw: item['addedDate']);
          if (track == null) {
            // A podcast episode, or a row Spotify emptied out because the
            // song has since been removed from the service.
            skipped++;
            continue;
          }
          tracks.add(track);
        }
      }

      final name = (entry['name'] as String?)?.trim();
      playlists.add(
        SpotifyExportPlaylist(
          name: name == null || name.isEmpty ? 'Spotify playlist' : name,
          description: (entry['description'] as String?)?.trim(),
          lastModified: _parseDate(entry['lastModifiedDate']),
          tracks: tracks,
          skippedItems: skipped,
        ),
      );
    }
    return playlists;
  }

  static List<SpotifyExportTrack> _likedFrom(Map<String, Object?> json) {
    final raw = json['tracks'];
    if (raw is! List) return const [];

    final liked = <SpotifyExportTrack>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      // YourLibrary.json names its fields differently from a playlist item:
      // `track` is the song's name here, not an object.
      final title = (entry['track'] as String?)?.trim();
      if (title == null || title.isEmpty) continue;
      liked.add(
        SpotifyExportTrack(
          title: title,
          artist: _artistOr((entry['artist'] as String?)?.trim()),
          album: (entry['album'] as String?)?.trim(),
          uri: entry['uri'] as String?,
        ),
      );
    }
    return liked;
  }

  static SpotifyExportTrack? _trackFrom(Object? raw, {Object? addedRaw}) {
    if (raw is! Map) return null;
    final title = (raw['trackName'] as String?)?.trim();
    if (title == null || title.isEmpty) return null;

    return SpotifyExportTrack(
      title: title,
      artist: _artistOr((raw['artistName'] as String?)?.trim()),
      album: (raw['albumName'] as String?)?.trim(),
      uri: raw['trackUri'] as String?,
      addedDate: _parseDate(addedRaw),
    );
  }

  static String _artistOr(String? value) =>
      value == null || value.isEmpty ? 'Unknown artist' : value;

  static DateTime? _parseDate(Object? raw) =>
      raw is String ? DateTime.tryParse(raw) : null;
}
