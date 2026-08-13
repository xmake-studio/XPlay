import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:xplay/data/db/app_database.dart';
import 'package:xplay/data/db/playlist_dao.dart';
import 'package:xplay/data/db/schema.dart';
import 'package:xplay/data/db/track_dao.dart';
import 'package:xplay/imports/import_service.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/sources/source_registry.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// Importing the same songs twice.
///
/// A Spotify export is a track list with no audio, so every row it creates is
/// re-sourced later to the YouTube or SoundCloud recording the file actually
/// came from. That used to overwrite the Spotify id the row was imported
/// under, and with it the only thing that could recognise the song next time:
/// re-importing the export produced a second copy of the entire library,
/// starred it and downloaded it all over again.
void main() {
  group('a track answers to every source it has had', () {
    setUpTestEnv();

    test('re-sourcing a track does not lose the id it was imported under', () {
      final env = testEnv;
      const spotify = SourceRef(provider: 'spotify', id: 'S1');

      final imported = env.addTrack(title: 'Nightcall', source: spotify);
      // What the download queue does once it has found the song: the row now
      // points at the recording the audio came from.
      env.library.save(
        imported.copyWith(source: const SourceRef(provider: 'youtube', id: 'Y1')),
      );

      expect(env.library.trackBySource(spotify)?.id, imported.id);
      expect(
        env.library
            .trackBySource(const SourceRef(provider: 'youtube', id: 'Y1'))
            ?.id,
        imported.id,
      );
    });

    test('a ref belongs to the row that claimed it first', () {
      final env = testEnv;
      const shared = SourceRef(provider: 'youtube', id: 'Y1');

      final first = env.addTrack(title: 'First', source: shared);
      // Two rows on one ref is what a library that has already duplicated an
      // import looks like. The lookup has to be stable, not "whichever the
      // query returned".
      final second = env.addTrack(title: 'Second', source: shared);

      expect(env.library.trackBySource(shared)?.id, first.id);
      expect(second.id, isNot(first.id));
    });

    test('local files are not identified by their shared ref', () {
      final env = testEnv;
      env.addTrack(title: 'Mine', source: SourceRef.local);
      final second = env.addTrack(title: 'Also mine', source: SourceRef.local);

      // Every local file carries the same ref, so it can never stand in for
      // "this song" — importing a second file must not find the first.
      expect(env.library.trackBySource(SourceRef.local)?.id, isNot(second.id));
    });
  });

  group('importing the same export twice', () {
    setUpTestEnv();

    /// Imports [tracks] as liked songs, the way the export dialog does.
    Future<ImportResult> importLiked(List<SourceTrack> tracks) =>
        testEnv.imports.commit(
          ImportPreview(
            title: Playlist.likedName,
            kind: LinkKind.spotifyPlaylist,
            origin: PlaylistOrigin.spotify,
            tracks: tracks,
            alreadyInLibrary: 0,
          ),
          quality: AudioQuality.high,
          createPlaylist: false,
          star: true,
          startDownloads: false,
        );

    test('adds nothing the second time, even after the songs were sourced',
        () async {
      final env = testEnv;
      final export = [
        for (var i = 0; i < 3; i++)
          SourceTrack(
            ref: SourceRef(provider: 'spotify', id: 'S$i'),
            title: 'Song $i',
            artist: 'Artist',
            duration: Duration.zero,
          ),
      ];

      final first = await importLiked(export);
      expect(first.added, 3);

      // The queue finds each one and repoints the row at the real recording,
      // exactly as `_downloadAndCommit` does.
      for (final track in env.library.playlistTracks(Playlist.likedId)) {
        env.library.save(
          track.copyWith(
            source: SourceRef(provider: 'youtube', id: 'Y${track.title.last}'),
          ),
        );
      }

      final second = await importLiked(export);

      expect(second.added, 0);
      expect(second.skipped, 3);
      expect(env.library.stats().trackCount, 3);
      expect(env.library.playlist(Playlist.likedId)!.length, 3);
    });

    test('a song whose id was lost altogether is recognised by name', () async {
      final env = testEnv;
      // A row imported before aliases were kept: it was matched to a real
      // recording long ago and the Spotify id it arrived under is gone from
      // the database entirely. The name is the only thing left to go on, and
      // it is not ASCII — which is most of this library.
      final existing = env.addTrack(
        title: 'Dämonen',
        artist: 'CÉLINE',
        source: const SourceRef(provider: 'soundcloud', id: '792530719'),
      );

      const ref = SourceRef(provider: 'spotify', id: 'S9');
      final result = await importLiked([
        const SourceTrack(
          ref: ref,
          title: 'Dämonen',
          artist: 'CÉLINE',
          duration: Duration.zero,
        ),
      ]);

      expect(result.added, 0);
      expect(result.skipped, 1);
      expect(env.library.stats().trackCount, 1);
      // And it is not a guess that has to be made again: the ref now belongs
      // to the track, so the next import matches on it directly.
      expect(env.library.trackBySource(ref)?.id, existing.id);
    });

    test('two uploads of one song stay two tracks', () async {
      final env = testEnv;
      final first = env.addTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        source: const SourceRef(provider: 'youtube', id: 'Y1'),
      );

      // A YouTube link names one recording, and the name is not what makes it
      // that one: a second upload under the same title is a different import.
      final result = await testEnv.imports.commit(
        ImportPreview(
          title: 'Nightcall',
          kind: LinkKind.youtubeVideo,
          origin: PlaylistOrigin.manual,
          tracks: const [
            SourceTrack(
              ref: SourceRef(provider: 'youtube', id: 'Y2'),
              title: 'Nightcall',
              artist: 'Kavinsky',
              duration: Duration(minutes: 4),
            ),
          ],
          alreadyInLibrary: 0,
        ),
        quality: AudioQuality.high,
        createPlaylist: false,
        startDownloads: false,
      );

      expect(result.added, 1);
      expect(env.library.stats().trackCount, 2);
      expect(
        env.library
            .trackBySource(const SourceRef(provider: 'youtube', id: 'Y1'))
            ?.id,
        first.id,
      );
    });

    test('queues no downloads for songs it already has', () async {
      final env = testEnv;
      final export = [
        SourceTrack(
          ref: const SourceRef(provider: 'spotify', id: 'S1'),
          title: 'Nightcall',
          artist: 'Kavinsky',
          duration: Duration.zero,
        ),
      ];

      await importLiked(export);
      final imported = env.library.playlistTracks(Playlist.likedId).single;
      // Sourced *and* downloaded, which is the state the second import found
      // nine hundred songs in.
      env.library.save(
        imported.copyWith(
          source: const SourceRef(provider: 'youtube', id: 'Y1'),
          audio: LocalAudio(
            relativePath: 'audio/K/${imported.id}.opus',
            codec: AudioCodec.opus,
            bitrateKbps: 160,
            sizeBytes: 1024,
            quality: AudioQuality.high,
            downloadedAt: DateTime.now().toUtc(),
          ),
        ),
      );

      final again = await testEnv.imports.commit(
        ImportPreview(
          title: Playlist.likedName,
          kind: LinkKind.spotifyPlaylist,
          origin: PlaylistOrigin.spotify,
          tracks: export,
          alreadyInLibrary: 0,
        ),
        quality: AudioQuality.high,
        createPlaylist: false,
        star: true,
      );

      expect(again.added, 0);
      expect(again.queued, 0);
      expect(env.library.stats().trackCount, 1);
    });
  });

  group('a library that already doubled up is repaired', () {
    /// Builds a database at v4 — the schema before source aliases existed —
    /// holding the wreckage of an export imported twice, and migrates it the
    /// way opening the app does.
    AppDatabase migrateFromV4(void Function(Database raw) seed) {
      final directory = Directory.systemTemp.createTempSync('xplay_v4_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final path = p.join(directory.path, 'library.db');

      final raw = sqlite3.open(path);
      for (var version = 0; version < 4; version++) {
        for (final statement in Schema.migrations[version]) {
          raw.execute(statement);
        }
      }
      raw.execute('PRAGMA user_version = 4');
      seed(raw);
      raw.close();

      final database = AppDatabase.open(path);
      addTearDown(database.close);
      return database;
    }

    /// One track row, with only the columns these tests care about.
    void insertTrack(
      Database raw,
      String id, {
      String title = 'Nightcall',
      String artist = 'Kavinsky',
      String variant = 'original',
      String? provider,
      String? sourceId,
      String? audioPath,
      bool favorite = false,
      int playCount = 0,
      String? artworkPath,
      String addedAt = '2026-08-01T00:00:00.000Z',
    }) {
      raw.execute(
        'INSERT INTO tracks (id, title, artist, variant, source_provider, '
        'source_id, audio_path, favorite, play_count, artwork_path, '
        'added_at, updated_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        [
          id,
          title,
          artist,
          variant,
          provider,
          sourceId,
          audioPath,
          favorite ? 1 : 0,
          playCount,
          artworkPath,
          addedAt,
          addedAt,
        ],
      );
    }

    void like(Database raw, String trackId, int position) => raw.execute(
          'INSERT INTO playlist_tracks (playlist_id, position, track_id) '
          'VALUES (?, ?, ?)',
          [Playlist.likedId, position, trackId],
        );

    test('the second copy of a song is folded into the first', () {
      final database = migrateFromV4((raw) {
        // The original: imported from the export, since re-sourced to YouTube
        // and downloaded. Its Spotify id is gone, which is the whole bug.
        insertTrack(
          raw,
          'original',
          provider: 'youtube',
          sourceId: 'Y1',
          audioPath: 'audio/K/original.opus',
          favorite: true,
          playCount: 4,
        );
        // The copy the second import made: still a Spotify row, still waiting
        // for the download it should never have been given.
        insertTrack(
          raw,
          'copy',
          provider: 'spotify',
          sourceId: 'S1',
          favorite: true,
          playCount: 1,
          artworkPath: 'artwork/copy.jpg',
          addedAt: '2026-08-13T00:00:00.000Z',
        );
        like(raw, 'original', 0);
        like(raw, 'copy', 1);
        raw.execute(
          'INSERT INTO downloads (id, track_id, quality, state, created_at, '
          "updated_at) VALUES ('job', 'copy', 'high', 'queued', ?, ?)",
          ['2026-08-13T00:00:00.000Z', '2026-08-13T00:00:00.000Z'],
        );
      });

      final tracks = TrackDao(database);
      final playlists = PlaylistDao(database);

      // One song, one row, and it is the one holding the file.
      expect(tracks.countAll(), 1);
      expect(tracks.byId('original')!.deleted, isFalse);
      expect(tracks.byId('copy')!.deleted, isTrue);
      expect(tracks.byId('copy')!.audio, isNull);

      // The copy's Spotify id moves to the survivor, so the next import of the
      // same export recognises it instead of making a third row.
      expect(
        tracks.bySource(const SourceRef(provider: 'spotify', id: 'S1'))?.id,
        'original',
      );
      expect(
        tracks.bySource(const SourceRef(provider: 'youtube', id: 'Y1'))?.id,
        'original',
      );

      // And what the copy knew that the survivor did not.
      final survivor = tracks.byId('original')!;
      expect(survivor.favorite, isTrue);
      expect(survivor.playCount, 5);
      expect(survivor.artworkPath, 'artwork/copy.jpg');

      // Liked Songs lists it once, where it was before the second import.
      expect(playlists.byId(Playlist.likedId)!.trackIds, ['original']);

      // The redundant download is gone from the queue.
      expect(
        database.raw.select('SELECT COUNT(*) AS n FROM downloads').first
            .columnAt(0),
        0,
      );
    });

    test('the row holding the file is the one kept', () {
      final database = migrateFromV4((raw) {
        insertTrack(raw, 'no-file', provider: 'spotify', sourceId: 'S1');
        insertTrack(
          raw,
          'downloaded',
          provider: 'youtube',
          sourceId: 'Y1',
          audioPath: 'audio/K/downloaded.opus',
          addedAt: '2026-08-13T00:00:00.000Z',
        );
      });

      final tracks = TrackDao(database);
      // Even though it arrived later: throwing away the row with the audio
      // would mean downloading the song a third time.
      expect(tracks.byId('downloaded')!.deleted, isFalse);
      expect(tracks.byId('no-file')!.deleted, isTrue);
    });

    test('a different version of the same song is left alone', () {
      final database = migrateFromV4((raw) {
        insertTrack(raw, 'original', provider: 'youtube', sourceId: 'Y1');
        insertTrack(
          raw,
          'slowed',
          variant: 'slowed',
          provider: 'youtube',
          sourceId: 'Y2',
        );
        insertTrack(
          raw,
          'other-artist',
          artist: 'Somebody else',
          provider: 'youtube',
          sourceId: 'Y3',
        );
      });

      expect(TrackDao(database).countAll(), 3);
    });

    test('a library with nothing duplicated is untouched', () {
      final database = migrateFromV4((raw) {
        insertTrack(raw, 'one', provider: 'youtube', sourceId: 'Y1');
        insertTrack(raw, 'two', title: 'Sahara', provider: 'youtube',
            sourceId: 'Y2');
        like(raw, 'one', 0);
      });

      final tracks = TrackDao(database);
      expect(tracks.countAll(), 2);
      expect(PlaylistDao(database).byId(Playlist.likedId)!.trackIds, ['one']);
      // Every row still answers to the ref it holds.
      expect(
        tracks.bySource(const SourceRef(provider: 'youtube', id: 'Y2'))?.id,
        'two',
      );
    });
  });

  group('files left behind by a merge', () {
    setUpTestEnv();

    test('audio nothing points at any more is reclaimed', () async {
      final env = testEnv;
      final kept = env.addTrack(title: 'Kept', downloaded: true);
      final merged = env.addTrack(title: 'Merged away', downloaded: true);
      final orphan = File(
        env.storage.absolutePath(merged.audio!.relativePath),
      );
      expect(orphan.existsSync(), isTrue);

      // What the repair migration leaves behind: a row that has given up its
      // file, and a file with nothing referring to it.
      env.library.save(merged.copyWith(audio: null));

      expect(await env.library.sweepOrphanedAudio(), 1);
      expect(orphan.existsSync(), isFalse);
      expect(
        File(env.storage.absolutePath(kept.audio!.relativePath)).existsSync(),
        isTrue,
      );
    });

    test('a file two tracks share stays put', () async {
      final env = testEnv;
      // Chapters cut out of one recording: both rows point at the one file.
      final first = env.addTrack(
        title: 'Part one',
        downloaded: true,
        relativePath: 'audio/M/mix.opus',
      );
      final second = env.addTrack(
        title: 'Part two',
        downloaded: true,
        relativePath: 'audio/M/mix.opus',
      );

      env.library.save(second.copyWith(audio: null));

      expect(await env.library.sweepOrphanedAudio(), 0);
      expect(
        File(env.storage.absolutePath(first.audio!.relativePath)).existsSync(),
        isTrue,
      );
    });
  });
}

extension on String {
  /// Last character, for turning `Song 2` into the id `Y2`.
  String get last => substring(length - 1);
}
