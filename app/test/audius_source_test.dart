import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:xplay/sources/audius_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// The Audius adapter, driven with canned responses in the API's own shapes.
///
/// The parts worth pinning down: every request names the app, gated tracks
/// are never offered, a playlist by id comes back as a list of one, and the
/// front door going down is routed around rather than failing the import.
void main() {
  Map<String, Object?> track({
    String id = 'D7KyD',
    String title = 'Murder In My Mind',
    String user = 'Kordhell',
    int duration = 143,
    bool gated = false,
    bool streamable = true,
  }) => {
    'id': id,
    'title': title,
    'duration': duration,
    'permalink': '/kordhell/${title.toLowerCase().replaceAll(' ', '-')}',
    'play_count': 1234,
    'release_date': '2022-03-01T00:00:00Z',
    'is_streamable': streamable,
    'is_stream_gated': gated,
    'artwork': {
      '150x150': 'https://node/150.jpg',
      '480x480': 'https://node/480.jpg',
      '1000x1000': 'https://node/1000.jpg',
    },
    'user': {'id': 'u1', 'name': user, 'handle': user.toLowerCase()},
  };

  http.Response json(Object body, [int status = 200]) => http.Response(
    jsonEncode(body),
    status,
    headers: {'content-type': 'application/json'},
  );

  group('recognising links', () {
    test('tracks, playlists, albums and profiles', () {
      for (final url in [
        'https://audius.co/kordhell/murder-in-my-mind',
        'https://audius.co/kordhell/playlist/phonk-1',
        'https://audius.co/kordhell/album/lp',
        'https://audius.co/kordhell',
        'audius.co/kordhell',
      ]) {
        expect(AudiusSource.isLink(url), isTrue, reason: url);
      }
    });

    test('the site\'s own sections are not handles', () {
      for (final url in [
        'https://audius.co/',
        'https://audius.co/trending',
        'https://audius.co/search/phonk',
        'https://example.com/kordhell',
      ]) {
        expect(AudiusSource.isLink(url), isFalse, reason: url);
      }
    });
  });

  group('searching', () {
    test('names the app, drops gated tracks and reads the upload', () async {
      final seen = <Uri>[];
      final source = AudiusSource(
        httpClient: MockClient((request) async {
          seen.add(request.url);
          return json({
            'data': [
              track(),
              track(id: 'gate1', gated: true),
              track(id: 'off1', streamable: false),
              track(id: 'x2', title: 'Someone - Their Song (Slowed)'),
            ],
          });
        }),
      );
      addTearDown(source.close);

      final results = await source.search('murder in my mind');

      expect(seen.single.host, 'api.audius.co');
      expect(seen.single.path, '/v1/tracks/search');
      expect(seen.single.queryParameters['query'], 'murder in my mind');
      expect(seen.single.queryParameters['app_name'], 'XPlay');

      expect(results.map((t) => t.ref.id), ['D7KyD', 'x2']);
      final first = results.first;
      expect(first.ref.provider, 'audius');
      expect(first.ref.url, 'https://audius.co/kordhell/murder-in-my-mind');
      expect(first.artist, 'Kordhell');
      expect(first.duration, const Duration(seconds: 143));
      expect(first.artworkUrl, 'https://node/1000.jpg');
      expect(first.year, 2022);
      expect(first.viewCount, 1234);

      final edit = results.last;
      expect(
        edit.artist,
        'Someone',
        reason: 'an artist in the title wins over the uploader',
      );
      expect(edit.title, 'Their Song (Slowed)');
      expect(edit.variant, TrackVariant.slowed);
      expect(edit.uploaderName, 'Kordhell');
    });
  });

  group('streaming', () {
    test('measures the stream to report its real rate', () async {
      final source = AudiusSource(
        httpClient: MockClient((request) async {
          if (request.method == 'HEAD') {
            // 143 seconds at 320 kbps.
            return http.Response(
              '',
              200,
              headers: {'content-length': '${143 * 40000}'},
            );
          }
          return json({'data': track()});
        }),
      );
      addTearDown(source.close);

      final stream = (await source.resolveStreams(
        const SourceRef(provider: 'audius', id: 'D7KyD'),
      )).single;

      expect(stream.codec, AudioCodec.mp3);
      expect(stream.bitrateKbps, 320);
      expect(stream.sizeBytes, 143 * 40000);
      expect(
        stream.isSizeExact,
        isFalse,
        reason: 'another node may serve the download',
      );
      expect(Uri.parse(stream.url).path, '/v1/tracks/D7KyD/stream');
      expect(Uri.parse(stream.url).queryParameters['app_name'], 'XPlay');
    });

    test(
      'a gated track reports no audio, so the queue looks elsewhere',
      () async {
        final source = AudiusSource(
          httpClient: MockClient(
            (_) async => json({'data': track(gated: true)}),
          ),
        );
        addTearDown(source.close);

        await expectLater(
          source.resolveStreams(
            const SourceRef(provider: 'audius', id: 'D7KyD'),
          ),
          throwsA(
            isA<SourceFailure>().having(
              (f) => f.code,
              'code',
              'source.no_audio_stream',
            ),
          ),
        );
      },
    );

    test(
      'a track gone from every node is unavailable, not a network fault',
      () async {
        final source = AudiusSource(
          httpClient: MockClient((_) async => http.Response('', 404)),
        );
        addTearDown(source.close);

        final stream = StreamCandidate(
          url: 'https://api.audius.co/v1/tracks/D7KyD/stream?app_name=XPlay',
          codec: AudioCodec.mp3,
          bitrateKbps: 320,
          sizeBytes: 0,
          container: 'mp3',
        );
        await expectLater(
          source
              .download(
                const SourceRef(provider: 'audius', id: 'D7KyD'),
                stream,
              )
              .drain<void>(),
          throwsA(
            isA<SourceFailure>().having(
              (f) => f.code,
              'code',
              'source.unavailable',
            ),
          ),
        );
      },
    );
  });

  group('importing a link', () {
    test('a playlist resolves and lists its tracks', () async {
      final seen = <Uri>[];
      final source = AudiusSource(
        httpClient: MockClient((request) async {
          seen.add(request.url);
          if (request.url.path == '/v1/resolve') {
            // Asked for by id, a playlist comes back as a list of one.
            return json({
              'data': [
                {
                  'id': 'pl1',
                  'playlist_name': 'Phonk 1',
                  'description': 'late nights',
                  'user': {'name': 'Kordhell'},
                  'artwork': {'480x480': 'https://node/pl.jpg'},
                },
              ],
            });
          }
          if (request.url.path == '/v1/playlists/pl1/tracks') {
            return json({
              'data': [track(), track(id: 'b', title: 'Live Another Day')],
            });
          }
          return http.Response('', 404);
        }),
      );
      addTearDown(source.close);

      final playlist = await source.collection(
        'https://audius.co/kordhell/playlist/phonk-1?utm_source=share',
      );

      expect(
        seen.first.queryParameters['url'],
        'https://audius.co/kordhell/playlist/phonk-1',
        reason: 'the tracking parameters are not part of what is resolved',
      );
      expect(playlist.title, 'Phonk 1');
      expect(playlist.author, 'Kordhell');
      expect(playlist.artworkUrl, 'https://node/pl.jpg');
      expect(playlist.origin, PlaylistOrigin.audius);
      expect(playlist.tracks.map((t) => t.title), [
        'Murder In My Mind',
        'Live Another Day',
      ]);
    });

    test('a profile pages through everything it uploaded', () async {
      final offsets = <String?>[];
      final source = AudiusSource(
        httpClient: MockClient((request) async {
          if (request.url.path == '/v1/resolve') {
            return json({
              'data': {'id': 'u1', 'handle': 'kordhell', 'name': 'Kordhell'},
            });
          }
          if (request.url.path == '/v1/users/u1/tracks') {
            final offset = request.url.queryParameters['offset'];
            offsets.add(offset);
            final start = int.parse(offset ?? '0');
            final count = start == 0 ? 100 : 3;
            return json({
              'data': [
                for (var i = 0; i < count; i++) track(id: 't${start + i}'),
              ],
            });
          }
          return http.Response('', 404);
        }),
      );
      addTearDown(source.close);

      final uploads = await source.collection('https://audius.co/kordhell');

      expect(offsets, ['0', '100']);
      expect(uploads.tracks, hasLength(103));
      expect(uploads.title, 'Kordhell');
    });

    test('a single track link imports that track', () async {
      final source = AudiusSource(
        httpClient: MockClient((_) async => json({'data': track()})),
      );
      addTearDown(source.close);

      final one = await source.collection(
        'https://audius.co/kordhell/murder-in-my-mind',
      );
      expect(one.tracks.single.ref.id, 'D7KyD');
    });
  });

  group('choosing a host', () {
    test('an outage at the front door is routed to a listed node', () async {
      final seen = <String>[];
      final source = AudiusSource(
        httpClient: MockClient((request) async {
          final url = request.url;
          seen.add('${url.host}${url.path}');
          if (url.host == 'api.audius.co' && url.path == '/') {
            return json({
              'data': ['https://discovery.example.org'],
            });
          }
          if (url.host == 'api.audius.co') return http.Response('', 503);
          return json({
            'data': [track()],
          });
        }),
      );
      addTearDown(source.close);

      final first = await source.search('murder');
      final second = await source.search('again');

      expect(first, hasLength(1));
      expect(second, hasLength(1));
      expect(seen, [
        'api.audius.co/v1/tracks/search',
        'api.audius.co/',
        'discovery.example.org/v1/tracks/search',
        'discovery.example.org/v1/tracks/search',
      ], reason: 'the node, once found, is kept');
    });

    test('a refusal is not an outage and is not routed around', () async {
      final seen = <String>[];
      final source = AudiusSource(
        httpClient: MockClient((request) async {
          seen.add(request.url.path);
          return http.Response('', 429);
        }),
      );
      addTearDown(source.close);

      await expectLater(
        source.search('murder'),
        throwsA(isA<RateLimitFailure>()),
      );
      expect(seen, ['/v1/tracks/search']);
    });
  });
}
