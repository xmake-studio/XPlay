import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:xplay/sources/deezer_links.dart';
import 'package:xplay_core/xplay_core.dart';

/// Reading a pasted Deezer link into a track list.
///
/// Deezer reports its errors inside a 200, pages a playlist a hundred tracks
/// at a time behind a `next` link, and writes an edition into the title that
/// `title_short` leaves out — all three are what these cover.
void main() {
  Map<String, Object?> track(
    int id, {
    String title = 'Song',
    String? short,
    String artist = 'Artist',
    int duration = 200,
    String? album = 'Album',
  }) => {
    'id': id,
    'type': 'track',
    'title': title,
    'title_short': ?short,
    'duration': duration,
    'artist': {'name': artist},
    if (album != null)
      'album': {'title': album, 'cover_xl': 'https://cdn/$id.jpg'},
  };

  http.Response json(Object body) => http.Response(
    jsonEncode(body),
    200,
    headers: {'content-type': 'application/json'},
  );

  group('recognising links', () {
    test('every page kind, in any locale', () {
      expect(
        DeezerLinkSource.parseLink('https://www.deezer.com/playlist/908622995'),
        (kind: 'playlist', id: '908622995'),
      );
      expect(
        DeezerLinkSource.parseLink('https://www.deezer.com/en/album/302127'),
        (kind: 'album', id: '302127'),
      );
      expect(
        DeezerLinkSource.parseLink(
          'https://www.deezer.com/pt-br/track/3135556',
        ),
        (kind: 'track', id: '3135556'),
      );
      expect(DeezerLinkSource.parseLink('deezer.com/fr/artist/27'), (
        kind: 'artist',
        id: '27',
      ));
      expect(
        DeezerLinkSource.isLink('https://deezer.page.link/AbC123'),
        isTrue,
      );
      expect(
        DeezerLinkSource.isLink('https://link.deezer.com/s/30abc'),
        isTrue,
      );
      expect(DeezerLinkSource.isLink('https://www.deezer.com/en/'), isFalse);
    });
  });

  group('importing', () {
    test('a playlist is paged through to the end', () async {
      final seen = <Uri>[];
      final source = DeezerLinkSource(
        httpClient: MockClient((request) async {
          final url = request.url;
          seen.add(url);
          if (url.path == '/playlist/5') {
            return json({
              'title': 'Late nights',
              'creator': {'name': 'someone'},
              'picture_xl': 'https://cdn/pl.jpg',
            });
          }
          if (url.path == '/playlist/5/tracks') {
            final index = int.parse(url.queryParameters['index']!);
            final count = index == 0 ? 100 : 20;
            return json({
              'data': [for (var i = 0; i < count; i++) track(index + i)],
              if (index == 0)
                'next': 'https://api.deezer.com/playlist/5/tracks?index=100',
            });
          }
          return http.Response('', 404);
        }),
      );
      addTearDown(source.close);

      final playlist = await source.collection(
        'https://www.deezer.com/en/playlist/5',
      );

      expect(
        seen
            .where((u) => u.path == '/playlist/5/tracks')
            .map((u) => u.queryParameters['index']),
        ['0', '100'],
      );
      expect(playlist.title, 'Late nights');
      expect(playlist.author, 'someone');
      expect(playlist.artworkUrl, 'https://cdn/pl.jpg');
      expect(playlist.origin, PlaylistOrigin.deezer);
      expect(playlist.tracks, hasLength(120));

      final first = playlist.tracks.first;
      expect(
        first.ref.provider,
        'deezer',
        reason: 'a track list only: matched to audio at download time',
      );
      expect(first.ref.url, 'https://www.deezer.com/track/0');
      expect(first.duration, const Duration(seconds: 200));
    });

    test('an edition in the title is a variant, not a new song name', () async {
      final source = DeezerLinkSource(
        httpClient: MockClient(
          (request) async => json(
            track(
              1,
              title: 'Rasputin (Live)',
              short: 'Rasputin',
              artist: 'Boney M.',
            ),
          ),
        ),
      );
      addTearDown(source.close);

      final one = await source.collection('https://www.deezer.com/track/1');
      final song = one.tracks.single;
      expect(song.title, 'Rasputin');
      expect(song.artist, 'Boney M.');
      expect(song.variant, TrackVariant.live);
    });

    test('a dash in a title does not become an artist', () async {
      final source = DeezerLinkSource(
        httpClient: MockClient(
          (request) async => json(
            track(
              1,
              title: 'Bohemian Rhapsody - Remastered 2011',
              short: 'Bohemian Rhapsody - Remastered 2011',
              artist: 'Queen',
            ),
          ),
        ),
      );
      addTearDown(source.close);

      final song = (await source.collection(
        'https://www.deezer.com/track/1',
      )).tracks.single;
      expect(song.artist, 'Queen');
      expect(song.title, 'Bohemian Rhapsody - Remastered 2011');
    });

    test('an album fills in what its own track list leaves out', () async {
      final source = DeezerLinkSource(
        httpClient: MockClient((request) async {
          if (request.url.path == '/album/9') {
            return json({
              'title': 'Nightvision',
              'artist': {'name': 'Artist'},
              'cover_xl': 'https://cdn/album.jpg',
              'release_date': '2016-05-20',
            });
          }
          return json({
            'data': [track(1, album: null), track(2, album: null)],
          });
        }),
      );
      addTearDown(source.close);

      final album = await source.collection('https://www.deezer.com/album/9');
      expect(album.tracks.every((t) => t.album == 'Nightvision'), isTrue);
      expect(album.tracks.every((t) => t.year == 2016), isTrue);
      expect(album.tracks.first.artworkUrl, 'https://cdn/album.jpg');
    });

    test('errors reported inside a 200 are read as what they are', () async {
      Future<Object> attempt(Map<String, Object?> error) async {
        final source = DeezerLinkSource(
          httpClient: MockClient((_) async => json({'error': error})),
        );
        try {
          await source.collection('https://www.deezer.com/playlist/1');
          return 'no failure';
        } on XPlayFailure catch (failure) {
          return failure;
        } finally {
          source.close();
        }
      }

      expect(
        await attempt({'type': 'Exception', 'message': 'Quota', 'code': 4}),
        isA<RateLimitFailure>(),
      );
      expect(
        await attempt({'type': 'OAuthException', 'message': 'x', 'code': 200}),
        isA<ImportFailure>(),
      );
      expect(
        await attempt({
          'type': 'DataException',
          'message': 'no data',
          'code': 800,
        }),
        isA<NotFoundFailure>(),
      );
    });

    test(
      'a CDN refusal is asked again rather than failing the import',
      () async {
        var calls = 0;
        final source = DeezerLinkSource(
          refusalPause: Duration.zero,
          httpClient: MockClient((request) async {
            calls++;
            // Akamai's "Access Denied", now and then, in front of a healthy API.
            if (calls.isOdd) {
              return http.Response('<H1>Access Denied</H1>', 403);
            }
            return json(track(1, title: 'Boston'));
          }),
        );
        addTearDown(source.close);

        final one = await source.collection('https://www.deezer.com/track/1');
        expect(one.tracks.single.title, 'Boston');
        expect(calls, 2);
      },
    );

    test('a refusal that never lifts is reported as it is', () async {
      var calls = 0;
      final source = DeezerLinkSource(
        refusalPause: Duration.zero,
        httpClient: MockClient((_) async {
          calls++;
          return http.Response('<H1>Access Denied</H1>', 403);
        }),
      );
      addTearDown(source.close);

      await expectLater(
        source.collection('https://www.deezer.com/track/1'),
        throwsA(
          isA<NetworkFailure>().having(
            (f) => f.code,
            'code',
            'network.server.403',
          ),
        ),
      );
      expect(calls, 4);
    });
  });
}
