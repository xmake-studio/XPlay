import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:xplay/imports/spotify_account_service.dart';
import 'package:xplay/sources/http_json.dart';
import 'package:xplay/sources/spotify_account.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// Liked Songs in the order they were liked.
///
/// The account-data export cannot express this: it has no dates in it, and its
/// track order is unrelated to the library's — measured against the songs whose
/// dates are known from playlists, the rank correlation is zero. Spotify's own
/// library endpoint is the only thing that knows, and this is the path that
/// reads it.
void main() {
  /// A `/v1/me/tracks` page, shaped as Spotify sends it: newest save first.
  String pageJson(
    List<({String id, String title, String artist, String addedAt})> items, {
    required int total,
    String? next,
  }) =>
      jsonEncode({
        'total': total,
        'next': next,
        'items': [
          for (final item in items)
            {
              'added_at': item.addedAt,
              'track': {
                'id': item.id,
                'name': item.title,
                'duration_ms': 215000,
                'artists': [
                  {'name': item.artist},
                ],
                'album': {
                  'name': 'An album',
                  'release_date': '2019-04-05',
                  'images': [
                    {'url': 'https://example.invalid/cover.jpg'},
                  ],
                },
              },
            },
        ],
      });

  /// A Spotify account whose API is answered from [pages], one per request.
  SpotifyAccount accountServing(List<String> pages) {
    var call = 0;
    return SpotifyAccount(
      http: JsonHttp(
        serviceName: 'Spotify',
        client: MockClient((request) async {
          if (request.url.path == '/api/token') {
            return http.Response(
              jsonEncode({
                'access_token': 'access',
                'refresh_token': 'refresh',
                'expires_in': 3600,
              }),
              200,
            );
          }
          expect(request.url.path, '/v1/me/tracks');
          expect(request.headers['Authorization'], 'Bearer access');
          final body = pages[call.clamp(0, pages.length - 1)];
          call++;
          return http.Response(body, 200, headers: {
            'content-type': 'application/json; charset=utf-8',
          });
        }),
      ),
    );
  }

  group('reading the account', () {
    test('pages through saved tracks, newest first, with dates', () async {
      final account = accountServing([
        pageJson(
          [
            (
              id: 'S1',
              title: 'Newest',
              artist: 'Artist',
              addedAt: '2026-08-01T10:00:00Z'
            ),
          ],
          total: 2,
          next: 'https://api.spotify.com/v1/me/tracks?offset=1',
        ),
        pageJson(
          [
            (
              id: 'S2',
              title: 'Oldest',
              artist: 'Artist',
              addedAt: '2021-01-02T09:00:00Z'
            ),
          ],
          total: 2,
        ),
      ]);

      final progress = <(int, int)>[];
      final saved = await account.savedTracks(
        accessToken: 'access',
        onProgress: (done, total) => progress.add((done, total)),
      );

      expect(saved.map((entry) => entry.track.title), ['Newest', 'Oldest']);
      expect(saved.first.addedAt, DateTime.utc(2026, 8, 1, 10));
      expect(saved.last.addedAt, DateTime.utc(2021, 1, 2, 9));
      expect(progress.last, (2, 2));

      // The endpoint carries what the export never did: a length and a cover.
      expect(saved.first.track.duration, const Duration(seconds: 215));
      expect(saved.first.track.artworkUrl, isNotNull);
      expect(saved.first.track.year, 2019);
    });

    test('a withdrawn consent asks to connect again, not to retry', () async {
      final account = SpotifyAccount(
        http: JsonHttp(
          serviceName: 'Spotify',
          client: MockClient((request) async => http.Response('{}', 401)),
        ),
      );

      await expectLater(
        account.savedTracks(accessToken: 'stale'),
        throwsA(isA<ImportFailure>()
            .having((f) => f.code, 'code', 'import.credentials_missing')),
      );
    });
  });

  group('importing them', () {
    setUpTestEnv();

    /// The account service, wired to [pages] and to a client id, as a
    /// connected account would be.
    SpotifyAccountService connected(List<String> pages) {
      testEnv.settings.update(
        (current) => current.copyWith(
          spotifyClientId: 'client',
          spotifyRefreshToken: 'refresh',
        ),
      );
      return SpotifyAccountService(
        settings: testEnv.settings,
        account: accountServing(pages),
      );
    }

    test('puts a library imported from the export into the real order',
        () async {
      final env = testEnv;
      // What the export left behind: the songs are all there, starred, and in
      // an order that means nothing. Two of them have since been re-sourced,
      // so they no longer carry the Spotify id either.
      final fromExport = [
        for (final entry in [
          (id: 'S3', title: 'Third'),
          (id: 'S1', title: 'First'),
          (id: 'S2', title: 'Second'),
        ])
          env.addTrack(
            title: entry.title,
            artist: 'Artist',
            source: SourceRef(provider: 'spotify', id: entry.id),
          ),
      ];
      env.library.setFavorites(
        fromExport.map((track) => track.id),
        favorite: true,
      );
      env.library.save(
        env.library.track(fromExport.first.id)!.copyWith(
              source: const SourceRef(provider: 'youtube', id: 'Y3'),
            ),
      );

      final service = connected([
        pageJson(
          [
            (
              id: 'S1',
              title: 'First',
              artist: 'Artist',
              addedAt: '2026-08-01T00:00:00Z'
            ),
            (
              id: 'S2',
              title: 'Second',
              artist: 'Artist',
              addedAt: '2025-05-01T00:00:00Z'
            ),
            (
              id: 'S3',
              title: 'Third',
              artist: 'Artist',
              addedAt: '2021-01-01T00:00:00Z'
            ),
          ],
          total: 3,
        ),
      ]);

      final result = await env.imports.importLikedFromAccount(
        await service.likedSongs(),
        quality: AudioQuality.high,
        startDownloads: false,
      );

      // Nothing was added: this is the same library, put in order.
      expect(result.added, 0);
      expect(env.library.stats().trackCount, 3);
      expect(
        env.library
            .playlistTracks(Playlist.likedId)
            .map((track) => track.title),
        ['First', 'Second', 'Third'],
      );
    });

    test('songs starred here stay above the ones from the account', () async {
      final env = testEnv;
      final mine = env.addTrack(title: 'Starred in XPlay');
      env.library.setFavorite(mine.id, favorite: true);

      final service = connected([
        pageJson(
          [
            (
              id: 'S1',
              title: 'From Spotify',
              artist: 'Artist',
              addedAt: '2026-01-01T00:00:00Z'
            ),
          ],
          total: 1,
        ),
      ]);

      await env.imports.importLikedFromAccount(
        await service.likedSongs(),
        quality: AudioQuality.high,
        startDownloads: false,
      );

      // A star made here is newer than anything the account knew about, and
      // the whole point of the ordering is that the newest is first.
      expect(
        env.library
            .playlistTracks(Playlist.likedId)
            .map((track) => track.title),
        ['Starred in XPlay', 'From Spotify'],
      );
    });

    test('what is missing is added, starred and queued', () async {
      final env = testEnv;
      final service = connected([
        pageJson(
          [
            (
              id: 'S1',
              title: 'Nightcall',
              artist: 'Kavinsky',
              addedAt: '2026-01-01T00:00:00Z'
            ),
          ],
          total: 1,
        ),
      ]);

      final result = await env.imports.importLikedFromAccount(
        await service.likedSongs(),
        quality: AudioQuality.high,
        startDownloads: false,
      );

      expect(result.added, 1);
      expect(result.starred, 1);
      final added = env.library.playlistTracks(Playlist.likedId).single;
      expect(added.favorite, isTrue);
      // The length came with it, so the row is not a 0:00 placeholder waiting
      // on a download.
      expect(added.duration, const Duration(seconds: 215));
    });

    test('running it twice changes nothing', () async {
      final env = testEnv;
      final pages = [
        pageJson(
          [
            (
              id: 'S1',
              title: 'One',
              artist: 'Artist',
              addedAt: '2026-01-01T00:00:00Z'
            ),
            (
              id: 'S2',
              title: 'Two',
              artist: 'Artist',
              addedAt: '2025-01-01T00:00:00Z'
            ),
          ],
          total: 2,
        ),
      ];

      for (var pass = 0; pass < 2; pass++) {
        await env.imports.importLikedFromAccount(
          await connected(pages).likedSongs(),
          quality: AudioQuality.high,
          startDownloads: false,
        );
      }

      expect(env.library.stats().trackCount, 2);
      expect(
        env.library
            .playlistTracks(Playlist.likedId)
            .map((track) => track.title),
        ['One', 'Two'],
      );
    });
  });

  group('the order is only an order', () {
    setUpTestEnv();

    test('listing an unstarred track does not star it', () {
      final env = testEnv;
      final starred = env.addTrack(title: 'Starred');
      final other = env.addTrack(title: 'Not starred');
      env.library.setFavorite(starred.id, favorite: true);

      env.library.setLikedOrder([other.id, starred.id]);

      expect(
        env.library
            .playlistTracks(Playlist.likedId)
            .map((track) => track.title),
        ['Starred'],
      );
    });
  });
}
