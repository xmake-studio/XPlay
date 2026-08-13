import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:xplay/imports/spotify_liked_list.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// The list captured from the web player by `tool/spotify_liked_songs.js`.
///
/// The route that needs nothing registered: the Liked Songs page already shows
/// every song, in order, with a "Date added" column, and the export — which
/// has neither the order nor the dates — cannot be made to say the same thing.
void main() {
  String fileJson(List<Map<String, Object?>> tracks) => jsonEncode({
        'source': 'spotify-web-player',
        'capturedAt': '2026-08-13T18:00:00.000Z',
        'count': tracks.length,
        'tracks': tracks,
      });

  Map<String, Object?> entry(
    int position,
    String id,
    String title, {
    List<String> artists = const ['Artist'],
    String? addedAt,
  }) =>
      {
        'position': position,
        'id': id,
        'title': title,
        'artists': artists,
        'album': 'An album',
        'added': '2 weeks ago',
        'addedAt': addedAt,
      };

  group('parsing a captured list', () {
    test('reads the songs in the order the page listed them', () {
      final saved = SpotifyLikedList.parse(fileJson([
        entry(1, 'S1', 'Newest', addedAt: '2026-08-01T00:00:00.000Z'),
        entry(2, 'S2', 'Middle'),
        entry(3, 'S3', 'Oldest', addedAt: '2020-07-19T00:00:00.000Z'),
      ]));

      expect(saved.map((e) => e.track.title), ['Newest', 'Middle', 'Oldest']);
      expect(saved.first.track.ref.provider, 'spotify');
      expect(saved.first.track.ref.id, 'S1');
      expect(saved.first.addedAt, DateTime.utc(2026, 8, 1));
      // No length is claimed: the page shows a running time, and a guess is
      // worse than nothing to the matcher.
      expect(saved.first.track.duration, Duration.zero);
    });

    test('entries written out of order are put back by position', () {
      final saved = SpotifyLikedList.parse(fileJson([
        entry(3, 'S3', 'Third'),
        entry(1, 'S1', 'First'),
        entry(2, 'S2', 'Second'),
      ]));

      expect(saved.map((e) => e.track.title), ['First', 'Second', 'Third']);
    });

    test('a song seen twice while scrolling is kept once', () {
      final saved = SpotifyLikedList.parse(fileJson([
        entry(1, 'S1', 'One'),
        entry(2, 'S1', 'One again'),
        entry(3, 'S2', 'Two'),
      ]));

      expect(saved.length, 2);
      expect(saved.map((e) => e.track.title), ['One', 'Two']);
    });

    test('a removed track keeps its id and is not dropped', () {
      // Spotify renders a track it no longer has with no name and no artist
      // link. The id still identifies it, and the library may well have it.
      final saved = SpotifyLikedList.parse(fileJson([
        {
          'position': 1,
          'id': 'S1',
          'title': '',
          'artists': <String>[],
          'album': 'Гуляйполе',
          'added': '15 Apr 2023',
        },
      ]));

      expect(saved.single.track.ref.id, 'S1');
      expect(saved.single.track.title, 'Unknown title');
      expect(saved.single.track.artist, 'Unknown artist');
    });

    test('a bare array works, and so does a single artist string', () {
      final saved = SpotifyLikedList.parse(jsonEncode([
        {'id': 'S1', 'title': 'One', 'artist': 'Kavinsky'},
      ]));

      expect(saved.single.track.artist, 'Kavinsky');
    });

    test('something that is not a captured list says so', () {
      for (final bad in ['not json at all', '{}', '[]', '[{"title":"no id"}]']) {
        expect(
          () => SpotifyLikedList.parse(bad),
          throwsA(isA<ImportFailure>()
              .having((f) => f.code, 'code', 'import.not_a_liked_list')),
          reason: bad,
        );
      }
    });

    test('reads from a file, and says so when there is none', () async {
      final dir = await Directory.systemTemp.createTemp('xplay_liked_');
      addTearDown(() => dir.deleteSync(recursive: true));
      final file = File(p.join(dir.path, 'spotify-liked-songs.json'))
        ..writeAsStringSync(fileJson([entry(1, 'S1', 'One')]));

      expect((await SpotifyLikedList.read(file.path)).single.track.title, 'One');
      await expectLater(
        SpotifyLikedList.read(p.join(dir.path, 'missing.json')),
        throwsA(isA<StorageFailure>()),
      );
    });
  });

  group('importing one', () {
    setUpTestEnv();

    test('orders what the library has and adds what it does not', () async {
      final env = testEnv;
      // Two songs already here from the export, in the wrong order and with
      // one of them re-sourced so its Spotify id is gone.
      final older = env.addTrack(
        title: 'Older',
        artist: 'Artist',
        source: const SourceRef(provider: 'spotify', id: 'S2'),
      );
      final newer = env.addTrack(
        title: 'Newer',
        artist: 'Artist',
        source: const SourceRef(provider: 'spotify', id: 'S1'),
      );
      env.library.setFavorites([older.id, newer.id], favorite: true);
      env.library.save(
        env.library.track(newer.id)!.copyWith(
              source: const SourceRef(provider: 'youtube', id: 'Y1'),
            ),
      );

      final saved = SpotifyLikedList.parse(fileJson([
        entry(1, 'S9', 'Liked yesterday'),
        entry(2, 'S1', 'Newer'),
        entry(3, 'S2', 'Older'),
      ]));

      final result = await env.imports.importLikedFromAccount(
        saved,
        quality: AudioQuality.high,
        startDownloads: false,
      );

      expect(result.added, 1);
      expect(result.skipped, 2);
      expect(
        env.library.playlistTracks(Playlist.likedId).map((t) => t.title),
        ['Liked yesterday', 'Newer', 'Older'],
      );
    });
  });
}
