import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:xplay/sources/soundcloud_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// The SoundCloud adapter, driven with canned responses.
///
/// The shapes here are copied from live replies, because that is where the
/// surprises were: the client id is read off the mobile site rather than the
/// desktop one, the audio comes out of an HLS playlist rather than the
/// `progressive` transcoding every track still advertises, and a thirty-second
/// label preview looks exactly like the song until you check its length.
void main() {
  const clientId = 'KKzJxmw11tYpCs6T24P4uUYhqmjalG6M';
  const authorization = 'eyJ0eXAiOiJKV1QiLCJhbGciOiJIUzI1NiJ9.abc.def';
  const mediaHost = 'https://api-v2.soundcloud.com/media/soundcloud:tracks:1';

  Map<String, Object?> transcoding(String protocol, String preset) => {
        'url': '$mediaHost/uuid/stream/'
            '${protocol == 'progressive' ? 'progressive' : protocol}',
        'preset': preset,
        'format': {
          'protocol': protocol,
          'mime_type':
              preset.startsWith('mp3') ? 'audio/mpeg' : 'audio/mp4; codecs=x',
        },
      };

  Map<String, Object?> trackJson({
    List<Map<String, Object?>>? transcodings,
    int durationMs = 258000,
    String policy = 'ALLOW',
  }) =>
      {
        'id': 1234567,
        'title': 'Kavinsky - Nightcall (Slowed + Reverb)',
        'duration': durationMs,
        'policy': policy,
        'track_authorization': authorization,
        'permalink_url': 'https://soundcloud.com/someone/nightcall',
        'artwork_url': 'https://i1.sndcdn.com/artworks-abc-large.jpg',
        'display_date': '2019-04-02T00:00:00Z',
        'playback_count': 91234,
        'user': {'username': 'Reposts Daily'},
        'media': {
          'transcodings': transcodings ??
              [
                // The order the live API uses: encrypted first, then the
                // legacy pair.
                transcoding('ctr-encrypted-hls', 'aac_160k'),
                transcoding('hls', 'aac_96k'),
                transcoding('hls', 'mp3_1_0'),
                transcoding('progressive', 'mp3_1_0'),
              ],
        },
      };

  const playlist = '''
#EXTM3U
#EXT-X-VERSION:6
#EXT-X-PLAYLIST-TYPE:VOD
#EXTINF:9.9,
https://cf-hls-media.sndcdn.com/media/0/1/one.128.mp3
#EXTINF:9.9,
https://cf-hls-media.sndcdn.com/media/0/2/two.128.mp3
#EXT-X-ENDLIST
''';

  /// Serves the mobile page, the API, the media redirector and the segments.
  http.Client canned({
    Map<String, Object?>? track,
    List<Map<String, Object?>>? collection,
    String? mobilePage,
    Map<String, Object?>? media,
    String playlistBody = playlist,
    List<String>? seen,
  }) =>
      MockClient((request) async {
        final url = request.url;
        seen?.add(url.toString());

        if (url.host == 'm.soundcloud.com') {
          return http.Response(
            mobilePage ??
                '<script>{"clientId":"$clientId","other":1}</script>',
            200,
          );
        }
        if (url.host == 'cf-hls-media.sndcdn.com') {
          return url.path.endsWith('.m3u8')
              ? http.Response(playlistBody, 200)
              : http.Response.bytes(List<int>.filled(1024, 7), 200);
        }
        if (url.path.startsWith('/media/')) {
          return http.Response(
            jsonEncode(media ??
                {
                  'url': 'https://cf-hls-media.sndcdn.com/playlist/x/'
                      'playlist.m3u8',
                }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        if (url.path == '/search/tracks') {
          return http.Response(
            jsonEncode({'collection': collection ?? [trackJson()]}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        return http.Response(
          jsonEncode(track ?? trackJson()),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

  group('finding the client id', () {
    test('reads it off the mobile site, once', () async {
      final seen = <String>[];
      final source = SoundcloudSource(httpClient: canned(seen: seen));
      addTearDown(source.close);

      await source.search('nightcall slowed');
      await source.search('something else');

      expect(
        seen.where((url) => url.contains('m.soundcloud.com')).length,
        1,
        reason: 'looked up once and kept for the session',
      );
      expect(seen.last, contains('client_id=$clientId'));
      expect(
        seen.any((url) => url.startsWith('https://soundcloud.com')),
        isFalse,
        reason: 'the desktop host is filtered on some networks and is only '
            'the fallback',
      );
    });

    test('falls back to the player bundles when the mobile page has none',
        () async {
      final source = SoundcloudSource(
        httpClient: MockClient((request) async {
          if (request.url.host == 'm.soundcloud.com') {
            return http.Response('<html>nothing here</html>', 200);
          }
          if (request.url.host == 'soundcloud.com') {
            return http.Response(
              '<script src="https://a-v2.sndcdn.com/assets/9-last.js"></script>',
              200,
            );
          }
          if (request.url.host == 'a-v2.sndcdn.com') {
            return http.Response('x={client_id:"$clientId"}', 200);
          }
          return http.Response(
            jsonEncode({'collection': <Object>[]}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(source.close);

      expect(await source.search('anything'), isEmpty);
    });

    test('a rotated id is looked up again, once', () async {
      var apiCalls = 0;
      var idLookups = 0;
      final source = SoundcloudSource(
        httpClient: MockClient((request) async {
          if (request.url.host == 'm.soundcloud.com') {
            idLookups++;
            return http.Response('{"clientId":"$clientId"}', 200);
          }
          apiCalls++;
          return http.Response('{"error":"unauthorized"}', 401);
        }),
      );
      addTearDown(source.close);

      await expectLater(
        source.search('anything'),
        throwsA(isA<XPlayFailure>()),
      );
      expect(apiCalls, 2, reason: 'one retry with a fresh id, then it stands');
      expect(idLookups, 2);
    });

    test('a player that hides its id fails clearly', () async {
      final source = SoundcloudSource(
        httpClient: MockClient(
          (request) async => http.Response('<html>nothing</html>', 200),
        ),
      );
      addTearDown(source.close);

      await expectLater(
        source.search('anything'),
        throwsA(
          isA<XPlayFailure>()
              .having((f) => f.code, 'code', 'source.extractor_broken'),
        ),
      );
    });
  });

  group('reading a result', () {
    test('the artist comes from the title, not the reposting account',
        () async {
      final source = SoundcloudSource(httpClient: canned());
      addTearDown(source.close);

      final track = (await source.search('nightcall')).single;

      expect(track.artist, 'Kavinsky');
      // The variant marker stays in the title, as it does for a YouTube
      // result: it is how the library tells two versions of one song apart.
      expect(track.title, 'Nightcall (Slowed + Reverb)');
      expect(track.variant, TrackVariant.slowed);
      expect(track.uploaderName, 'Reposts Daily');
      expect(track.ref.provider, 'soundcloud');
      expect(track.ref.id, '1234567');
      expect(track.duration, const Duration(seconds: 258));
      expect(track.artworkUrl, contains('t500x500'));
      expect(track.year, 2019);
    });

    test('a thirty-second label preview is not offered as the song', () async {
      final source = SoundcloudSource(
        httpClient: canned(
          collection: [
            trackJson(durationMs: 30000),
            trackJson(durationMs: 194000),
          ],
        ),
      );
      addTearDown(source.close);

      final results = await source.search('enemy imagine dragons');

      expect(results, hasLength(1));
      expect(results.single.duration, const Duration(seconds: 194));
    });
  });

  group('getting at the audio', () {
    test('HLS is preferred over the progressive transcoding', () async {
      final source = SoundcloudSource(httpClient: canned());
      addTearDown(source.close);

      final streams = await source.resolveStreams(
        const SourceRef(provider: 'soundcloud', id: '1234567'),
      );

      // The encrypted and AAC variants are dropped; MP3 HLS leads.
      expect(streams, hasLength(2));
      expect(streams.first.providerTag, 'hls');
      expect(streams.last.providerTag, 'progressive');
      expect(
        StreamCandidate.pickBest(streams, AudioQuality.high)!.providerTag,
        'hls',
        reason: 'progressive answers {} more often than it answers a URL',
      );
      expect(streams.first.codec, AudioCodec.mp3);
      expect(streams.first.container, 'mp3');
      expect(
        streams.first.isSizeExact,
        isFalse,
        reason: 'the size is the bitrate times the length, not a count',
      );
      expect(
        streams.first.url,
        contains('track_authorization='),
        reason: 'the media endpoint refuses the request without it',
      );
    });

    test('a track with only encrypted streams reports no audio', () async {
      final source = SoundcloudSource(
        httpClient: canned(
          track: trackJson(
            transcodings: [
              transcoding('ctr-encrypted-hls', 'aac_160k'),
              transcoding('cbc-encrypted-hls', 'abr_sq'),
            ],
          ),
        ),
      );
      addTearDown(source.close);

      await expectLater(
        source.resolveStreams(
          const SourceRef(provider: 'soundcloud', id: '1234567'),
        ),
        throwsA(isA<SourceFailure>()),
      );
    });

    test('a blocked track is refused before anything is downloaded', () async {
      final source = SoundcloudSource(
        httpClient: canned(track: trackJson(policy: 'BLOCK')),
      );
      addTearDown(source.close);

      await expectLater(
        source.resolveStreams(
          const SourceRef(provider: 'soundcloud', id: '1234567'),
        ),
        throwsA(isA<SourceFailure>()),
      );
    });

    test('the playlist segments arrive as one file', () async {
      final source = SoundcloudSource(httpClient: canned());
      addTearDown(source.close);

      final ref = const SourceRef(provider: 'soundcloud', id: '1234567');
      final stream = (await source.resolveStreams(ref)).first;

      var received = 0;
      await for (final chunk in source.download(ref, stream)) {
        received += chunk.length;
      }

      expect(received, 2048, reason: 'both segments, end to end');
    });

    // The window is what makes a track arrive quickly — twenty-six segments
    // took two seconds in sequence and seven hundred milliseconds six at a
    // time — and it used to be refilled in batches, so every six segments the
    // connections went idle waiting for the slowest of them. The first of
    // those stalls is the one the user watches.
    test('the segment window rolls rather than emptying and refilling',
        () async {
      const segments = 18;
      final body = StringBuffer('#EXTM3U\n');
      for (var i = 0; i < segments; i++) {
        body.writeln('#EXTINF:9.9,');
        body.writeln('https://cf-hls-media.sndcdn.com/media/0/$i/s$i.128.mp3');
      }
      body.writeln('#EXT-X-ENDLIST');

      // The first segment never answers until the test says so, which is the
      // shape a stalled CDN connection actually has.
      final held = Completer<void>();
      final asked = <String>[];

      final source = SoundcloudSource(
        httpClient: MockClient((request) async {
          final url = request.url;
          if (url.host == 'm.soundcloud.com') {
            return http.Response('{"clientId":"$clientId"}', 200);
          }
          if (url.host == 'cf-hls-media.sndcdn.com') {
            if (url.path.endsWith('.m3u8')) {
              return http.Response(body.toString(), 200);
            }
            asked.add(url.path);
            if (url.path.endsWith('/s0.128.mp3')) await held.future;
            return http.Response.bytes(List<int>.filled(1024, 7), 200);
          }
          if (url.path.startsWith('/media/')) {
            return http.Response(
              jsonEncode({
                'url': 'https://cf-hls-media.sndcdn.com/playlist/x/'
                    'playlist.m3u8',
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response(
            jsonEncode(trackJson()),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(source.close);

      final ref = const SourceRef(provider: 'soundcloud', id: '1234567');
      final stream = (await source.resolveStreams(ref)).first;

      var received = 0;
      final transfer = source.download(ref, stream).listen((chunk) {
        received += chunk.length;
      });
      addTearDown(transfer.cancel);

      // Everything except the held segment has had its turn by now. Batched,
      // this could never exceed the six of the first window, because segment
      // six was not asked for until segment zero had been handed on.
      await pumpEventQueue();
      expect(
        asked.length,
        greaterThan(6),
        reason: 'the freed connections were given to later segments while the '
            'first one was still outstanding',
      );

      held.complete();
      await transfer.asFuture<void>();
      expect(received, segments * 1024, reason: 'in order and complete');
      expect(asked, hasLength(segments), reason: 'each one asked for once');
    });

    test('an unfinished playlist is refused rather than saved short',
        () async {
      final source = SoundcloudSource(
        httpClient: canned(
          // Real shape: a track still being transcoded serves a partial
          // window and leaves off the end marker.
          playlistBody: '#EXTM3U\n#EXTINF:9.9,\n'
              'https://cf-hls-media.sndcdn.com/media/0/1/one.128.mp3\n',
        ),
      );
      addTearDown(source.close);

      final ref = const SourceRef(provider: 'soundcloud', id: '1234567');
      final stream = (await source.resolveStreams(ref)).first;

      await expectLater(
        source.download(ref, stream).drain<void>(),
        throwsA(
          isA<XPlayFailure>()
              .having((f) => f.code, 'code', 'source.extractor_broken'),
        ),
      );
    });

    test('a stalled segment is fetched again, not the whole track', () async {
      // The behaviour that produced 744 of the 760 errors in an overnight run:
      // the CDN accepts a request for one segment and then never answers it.
      // Every byte already transferred used to be thrown away and the track
      // started over, which for a forty-segment track is a coin flip repeated
      // forty times.
      var attempts = 0;
      final source = SoundcloudSource(
        httpClient: MockClient((request) async {
          final url = request.url;
          if (url.host == 'm.soundcloud.com') {
            return http.Response('{"clientId":"$clientId"}', 200);
          }
          if (url.host == 'cf-hls-media.sndcdn.com') {
            if (url.path.endsWith('.m3u8')) {
              return http.Response(playlist, 200);
            }
            // The first segment refuses once, then behaves.
            if (url.path.endsWith('one.128.mp3') && attempts++ == 0) {
              throw http.ClientException('connection closed', url);
            }
            return http.Response.bytes(List<int>.filled(1024, 7), 200);
          }
          if (url.path.startsWith('/media/')) {
            return http.Response(
              jsonEncode({
                'url': 'https://cf-hls-media.sndcdn.com/playlist/x/playlist.m3u8',
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response(
            jsonEncode(trackJson()),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(source.close);

      final ref = const SourceRef(provider: 'soundcloud', id: '1234567');
      final stream = (await source.resolveStreams(ref)).first;

      var received = 0;
      await for (final chunk in source.download(ref, stream)) {
        received += chunk.length;
      }

      expect(received, 2048, reason: 'the whole track, despite the stall');
      expect(attempts, 2, reason: 'only the segment that failed was refetched');
    });

    test('a segment that never recovers fails the track', () async {
      final source = SoundcloudSource(
        httpClient: MockClient((request) async {
          final url = request.url;
          if (url.host == 'm.soundcloud.com') {
            return http.Response('{"clientId":"$clientId"}', 200);
          }
          if (url.host == 'cf-hls-media.sndcdn.com') {
            if (url.path.endsWith('.m3u8')) {
              return http.Response(playlist, 200);
            }
            throw http.ClientException('connection closed', url);
          }
          if (url.path.startsWith('/media/')) {
            return http.Response(
              jsonEncode({
                'url': 'https://cf-hls-media.sndcdn.com/playlist/x/playlist.m3u8',
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          return http.Response(
            jsonEncode(trackJson()),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(source.close);

      final ref = const SourceRef(provider: 'soundcloud', id: '1234567');
      final stream = (await source.resolveStreams(ref)).first;

      await expectLater(
        source.download(ref, stream).drain<void>(),
        throwsA(isA<NetworkFailure>()),
      );
    });

    test('a transcoding the service will not serve says so', () async {
      final source = SoundcloudSource(
        httpClient: canned(media: const <String, Object?>{}),
      );
      addTearDown(source.close);

      final ref = const SourceRef(provider: 'soundcloud', id: '1234567');
      final stream = (await source.resolveStreams(ref)).first;

      await expectLater(
        source.download(ref, stream).drain<void>(),
        throwsA(
          isA<SourceFailure>()
              .having((f) => f.code, 'code', 'source.no_audio_stream'),
        ),
      );
    });
  });
}
