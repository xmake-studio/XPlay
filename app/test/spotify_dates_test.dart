import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/imports/spotify_export.dart';
import 'package:xplay/imports/spotify_liked_list.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// Dates added, carried over from Spotify — above all onto a library that was
/// imported before they were.
void main() {
  setUpTestEnv();

  Map<String, Object?> song(String id, String title, [String? addedAt]) => {
        'id': id,
        'title': title,
        'artists': ['Artist'],
        'durationMs': 180000,
        'addedAt': ?addedAt,
      };

  Map<String, Object?> page(List<Map<String, Object?>> tracks,
          {bool sorted = false}) =>
      {
        'service': 'spotify',
        'url': 'https://open.spotify.com/playlist/abc',
        'title': 'Road mix',
        'isCollection': true,
        'sorted': sorted,
        'tracks': tracks,
      };

  Future<void> send(Map<String, Object?> request) =>
      testEnv.imports.importFromBrowser(request, quality: AudioQuality.high);

  List<String> titles(String id) =>
      [for (final t in testEnv.library.playlistTracks(id)) t.title];

  List<Playlist> spotifyPlaylists() => [
        for (final playlist in testEnv.library.playlists())
          if (playlist.origin == PlaylistOrigin.spotify) playlist,
      ];

  /// What an import from before the dates left: no address and no dates.
  Playlist oldImport(List<(String, String)> songs) =>
      testEnv.library.createPlaylist(
        name: 'Road mix',
        origin: PlaylistOrigin.spotify,
        trackIds: [
          for (final (id, title) in songs)
            testEnv
                .addTrack(
                  title: title,
                  artist: 'Artist',
                  source: SourceRef(provider: 'spotify', id: id),
                )
                .id,
        ],
      );

  test('sending a playlist again dates and orders the one already here',
      () async {
    final old = oldImport([('B', 'Second'), ('A', 'First')]);
    final own = testEnv.addTrack(title: 'Mine');
    testEnv.library.addToPlaylist(old.id, [own.id]);

    await send(page([
      song('A', 'First', '2020-09-26T05:51:36Z'),
      song('B', 'Second', '2021-03-01T10:00:00Z'),
      song('C', 'Third', '2022-01-01T00:00:00Z'),
    ]));

    final playlist = spotifyPlaylists().single;
    expect(playlist.id, old.id, reason: 'not a second copy');
    expect(playlist.sourceUrl, 'https://open.spotify.com/playlist/abc');
    expect(titles(old.id), ['First', 'Second', 'Third', 'Mine']);
    final first = testEnv.library.playlistTracks(old.id).first;
    expect(playlist.addedDates[first.id], DateTime.utc(2020, 9, 26, 5, 51, 36));
    expect(first.addedAt, DateTime.utc(2020, 9, 26, 5, 51, 36),
        reason: 'the library sorts by this');
  });

  test('a page sorted by title brings dates but not its order', () async {
    final old = oldImport([('B', 'Second'), ('A', 'First')]);
    await send(page([
      song('A', 'First', '2020-01-01T00:00:00Z'),
      song('B', 'Second', '2021-01-01T00:00:00Z'),
    ], sorted: true));
    expect(titles(old.id), ['Second', 'First']);
    expect(spotifyPlaylists().single.addedDates, hasLength(2));
  });

  test('a playlist that only shares the name is left alone', () async {
    oldImport([('X', 'Something else')]);
    await send(page([song('A', 'First'), song('B', 'Second')]));
    expect(spotifyPlaylists(), hasLength(2));
  });

  test('dates survive a re-import that has none, and edits', () async {
    await send(page([
      song('A', 'First', '2020-01-01T00:00:00Z'),
      song('B', 'Second', '2021-01-01T00:00:00Z'),
    ]));
    await send(page([song('A', 'First'), song('B', 'Second')]));
    final id = spotifyPlaylists().single.id;
    testEnv.library
      ..renamePlaylist(id, 'Renamed')
      ..reorderPlaylist(id, 0, 1);
    expect(testEnv.library.playlist(id)!.addedDates, hasLength(2));
  });

  test('the account-data export dates a playlist imported from it before',
      () async {
    final old = oldImport([('A', 'First'), ('B', 'Second')]);
    await testEnv.imports.importSpotifyExport(
      SpotifyExport(
        sourcePath: '',
        playlists: [
          SpotifyExportPlaylist(name: 'Road mix', tracks: [
            for (final (id, title) in [('A', 'First'), ('B', 'Second')])
              SpotifyExportTrack(
                title: title,
                artist: 'Artist',
                uri: 'spotify:track:$id',
                addedDate: DateTime(2025, 11, 13),
              ),
          ]),
        ],
        likedSongs: const [],
      ),
      quality: AudioQuality.high,
      startDownloads: false,
    );
    final playlist = spotifyPlaylists().single;
    expect(playlist.id, old.id);
    expect(playlist.addedDates.values.toSet(), {DateTime.utc(2025, 11, 13)});
  });

  group('Liked Songs', () {
    Future<void> sendLiked(List<Map<String, Object?>> tracks) =>
        send({'service': 'spotify', 'liked': true, 'tracks': tracks});

    test('stand in order of their dates, however the page was sorted',
        () async {
      await sendLiked([
        {...song('A', 'Old', '2019-01-01T00:00:00Z'), 'position': 1},
        {...song('B', 'New', '2025-01-01T00:00:00Z'), 'position': 2},
        {...song('C', 'Middle', '2022-01-01T00:00:00Z'), 'position': 3},
      ]);
      expect(titles(Playlist.likedId), ['New', 'Middle', 'Old']);
    });

    test('a star made here takes its place by its own date', () async {
      final mine = testEnv.addTrack(title: 'Starred here');
      testEnv.library.setFavorite(mine.id, favorite: true);
      await sendLiked([
        {...song('A', 'Future', '2099-01-01T00:00:00Z'), 'position': 1},
        {...song('B', 'Past', '2020-01-01T00:00:00Z'), 'position': 2},
      ]);
      expect(titles(Playlist.likedId), ['Future', 'Starred here', 'Past']);
    });

    test('a song whose Spotify id a deleted copy still holds is in its place',
        () async {
      final gone = testEnv.addTrack(
        title: 'Dancin',
        artist: 'Artist',
        source: const SourceRef(provider: 'spotify', id: 'B'),
      );
      await testEnv.library.delete(gone.id);
      final kept = testEnv.addTrack(title: 'Dancin', artist: 'Artist');
      testEnv.library.setFavorite(kept.id, favorite: true);

      await sendLiked([
        {...song('A', 'New', '2025-01-01T00:00:00Z'), 'position': 1},
        {...song('B', 'Dancin', '2022-01-01T00:00:00Z'), 'position': 2},
        {...song('C', 'Old', '2019-01-01T00:00:00Z'), 'position': 3},
      ]);
      expect(titles(Playlist.likedId), ['New', 'Dancin', 'Old']);
      expect(
        testEnv.library
            .trackBySource(const SourceRef(provider: 'spotify', id: 'B'))
            ?.id,
        kept.id,
      );
    });

    test('a star from before stars were dated goes by when it was added',
        () async {
      final old = testEnv.addTrack(title: 'Undated');
      testEnv.library.setFavorite(old.id, favorite: true);
      testEnv.database.raw.execute('UPDATE playlist_tracks SET added_at = NULL');
      testEnv.database.raw.execute(
          "UPDATE tracks SET added_at = '2022-01-01T00:00:00.000Z'");
      await sendLiked([
        {...song('A', 'New', '2025-01-01T00:00:00Z'), 'position': 1},
        {...song('B', 'Old', '2019-01-01T00:00:00Z'), 'position': 2},
      ]);
      expect(titles(Playlist.likedId), ['New', 'Undated', 'Old']);
    });

    test('without dates the page order stands', () async {
      await sendLiked([
        {...song('A', 'One'), 'position': 1},
        {...song('B', 'Two'), 'position': 2},
      ]);
      expect(titles(Playlist.likedId), ['One', 'Two']);
    });

    test('1970 means unknown', () {
      final saved = SpotifyLikedList.parse(jsonEncode([
        song('A', 'One', '1970-01-01T00:00:00Z'),
      ]));
      expect(saved.single.addedAt, isNull);
    });
  });

  test('dates travel with a playlist, and an older client cannot drop them',
      () {
    final at = DateTime.utc(2026);
    final dated = Playlist(
      id: 'p',
      name: 'P',
      trackIds: const ['a', 'b'],
      addedDates: {'a': DateTime.utc(2020)},
      createdAt: at,
      updatedAt: at,
    );
    final json = dated.toSyncJson();
    expect(Playlist.fromSyncJson(json).addedDates, dated.addedDates);

    final older = Playlist.fromSyncJson({
      ...json..remove('addedDates'),
      'name': 'Renamed',
      'updatedAt': '2026-02-01T00:00:00Z',
    });
    final merged = SyncMerge.playlist(dated, older);
    expect(merged.name, 'Renamed');
    expect(merged.addedDates, dated.addedDates);
    expect(merged.updatedAt, older.updatedAt);
  });
}
