import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/core/ids.dart';
import 'package:xplay/sync/library_archive.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// Syncing by hand: the library as a zip, carried between two devices that
/// share no server.
///
/// The whole point is that it is a *merge* and not a restore. Every test here
/// is a way of asking that same question — does importing an archive leave
/// this library holding everything it had plus everything the archive knew,
/// with the disagreements settled the way the server would settle them.
void main() {
  group('a round trip between two libraries', () {
    test('carries tracks, stars and playlists across', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      final one = away.addTrack(title: 'Nightcall', artist: 'Kavinsky');
      final two = away.addTrack(title: 'Midnight City', artist: 'M83');
      away.library.setFavorite(two.id, favorite: true);
      final playlist = away.library.createPlaylist(name: 'Drive');
      away.library.savePlaylist(
        playlist.copyWith(trackIds: [one.id, two.id]),
      );

      home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      final titles = home.library
          .search(const LibraryQuery())
          .map((track) => track.title)
          .toList();
      expect(titles, containsAll(['Nightcall', 'Midnight City']));

      final arrived = home.library.playlists().firstWhere(
            (p) => p.name == 'Drive',
          );
      expect(arrived.trackIds, hasLength(2));

      // The star travelled on the track row, and Liked Songs was rebuilt from
      // it here — exactly as it is after a pull.
      expect(
        home.library.playlistTracks(Playlist.likedId).single.title,
        'Midnight City',
      );
    });

    test('survives titles that are not written in ASCII', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      away.addTrack(title: 'Целуй меня', artist: 'Смешарики');
      away.addTrack(title: '残酷な天使のテーゼ', artist: '高橋洋子');

      home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      expect(
        home.library.search(const LibraryQuery()).map((t) => t.title),
        containsAll(['Целуй меня', '残酷な天使のテーゼ']),
      );
    });

    test('importing the same archive twice changes nothing the second time',
        () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      final track = away.addTrack(title: 'Nightcall');
      away.library.setFavorite(track.id, favorite: true);
      final list = away.library.createPlaylist(name: 'Drive');
      away.library.savePlaylist(list.copyWith(trackIds: [track.id]));

      final bytes = away.services.archive.export();
      home.services.archive.merge(bytes, what: 'away.zip');
      final second = home.services.archive.merge(bytes, what: 'away.zip');

      expect(second.changedNothing, isTrue);
      expect(home.library.search(const LibraryQuery()), hasLength(1));
      expect(
        home.library.playlists().where((p) => p.name == 'Drive'),
        hasLength(1),
      );
    });

    test('leaves everything the archive never mentioned alone', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      away.addTrack(title: 'Nightcall');
      final ours = home.addTrack(title: 'Only Here');
      final ourList = home.library.createPlaylist(name: 'Ours');
      home.library.savePlaylist(ourList.copyWith(trackIds: [ours.id]));

      home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      expect(home.library.track(ours.id), isNotNull);
      expect(
        home.library.playlists().map((p) => p.name),
        containsAll(['Ours']),
      );
      expect(home.library.search(const LibraryQuery()), hasLength(2));
    });
  });

  group('the same song on both sides', () {
    test('is one row when the ids already agree', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      final id = Ids.uuid();
      away.addTrack(id: id, title: 'Nightcall');
      home.addTrack(id: id, title: 'Nightcall');

      home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      expect(home.library.search(const LibraryQuery()), hasLength(1));
    });

    test('is recognised by its source when the ids do not', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      // Two libraries built separately give the same song two different
      // UUIDs. Merging on the id alone would import a second copy of it.
      const source = SourceRef(provider: 'youtube', id: 'MV_3Dpw-BRY');
      away.addTrack(title: 'Nightcall', source: source);
      final mine = home.addTrack(title: 'Nightcall', source: source);

      final report = home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      expect(home.library.search(const LibraryQuery()), hasLength(1));
      expect(home.library.track(mine.id), isNotNull);
      expect(report.tracksRecognised, 1);
    });

    test('is recognised by artist and title when the sources differ', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      // The Spotify import's own key, and the last resort here: the song was
      // found on YouTube on one device and on SoundCloud on the other.
      away.addTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        source: const SourceRef(provider: 'youtube', id: 'abc'),
      );
      home.addTrack(
        title: 'nightcall',
        artist: 'KAVINSKY',
        source: const SourceRef(provider: 'soundcloud', id: 'xyz'),
      );

      home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      expect(home.library.search(const LibraryQuery()), hasLength(1));
    });

    test('is left alone when only the name matches a variant', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      away.addTrack(title: 'Nightcall', variant: TrackVariant.slowed);
      home.addTrack(title: 'Nightcall');

      home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      // A slowed edit is a different song, and merging it into the original
      // would lose one of them.
      expect(home.library.search(const LibraryQuery()), hasLength(2));
    });
  });

  group('when both sides changed the same song', () {
    test('the newer change wins, whichever side it is on', () async {
      final older = DateTime.utc(2024);
      final newer = DateTime.utc(2025);

      final away = await newTestEnv();
      final home = await newTestEnv();
      final id = Ids.uuid();
      away.addTrack(id: id, title: 'Renamed there', addedAt: newer);
      home.addTrack(id: id, title: 'Renamed here', addedAt: older);

      home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );
      expect(home.library.track(id)!.title, 'Renamed there');

      // And the other way round: an archive older than what is here does not
      // undo a change made since it was written.
      final stale = await newTestEnv();
      final current = await newTestEnv();
      final otherId = Ids.uuid();
      stale.addTrack(id: otherId, title: 'Old name', addedAt: older);
      current.addTrack(id: otherId, title: 'New name', addedAt: newer);

      current.services.archive.merge(
        stale.services.archive.export(),
        what: 'stale.zip',
      );
      expect(current.library.track(otherId)!.title, 'New name');
    });

    test('play counts take the higher of the two', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      final id = Ids.uuid();
      away.addTrack(id: id, playCount: 9, addedAt: DateTime.utc(2024));
      home.addTrack(id: id, playCount: 4, addedAt: DateTime.utc(2025));

      home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      // Listening on two devices adds up rather than one clobbering the other.
      expect(home.library.track(id)!.playCount, 9);
    });

    test('the local audio file is never overwritten by the archive', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      final id = Ids.uuid();
      away.addTrack(id: id, title: 'Newer there', addedAt: DateTime.utc(2025));
      home.addTrack(
        id: id,
        title: 'Older here',
        addedAt: DateTime.utc(2024),
        downloaded: true,
      );

      home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      final merged = home.library.track(id)!;
      expect(merged.title, 'Newer there');
      // Where files are is a fact about this device, and no archive carries
      // one. The download stays playable.
      expect(merged.audio, isNotNull);
      expect(home.library.audioPath(merged), isNotNull);
    });
  });

  group('deletions', () {
    test('a tombstone removes the row it names', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      final id = Ids.uuid();
      away.addTrack(id: id, title: 'Nightcall', addedAt: DateTime.utc(2024));
      home.addTrack(id: id, title: 'Nightcall', addedAt: DateTime.utc(2024));
      await away.library.delete(id);

      home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      expect(home.library.search(const LibraryQuery()), isEmpty);
    });

    test('never deletes a song it merely matched by name', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      final theirs = away.addTrack(title: 'Nightcall', artist: 'Kavinsky');
      await away.library.delete(theirs.id);
      home.addTrack(title: 'Nightcall', artist: 'Kavinsky');

      home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      // A guess is not enough to go on for a delete: the song stays.
      expect(home.library.search(const LibraryQuery()), hasLength(1));
    });
  });

  group('playlists', () {
    test('membership is translated into this library\'s ids', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      const source = SourceRef(provider: 'youtube', id: 'shared');
      away.addTrack(title: 'Nightcall', source: source);
      final mine = home.addTrack(title: 'Nightcall', source: source);

      final list = away.library.createPlaylist(name: 'Drive');
      away.library.savePlaylist(
        list.copyWith(trackIds: [away.library.search(const LibraryQuery()).single.id]),
      );

      home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      final arrived = home.library.playlists().firstWhere(
            (p) => p.name == 'Drive',
          );
      // The archive's id for that song means nothing here; the playlist has to
      // point at the row this library keeps it in, or it shows an empty list.
      expect(arrived.trackIds, [mine.id]);
      expect(home.library.playlistTracks(arrived.id).single.id, mine.id);
    });

    test('one already here under the same name is merged, not doubled',
        () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      final theirs = away.addTrack(title: 'Nightcall');
      final theirList = away.library.createPlaylist(name: 'Drive');
      away.library.savePlaylist(theirList.copyWith(trackIds: [theirs.id]));

      final ours = home.addTrack(title: 'Only Here');
      final ourList = home.library.createPlaylist(name: 'Drive');
      home.library.savePlaylist(ourList.copyWith(trackIds: [ours.id]));

      home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      expect(
        home.library.playlists().where((p) => p.name == 'Drive'),
        hasLength(1),
      );
    });

    test('Liked Songs is rebuilt from the stars, never copied', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      final id = Ids.uuid();
      away.addTrack(id: id, title: 'Nightcall');
      away.library.setFavorite(id, favorite: true);

      // The archive holds no copy of Liked Songs at all: its membership is the
      // set of starred tracks, which already travels on the track rows.
      final entries = _entryNames(away.services.archive.export());
      expect(entries, contains('playlists.json'));
      final playlists = _playlistsIn(away.services.archive.export());
      expect(
        playlists.map((p) => p['id']),
        isNot(contains(Playlist.likedId)),
      );

      home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );
      expect(home.library.playlistTracks(Playlist.likedId).single.id, id);
    });
  });

  group('the archive and a sync server together', () {
    test('an imported change is still queued for the next push', () async {
      final away = await newTestEnv();
      final home = await newTestEnv();

      away.addTrack(title: 'Nightcall');
      // Everything here has already been pushed.
      home.tracks.clearDirty(
        home.library.search(const LibraryQuery()).map((t) => t.id),
      );

      home.services.archive.merge(
        away.services.archive.export(),
        what: 'away.zip',
      );

      // Nothing on the server has seen what arrived in the zip, so the row has
      // to stay dirty or the change would never reach the other devices.
      expect(home.tracks.dirty().map((t) => t.title), contains('Nightcall'));
    });
  });

  group('a file that is not one of ours', () {
    test('is refused rather than half-read', () async {
      final home = await newTestEnv();

      expect(
        () => home.services.archive.merge(
          Uint8List.fromList(utf8.encode('not a zip at all')),
          what: 'holiday.zip',
        ),
        throwsA(
          isA<ImportFailure>().having(
            (f) => f.code,
            'code',
            'import.not_a_library_archive',
          ),
        ),
      );

      final empty = ZipEncoder().encodeBytes(
        Archive()..addFile(ArchiveFile.string('readme.txt', 'hello')),
      );
      expect(
        () => home.services.archive.merge(empty, what: 'empty.zip'),
        throwsA(isA<ImportFailure>()),
      );
    });

    test('one from a newer version of XPlay is refused', () async {
      final home = await newTestEnv();

      final future = ZipEncoder().encodeBytes(
        Archive()
          ..addFile(
            ArchiveFile.string(
              LibraryArchive.manifestEntry,
              jsonEncode({'format': LibraryArchive.formatVersion + 1}),
            ),
          )
          ..addFile(
            ArchiveFile.string(LibraryArchive.tracksEntry, '{"tracks":[]}'),
          ),
      );

      expect(
        () => home.services.archive.merge(future, what: 'future.zip'),
        throwsA(
          isA<ImportFailure>().having(
            (f) => f.code,
            'code',
            'import.archive_too_new',
          ),
        ),
      );
    });
  });
}

List<String> _entryNames(Uint8List bytes) => [
      for (final entry in ZipDecoder().decodeBytes(bytes).files) entry.name,
    ];

List<Map<String, Object?>> _playlistsIn(Uint8List bytes) {
  final entry = ZipDecoder()
      .decodeBytes(bytes)
      .files
      .firstWhere((file) => file.name == LibraryArchive.playlistsEntry);
  final json =
      jsonDecode(utf8.decode(entry.readBytes()!)) as Map<String, Object?>;
  return [
    for (final raw in json['playlists']! as List<Object?>)
      (raw! as Map).cast<String, Object?>(),
  ];
}
