import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:xplay/sources/soundcloud_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// Pasting a SoundCloud link: a set, a profile's uploads or its likes.
///
/// The shapes that matter are the API's paging habits — a set describes its
/// first few tracks and lists the rest as bare ids, and a profile's lists come
/// a page at a time behind a `next_href` that forgets the client id.
void main() {
  const clientId = 'KKzJxmw11tYpCs6T24P4uUYhqmjalG6M';

  Map<String, Object?> full(int id, {int durationMs = 200000, int? fullMs}) => {
    'kind': 'track',
    'id': id,
    'title': 'Artist $id - Song $id',
    'duration': durationMs,
    'full_duration': ?fullMs,
    'permalink_url': 'https://soundcloud.com/someone/song-$id',
    'artwork_url': 'https://i1.sndcdn.com/artworks-$id-large.jpg',
    'user': {'username': 'someone'},
  };

  Map<String, Object?> stub(int id) => {'kind': 'track', 'id': id};

  http.Response json(Object body) => http.Response(
    jsonEncode(body),
    200,
    headers: {'content-type': 'application/json'},
  );

  http.Client canned(
    Future<http.Response> Function(Uri url) api, {
    List<Uri>? seen,
  }) => MockClient((request) async {
    seen?.add(request.url);
    if (request.url.host == 'm.soundcloud.com') {
      return http.Response('{"clientId":"$clientId"}', 200);
    }
    return api(request.url);
  });

  group('recognising links', () {
    test('tracks, sets, profiles and their likes', () {
      for (final url in [
        'https://soundcloud.com/kordhell/murder-in-my-mind',
        'https://soundcloud.com/kordhell/sets/phonk',
        'https://soundcloud.com/kordhell/sets/private/s-AbCdE',
        'https://soundcloud.com/kordhell',
        'https://soundcloud.com/kordhell/tracks',
        'https://soundcloud.com/kordhell/likes',
        'https://m.soundcloud.com/kordhell/murder-in-my-mind',
        'https://on.soundcloud.com/AbC123',
        'soundcloud.com/kordhell',
      ]) {
        expect(SoundcloudSource.isLink(url), isTrue, reason: url);
      }
    });

    test('pages that are not one list are not links to import', () {
      for (final url in [
        'https://soundcloud.com/',
        'https://soundcloud.com/discover',
        'https://soundcloud.com/search?q=phonk',
        'https://soundcloud.com/kordhell/sets',
        'https://soundcloud.com/kordhell/reposts',
        'https://example.com/kordhell',
      ]) {
        expect(SoundcloudSource.isLink(url), isFalse, reason: url);
      }
    });
  });

  group('importing a set', () {
    test(
      'fills in the tracks it only names by id, in the set\'s order',
      () async {
        final seen = <Uri>[];
        final source = SoundcloudSource(
          httpClient: canned(seen: seen, (url) async {
            if (url.path == '/resolve') {
              return json({
                'kind': 'playlist',
                'title': 'Phonk',
                'user': {'username': 'kordhell'},
                'artwork_url': 'https://i1.sndcdn.com/artworks-set-large.jpg',
                'tracks': [full(1), stub(2), full(3), stub(4)],
              });
            }
            if (url.path == '/tracks') {
              // Answered out of order, as the batch endpoint does.
              return json([full(4), full(2)]);
            }
            return http.Response('', 404);
          }),
        );
        addTearDown(source.close);

        final set = await source.collection(
          'https://soundcloud.com/kordhell/sets/phonk?si=share&utm_medium=x',
        );

        final resolve = seen.firstWhere((u) => u.path == '/resolve');
        expect(
          resolve.queryParameters['url'],
          'https://soundcloud.com/kordhell/sets/phonk',
        );
        expect(
          seen.firstWhere((u) => u.path == '/tracks').queryParameters['ids'],
          '2,4',
        );

        expect(set.origin, PlaylistOrigin.soundcloud);
        expect(set.title, 'Phonk');
        expect(set.author, 'kordhell');
        expect(
          set.artworkUrl,
          'https://i1.sndcdn.com/artworks-set-t500x500.jpg',
        );
        expect(set.tracks.map((t) => t.ref.id), ['1', '2', '3', '4']);
        expect(set.tracks.first.title, 'Song 1');
        expect(set.tracks.first.artist, 'Artist 1');
      },
    );

    test(
      'a snippet is listed under the length of the song it stands for',
      () async {
        final source = SoundcloudSource(
          httpClient: canned(
            (url) async => json({
              'kind': 'playlist',
              'title': 'Label picks',
              'tracks': [full(1, durationMs: 30000, fullMs: 213000)],
            }),
          ),
        );
        addTearDown(source.close);

        final set = await source.collection(
          'https://soundcloud.com/label/sets/picks',
        );
        expect(
          set.tracks.single.duration,
          const Duration(seconds: 213),
          reason:
              'the queue then finds the whole song somewhere that serves '
              'it, rather than keeping thirty seconds of it',
        );
      },
    );
  });

  group('importing a profile', () {
    test(
      'likes are paged through, with the client id put back each time',
      () async {
        final seen = <Uri>[];
        final source = SoundcloudSource(
          httpClient: canned(seen: seen, (url) async {
            if (url.path == '/resolve') {
              return json({'kind': 'user', 'id': 77, 'username': 'kordhell'});
            }
            if (url.path == '/users/77/likes' &&
                url.queryParameters['cursor'] == null) {
              return json({
                'collection': [
                  {'track': full(1)},
                  // A liked set is someone else's playlist, not a song.
                  {
                    'playlist': {'id': 9, 'title': 'x'},
                  },
                ],
                'next_href':
                    'https://api-v2.soundcloud.com/users/77/likes?cursor=abc',
              });
            }
            if (url.path == '/users/77/likes') {
              return json({
                'collection': [
                  {'track': full(2)},
                  {'track': full(1)},
                ],
                'next_href': null,
              });
            }
            return http.Response('', 404);
          }),
        );
        addTearDown(source.close);

        final likes = await source.collection(
          'https://soundcloud.com/kordhell/likes',
        );

        final second = seen.lastWhere((u) => u.path == '/users/77/likes');
        expect(second.queryParameters['cursor'], 'abc');
        expect(second.queryParameters['client_id'], clientId);

        expect(likes.title, 'kordhell — likes');
        expect(likes.tracks.map((t) => t.ref.id), [
          '1',
          '2',
        ], reason: 'liked twice is still one track');
      },
    );

    test('a profile link imports its uploads', () async {
      final seen = <Uri>[];
      final source = SoundcloudSource(
        httpClient: canned(seen: seen, (url) async {
          if (url.path == '/resolve') {
            return json({'kind': 'user', 'id': 77, 'username': 'kordhell'});
          }
          if (url.path == '/users/77/tracks') {
            return json({
              'collection': [full(5), full(6)],
            });
          }
          return http.Response('', 404);
        }),
      );
      addTearDown(source.close);

      final uploads = await source.collection(
        'https://soundcloud.com/kordhell/tracks',
      );

      expect(
        seen.firstWhere((u) => u.path == '/resolve').queryParameters['url'],
        'https://soundcloud.com/kordhell',
      );
      expect(uploads.title, 'kordhell');
      expect(uploads.tracks, hasLength(2));
    });
  });
}
