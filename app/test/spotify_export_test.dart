import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:xplay/imports/spotify_export.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// Reading the zip Spotify sends when a user asks for their account data, and
/// turning it into playlists and library rows.
void main() {
  /// A playlist file in the exact shape Spotify writes it.
  String playlistJson() => jsonEncode({
        'playlists': [
          {
            'name': 'Coding',
            'lastModifiedDate': '2026-05-30',
            'collaborators': <Object>[],
            'items': [
              {
                'track': {
                  'trackName': 'DICE AND ROLL',
                  'artistName': 'Odetari',
                  'albumName': 'DICE AND ROLL',
                  'trackUri': 'spotify:track:5YD2m6RFAGVjrZsRR2tnDE',
                },
                'addedDate': '2025-11-13',
              },
              {
                'track': {
                  'trackName': 'Russian Hacker',
                  'artistName': 'Арбалет',
                  'albumName': 'Russian Hacker',
                  'trackUri': 'spotify:track:7AgLm48wHHAIYE4XHEzsei',
                },
                'addedDate': '2025-11-13',
              },
              // A podcast episode someone had filed under music, and a row
              // Spotify emptied out. Neither is importable.
              {
                'episode': {
                  'episodeName': 'Outside (slowed + reverb)',
                  'showName': 'Musica que me gusta',
                  'episodeUri': 'spotify:episode:1GoUTcJh9bgACN58m4aZYO',
                },
                'addedDate': '2025-01-04',
              },
              {'track': null, 'addedDate': '2025-01-04'},
            ],
          },
          {
            'name': 'Chill',
            'lastModifiedDate': '2026-01-02',
            'description': 'evening',
            'items': [
              {
                'track': {
                  'trackName': 'Nightcall',
                  'artistName': 'Kavinsky',
                  'albumName': 'OutRun',
                  'trackUri': 'spotify:track:0U0ldCRmgCqhVvD6ksG63j',
                },
                'addedDate': '2024-02-02',
              },
              // The same song twice, which a long playlist routinely has.
              {
                'track': {
                  'trackName': 'Nightcall',
                  'artistName': 'Kavinsky',
                  'albumName': 'OutRun',
                  'trackUri': 'spotify:track:0U0ldCRmgCqhVvD6ksG63j',
                },
                'addedDate': '2024-03-02',
              },
              // A file the user had added to Spotify from their own disk: no
              // track id at all.
              {
                'track': {
                  'trackName': 'Home Recording',
                  'artistName': 'Someone',
                  'albumName': '',
                  'trackUri': 'spotify:local:::Home+Recording:212',
                },
                'addedDate': '2024-03-02',
              },
            ],
          },
        ],
      });

  String libraryJson() => jsonEncode({
        'tracks': [
          {
            'artist': 'Kungs',
            'album': 'Layers',
            'track': 'This Girl',
            'uri': 'spotify:track:1A8j067qyiNwQnZT0bzUpZ',
          },
          {
            'artist': 'CÉLINE',
            'album': 'Instinkt',
            'track': 'Dämonen',
            'uri': 'spotify:track:4dkz8L39fYoR16X9fvTBWP',
          },
        ],
        'albums': [
          {
            'artist': 'Pluffaduff',
            'album': 'All Mashed Up',
            'uri': 'spotify:album:60yKG74DNEIyibF7MsgjTN',
          },
        ],
        'shows': <Object>[],
      });

  /// Writes an export folder laid out the way Spotify's zip unpacks.
  Future<Directory> writeExportFolder() async {
    final root = await Directory.systemTemp.createTemp('xplay_export_');
    final data = Directory(p.join(root.path, 'Spotify Account Data'))
      ..createSync();
    File(p.join(data.path, 'Playlist1.json'))
        .writeAsStringSync(playlistJson());
    File(p.join(data.path, 'YourLibrary.json'))
        .writeAsStringSync(libraryJson());
    File(p.join(data.path, 'Identity.json'))
        .writeAsStringSync(jsonEncode({'displayName': 'Kirill'}));
    // The rest of the export, which has nothing importable in it.
    File(p.join(data.path, 'StreamingHistory_music_0.json'))
        .writeAsStringSync(jsonEncode([
      {'endTime': '2025-07-01 20:14', 'trackName': 'Way down We Go'},
    ]));
    return root;
  }

  File writeExportZip(Directory root) {
    final archive = Archive();
    void add(String name, String content) {
      final bytes = utf8.encode(content);
      archive.addFile(ArchiveFile(name, bytes.length, bytes));
    }

    add('Spotify Account Data/Playlist1.json', playlistJson());
    add('Spotify Account Data/YourLibrary.json', libraryJson());
    add('Spotify Account Data/Identity.json', jsonEncode({'displayName': 'K'}));

    final path = p.join(root.path, 'my_spotify_data.zip');
    File(path).writeAsBytesSync(ZipEncoder().encode(archive));
    return File(path);
  }

  group('reading an export', () {
    test('reads playlists and liked songs out of a folder', () async {
      final root = await writeExportFolder();
      addTearDown(() => root.deleteSync(recursive: true));

      final export = await SpotifyExportReader.read(root.path);

      expect(export.playlists.map((playlist) => playlist.name),
          ['Coding', 'Chill']);
      expect(export.likedSongs.length, 2);
      expect(export.likedSongs.first.title, 'This Girl');
      expect(export.likedSongs.first.artist, 'Kungs');
      expect(export.accountName, 'Kirill');
      expect(export.warnings, isEmpty);
    });

    test('the folder inside the export works just as well', () async {
      final root = await writeExportFolder();
      addTearDown(() => root.deleteSync(recursive: true));

      final export = await SpotifyExportReader.read(
        p.join(root.path, 'Spotify Account Data'),
      );

      expect(export.playlists.length, 2);
      expect(export.likedSongs.length, 2);
    });

    test('reads the zip as Spotify sends it, unpacked or not', () async {
      final root = await writeExportFolder();
      addTearDown(() => root.deleteSync(recursive: true));

      final export = await SpotifyExportReader.read(
        writeExportZip(root).path,
      );

      expect(export.playlists.length, 2);
      expect(export.playlists.first.tracks.first.title, 'DICE AND ROLL');
      expect(export.likedSongs.length, 2);
    });

    test('episodes and emptied-out rows are skipped, and counted', () async {
      final root = await writeExportFolder();
      addTearDown(() => root.deleteSync(recursive: true));

      final coding =
          (await SpotifyExportReader.read(root.path)).playlists.first;

      expect(coding.tracks.length, 2);
      expect(coding.skippedItems, 2);
      expect(coding.lastModified, DateTime(2026, 5, 30));
    });

    test('a track keeps its Spotify id, a local file gets a pending ref', () {
      const spotify = SpotifyExportTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        uri: 'spotify:track:0U0ldCRmgCqhVvD6ksG63j',
      );
      const local = SpotifyExportTrack(
        title: 'Home Recording',
        artist: 'Someone',
        uri: 'spotify:local:::Home+Recording:212',
      );

      expect(spotify.toSourceTrack().ref.provider, 'spotify');
      expect(spotify.toSourceTrack().ref.id, '0U0ldCRmgCqhVvD6ksG63j');
      expect(local.toSourceTrack().ref.needsMatching, isTrue);
      // No length is claimed: the export does not carry one.
      expect(spotify.toSourceTrack().duration, Duration.zero);
    });

    test('a folder with nothing of Spotify\'s in it is refused', () async {
      final root = await Directory.systemTemp.createTemp('xplay_empty_');
      addTearDown(() => root.deleteSync(recursive: true));
      File(p.join(root.path, 'notes.txt')).writeAsStringSync('hello');

      await expectLater(
        SpotifyExportReader.read(root.path),
        throwsA(isA<ImportFailure>()
            .having((f) => f.code, 'code', 'import.not_an_export')),
      );
    });

    test('a damaged zip says so rather than throwing raw', () async {
      final root = await Directory.systemTemp.createTemp('xplay_broken_');
      addTearDown(() => root.deleteSync(recursive: true));
      final zip = File(p.join(root.path, 'my_spotify_data.zip'))
        ..writeAsBytesSync(List<int>.filled(64, 7));

      await expectLater(
        SpotifyExportReader.read(zip.path),
        throwsA(isA<ImportFailure>()),
      );
    });

    test('a file that is not an export at all is refused', () async {
      final root = await Directory.systemTemp.createTemp('xplay_other_');
      addTearDown(() => root.deleteSync(recursive: true));
      final other = File(p.join(root.path, 'song.mp3'))
        ..writeAsBytesSync(const [0, 1, 2]);

      await expectLater(
        SpotifyExportReader.read(other.path),
        throwsA(isA<ImportFailure>()),
      );
    });

    test('a corrupt playlist file is a warning, not a lost export', () async {
      final root = await writeExportFolder();
      addTearDown(() => root.deleteSync(recursive: true));
      File(p.join(root.path, 'Spotify Account Data', 'Playlist2.json'))
          .writeAsStringSync('{ this is not json');

      final export = await SpotifyExportReader.read(root.path);

      expect(export.playlists.length, 2);
      expect(export.warnings.single, contains('Playlist2.json'));
    });
  });

  group('importing an export', () {
    test('every playlist and the liked songs land in the library', () async {
      final env = await newTestEnv();
      final root = await writeExportFolder();
      addTearDown(() => root.deleteSync(recursive: true));

      final export = await env.imports.readSpotifyExport(root.path);
      final result = await env.imports.importSpotifyExport(
        export,
        quality: AudioQuality.high,
        startDownloads: false,
      );

      final playlists = env.library.playlists();
      expect(
        playlists.map((playlist) => playlist.name).toSet(),
        {'Coding', 'Chill', Playlist.likedName},
      );
      expect(
        playlists
            .where((playlist) => !playlist.isLiked)
            .every((playlist) => playlist.origin == PlaylistOrigin.spotify),
        isTrue,
      );
      // 2 from Coding, 2 from Chill after the duplicate is dropped, 2 liked.
      expect(result.added, 6);
      expect(result.queued, 0);
      // Liked Songs is not created by the import: it is the app's own, and the
      // liked half of the export goes into it by starring.
      expect(result.playlistsCreated, 2);
      expect(result.starred, 2);
    });

    test('liked songs are starred and land in the app\'s Liked Songs',
        () async {
      final env = await newTestEnv();
      final root = await writeExportFolder();
      addTearDown(() => root.deleteSync(recursive: true));

      final export = await env.imports.readSpotifyExport(root.path);
      await env.imports.importSpotifyExport(
        export,
        quality: AudioQuality.high,
        playlists: const [],
        startDownloads: false,
      );

      final liked = env.library.playlists().single;
      expect(liked.id, Playlist.likedId);
      expect(liked.origin, PlaylistOrigin.liked);
      expect(liked.length, 2);

      final tracks = env.library.playlistTracks(Playlist.likedId);
      expect(tracks.map((track) => track.title), ['This Girl', 'Dämonen']);
      expect(tracks.every((track) => track.favorite), isTrue);

      // Unstarring is the way out, and it works on an imported track like any
      // other.
      env.library.setFavorite(tracks.first.id, favorite: false);
      expect(
        env.library.playlistTracks(Playlist.likedId).map((t) => t.title),
        ['Dämonen'],
      );
    });

    test('a liked song already in the library is starred where it is',
        () async {
      final env = await newTestEnv();
      final root = await writeExportFolder();
      addTearDown(() => root.deleteSync(recursive: true));

      final export = await env.imports.readSpotifyExport(root.path);
      // Import the liked songs once, then again: the second pass adds nothing
      // but must not lose the stars or double up the membership.
      for (var pass = 0; pass < 2; pass++) {
        await env.imports.importSpotifyExport(
          export,
          quality: AudioQuality.high,
          playlists: const [],
          startDownloads: false,
        );
      }

      expect(env.library.playlist(Playlist.likedId)!.length, 2);
      expect(env.library.stats().trackCount, 2);
    });

    test('a playlist that lists a song twice gets it once', () async {
      final env = await newTestEnv();
      final root = await writeExportFolder();
      addTearDown(() => root.deleteSync(recursive: true));

      final export = await env.imports.readSpotifyExport(root.path);
      await env.imports.importSpotifyExport(
        export,
        quality: AudioQuality.high,
        startDownloads: false,
      );

      final chill = env.library
          .playlists()
          .firstWhere((playlist) => playlist.name == 'Chill');
      expect(env.library.playlistTracks(chill.id).length, 2);
    });

    test('only the chosen playlists are imported', () async {
      final env = await newTestEnv();
      final root = await writeExportFolder();
      addTearDown(() => root.deleteSync(recursive: true));

      final export = await env.imports.readSpotifyExport(root.path);
      await env.imports.importSpotifyExport(
        export,
        quality: AudioQuality.high,
        playlists: [export.playlists.first],
        includeLikedSongs: false,
        startDownloads: false,
      );

      expect(env.library.playlists().map((playlist) => playlist.name),
          ['Coding']);
      expect(env.library.stats().trackCount, 2);
    });

    test('an import with nothing liked in it creates no Liked Songs', () async {
      final env = await newTestEnv();
      final root = await writeExportFolder();
      addTearDown(() => root.deleteSync(recursive: true));

      final export = await env.imports.readSpotifyExport(root.path);
      await env.imports.importSpotifyExport(
        export,
        quality: AudioQuality.high,
        playlists: [export.playlists.first],
        includeLikedSongs: false,
        startDownloads: false,
      );

      expect(
        env.library.playlists().map((playlist) => playlist.name),
        ['Coding'],
      );
    });

    test('a song in two playlists is stored once and shared', () async {
      final env = await newTestEnv();
      final root = await writeExportFolder();
      addTearDown(() => root.deleteSync(recursive: true));

      // The same track in both playlists, so the second import must find it.
      final export = await env.imports.readSpotifyExport(root.path);
      final shared = export.playlists.first.tracks.first;
      final extra = SpotifyExportPlaylist(
        name: 'Copy',
        tracks: [shared],
      );

      final result = await env.imports.importSpotifyExport(
        SpotifyExport(
          sourcePath: export.sourcePath,
          playlists: [export.playlists.first, extra],
          likedSongs: const [],
        ),
        quality: AudioQuality.high,
        includeLikedSongs: false,
        startDownloads: false,
      );

      expect(result.added, 2);
      expect(result.skipped, 1);
      expect(env.library.stats().trackCount, 2);
    });

    test('progress is reported part by part', () async {
      final env = await newTestEnv();
      final root = await writeExportFolder();
      addTearDown(() => root.deleteSync(recursive: true));

      final seen = <String>[];
      var lastDone = 0;
      var lastTotal = 0;

      final export = await env.imports.readSpotifyExport(root.path);
      await env.imports.importSpotifyExport(
        export,
        quality: AudioQuality.high,
        startDownloads: false,
        onProgress: (name, done, total) {
          if (name.isNotEmpty) seen.add(name);
          lastDone = done;
          lastTotal = total;
        },
      );

      expect(seen, ['Coding', 'Chill', 'Liked Songs']);
      expect(lastTotal, 3);
      expect(lastDone, lastTotal);
    });

    test('downloads are queued when asked for', () async {
      final env = await newTestEnv();
      final root = await writeExportFolder();
      addTearDown(() => root.deleteSync(recursive: true));

      final export = await env.imports.readSpotifyExport(root.path);
      final result = await env.imports.importSpotifyExport(
        export,
        quality: AudioQuality.high,
        playlists: [export.playlists.first],
        includeLikedSongs: false,
      );

      expect(result.queued, 2);
    });
  });
}
