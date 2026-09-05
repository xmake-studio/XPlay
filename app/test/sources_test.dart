import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:xplay/data/settings/app_settings.dart';
import 'package:xplay/sources/deezer_source.dart';
import 'package:xplay/sources/http_json.dart';
import 'package:xplay/sources/lrclib_source.dart';
import 'package:xplay/sources/proxy_client.dart';
import 'package:xplay/sources/source_registry.dart';
import 'package:xplay/sources/spotify_source.dart';
import 'package:xplay/sources/youtube_sabr.dart';
import 'package:xplay/sources/youtube_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// Provider adapters, driven with canned responses.
///
/// The live equivalents live in `test/manual`; these cover the parts that
/// break without anyone noticing — a link shape nobody thought of, a service
/// answering 429, a body that is not JSON at all.
JsonHttp _http(
  String service,
  Future<http.Response> Function(http.Request request) handler,
) =>
    JsonHttp(serviceName: service, client: MockClient((r) => handler(r)));

http.Response _json(Object body) => http.Response(
      jsonEncode(body),
      200,
      headers: {'content-type': 'application/json'},
    );

void main() {
  group('recognising what was pasted', () {
    final registry = SourceRegistry(settings: AppSettings.initial());
    tearDownAll(registry.close);

    void expectKind(String input, LinkKind kind) {
      expect(registry.classify(input), kind, reason: input);
    }

    test('YouTube links in all their shapes', () {
      for (final url in [
        'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
        'https://youtu.be/dQw4w9WgXcQ',
        'https://www.youtube.com/shorts/dQw4w9WgXcQ',
        'https://www.youtube.com/embed/dQw4w9WgXcQ',
        'https://www.youtube.com/live/dQw4w9WgXcQ',
        'https://m.youtube.com/watch?v=dQw4w9WgXcQ&t=42s',
        'dQw4w9WgXcQ',
      ]) {
        expectKind(url, LinkKind.youtubeVideo);
      }
    });

    test('a video inside a playlist imports the video', () {
      // What the user is looking at is the video, not the hundred others.
      expectKind(
        'https://www.youtube.com/watch?v=dQw4w9WgXcQ&list=PLabcdefghijkl',
        LinkKind.youtubeVideo,
      );
    });

    test('a playlist with no video id imports the playlist', () {
      expectKind(
        'https://www.youtube.com/playlist?list=PLabcdefghijkl',
        LinkKind.youtubePlaylist,
      );
      expectKind('PLabcdefghijklmn', LinkKind.youtubePlaylist);
    });

    test('Spotify links, web and app form', () {
      expectKind(
        'https://open.spotify.com/playlist/37i9dQZF1DXcBWIGoYBM5M',
        LinkKind.spotifyPlaylist,
      );
      expectKind(
        'https://open.spotify.com/intl-de/album/1ATL5GLyefJaxhQzSPVrLX',
        LinkKind.spotifyAlbum,
      );
      expectKind('spotify:track:4cOdK2wGLETKBW3PvgPWqT', LinkKind.spotifyTrack);
    });

    test('anything else is treated as a search', () {
      expectKind('daft punk around the world', LinkKind.searchQuery);
      expectKind('', LinkKind.unknown);
    });

    test('an unrecognised URL is not silently searched for', () {
      expectKind('https://example.com/some/page', LinkKind.unknown);
    });
  });

  group('YouTube url parsing', () {
    test('pulls the id out of every shape', () {
      expect(
        YoutubeSource.videoIdOf('https://www.youtube.com/watch?v=dQw4w9WgXcQ'),
        'dQw4w9WgXcQ',
      );
      expect(
        YoutubeSource.videoIdOf('https://youtu.be/dQw4w9WgXcQ?si=abc'),
        'dQw4w9WgXcQ',
      );
      expect(YoutubeSource.videoIdOf('dQw4w9WgXcQ'), 'dQw4w9WgXcQ');
    });

    test('refuses things that only look like an id', () {
      expect(YoutubeSource.videoIdOf('https://example.com'), isNull);
      expect(YoutubeSource.videoIdOf('short'), isNull);
    });

    /// Typed by hand off whatever a VPN client's settings screen showed, so
    /// the shapes people actually paste all have to mean the same thing — and
    /// something unusable has to read as unusable rather than being silently
    /// ignored, which is the difference between "my proxy is wrong" and "this
    /// feature does nothing".
    group('reading a proxy the user typed', () {
      test('accepts the shapes a proxy is quoted in', () {
        for (final input in ['127.0.0.1:8080', 'http://127.0.0.1:8080', '  127.0.0.1:8080  ']) {
          final parsed = ProxyConfig.parse(input);
          expect(parsed, isNotNull, reason: input);
          expect(parsed!.host, '127.0.0.1', reason: input);
          expect(parsed.port, 8080, reason: input);
          expect(parsed.hasCredentials, isFalse, reason: input);
        }
      });

      test('carries credentials when they are given', () {
        final parsed = ProxyConfig.parse('http://me:s3cret@proxy.example:3128');
        expect(parsed!.host, 'proxy.example');
        expect(parsed.port, 3128);
        expect(parsed.username, 'me');
        expect(parsed.password, 's3cret');
        // The password must not turn up on the settings screen.
        expect(parsed.describe(), 'me@proxy.example:3128');
        expect(parsed.describe(), isNot(contains('s3cret')));
      });

      test('nothing typed is not a proxy', () {
        expect(ProxyConfig.parse(null), isNull);
        expect(ProxyConfig.parse(''), isNull);
        expect(ProxyConfig.parse('   '), isNull);
      });

      test('a host with no port is refused rather than guessed at', () {
        // Guessing 80 here would send every request somewhere the user never
        // named and report success.
        expect(ProxyConfig.parse('proxy.example'), isNull);
        expect(ProxyConfig.parse('http://proxy.example'), isNull);
      });

      // The point of the setting is that requests physically leave by a
      // different door. Parsing proves nothing about that, so this stands up a
      // proxy and checks the request actually arrives at it.
      test('a configured proxy is what the request goes through', () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));

        final seen = <String>[];
        server.listen((request) async {
          // A proxied plain-HTTP request arrives with the whole URL on the
          // request line rather than just its path.
          seen.add(request.requestedUri.toString());
          request.response
            ..statusCode = 200
            ..write('ok');
          await request.response.close();
        });

        final client = proxiedClient(
          ProxyConfig(host: server.address.address, port: server.port),
        );
        addTearDown(client.close);

        final response =
            await client.get(Uri.parse('http://example.com/watch?v=abc'));

        expect(response.statusCode, 200);
        expect(seen.single, 'http://example.com/watch?v=abc');
      });

      test('no proxy leaves the client on the ordinary path', () async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        var hits = 0;
        server.listen((request) async {
          hits++;
          request.response.statusCode = 200;
          await request.response.close();
        });

        final client = proxiedClient(null);
        addTearDown(client.close);
        await client.get(Uri.parse('http://${server.address.address}:${server.port}/'));

        // Reached directly, so the one hit is the request itself and nothing
        // was routed anywhere.
        expect(hits, 1);
      });
    });

    /// A stream URL that serves its opening bytes and refuses everything past
    /// them is YouTube saying this address has not proved itself, and no
    /// number of fresh URLs changes it. One that refuses the opening bytes too
    /// has simply expired, which a fresh URL does fix. Both arrive as HTTP
    /// 403, so the probe is the only thing standing between "here is what is
    /// wrong and what clears it" and three wasted round trips ending in
    /// "update XPlay".
    group('telling a capped stream URL apart from an expired one', () {
      final url = Uri.parse('https://rr1.googlevideo.com/videoplayback?itag=251');

      test('opening bytes served, so the URL is capped', () async {
        late String asked;
        final source = YoutubeSource(
          httpClient: MockClient((request) async {
            asked = request.headers['Range'] ?? '';
            return http.Response('', 206);
          }),
        );
        addTearDown(source.close);

        expect(await source.servesOnlyPreface(url), isTrue);
        // Small: the answer is the same at 64 KB as at a megabyte, and this
        // runs once per track of a failing queue.
        expect(asked, 'bytes=0-65535');
      });

      test('opening bytes refused, so the URL merely expired', () async {
        final source = YoutubeSource(
          httpClient: MockClient((_) async => http.Response('', 403)),
        );
        addTearDown(source.close);

        expect(await source.servesOnlyPreface(url), isFalse);
      });

      test('a probe that cannot be made blames nothing', () async {
        final source = YoutubeSource(
          httpClient: MockClient((_) async => throw const SocketException('down')),
        );
        addTearDown(source.close);

        expect(await source.servesOnlyPreface(url), isFalse);
      });
    });

    /// Which route a download takes decides how long it waits before its first
    /// byte. The ranged reader starts immediately; a playback session costs a
    /// browser page load and a muted capture first, and there is one page, so
    /// the whole queue takes those one at a time. The session is what reaches
    /// a video the address is being held to a megabyte on — and the resolve
    /// step has already asked which of those is true.
    group('choosing between the ranged reader and a playback session', () {
      const stream = StreamCandidate(
        url: 'https://rr1.googlevideo.com/videoplayback?itag=140',
        codec: AudioCodec.aac,
        bitrateKbps: 128,
        sizeBytes: 4 * 1024 * 1024,
        container: 'mp4',
        providerTag: '140',
      );

      test('a format measured whole is read directly, without probing twice',
          () async {
        var probes = 0;
        final source = YoutubeSource(
          httpClient: MockClient((_) async {
            probes++;
            return http.Response('', 206);
          }),
        );
        addTearDown(source.close);
        source.noteBudgetVerdict('abc', healthy: true);

        expect(await source.servesWholeFile('abc', stream), isTrue);
        expect(probes, 1, reason: 'the format the picker took was not the one '
            'the resolve probe asked about, so it is asked about here');

        expect(await source.servesWholeFile('abc', stream), isTrue);
        expect(probes, 1, reason: 'and the answer is remembered');
      });

      test('a format the budget refuses falls back to a session', () async {
        final source = YoutubeSource(
          httpClient: MockClient((_) async => http.Response('', 403)),
        );
        addTearDown(source.close);
        source.noteBudgetVerdict('abc', healthy: true);

        expect(await source.servesWholeFile('abc', stream), isFalse);
      });

      // The point of the verdict. A video already measured as capped is not
      // asked about again: the answer is known, and the round trip would be
      // spent learning it a second time on the one path that is already slow.
      test('a video measured capped is not probed again', () async {
        var requests = 0;
        final source = YoutubeSource(
          httpClient: MockClient((_) async {
            requests++;
            return http.Response('', 206);
          }),
        );
        addTearDown(source.close);
        source.noteBudgetVerdict('abc', healthy: false);

        expect(await source.servesWholeFile('abc', stream), isFalse);
        expect(requests, isZero);
      });

      // A transfer that was actually cut off outranks every probe, and this is
      // the loop that made a queue stop halfway through the same track three
      // times over.
      //
      // The budget is spent per video on *delivered* bytes, and the probe
      // delivers none: it asks for a range past the ceiling and cancels on the
      // status line. So while a video still has room, the probe is answered
      // 206 and the format is recorded whole — and the transfer that follows
      // spends the megabyte and is truncated. Nothing wrote that down, so the
      // retry consulted the same recording, skipped the session and stopped at
      // the same byte.
      test('a format a transfer was cut off on is never read directly again',
          () async {
        var probes = 0;
        final source = YoutubeSource(
          httpClient: MockClient((_) async {
            probes++;
            // The probe's view throughout: room left, nothing refused.
            return http.Response('', 206);
          }),
        );
        addTearDown(source.close);
        source.noteBudgetVerdict('abc', healthy: true);

        // Resolve time: the probe answers, the format is recorded whole, and
        // the download takes the ranged reader.
        expect(await source.servesWholeFile('abc', stream), isTrue);
        expect(probes, 1);

        // The transfer then stops at the ceiling.
        source.noteCapMeasured('abc');

        expect(
          await source.servesWholeFile('abc', stream),
          isFalse,
          reason: 'the recording that sent it down the direct route is what '
              'the transfer just disproved',
        );

        // And the half that actually held the loop together. The retry
        // re-resolves, and the resolve step probes again from scratch — so
        // forgetting the recording is not enough on its own, because the next
        // probe would answer 206 and put it straight back.
        expect(
          await source.underBudget('abc', const [stream]),
          isFalse,
          reason: 'a video a transfer was cut off on is capped, whatever a '
              'probe that delivers no bytes has to say about it',
        );
        expect(
          probes,
          1,
          reason: 'and it is not re-probed at all: the probe is the thing that '
              'was wrong',
        );
      });

      // The refusal is not a meter that has to fill up first. On a video this
      // address has been decided about it arrives on the first request, at any
      // size — so a video whose every format is smaller than the ceiling can
      // still be refused outright, and used to be waved through here without
      // a single request on the reasoning that it could never reach the limit.
      test('a video whose formats are all small is still probed', () async {
        const small = StreamCandidate(
          url: 'https://rr1.googlevideo.com/videoplayback?itag=139',
          codec: AudioCodec.aac,
          bitrateKbps: 50,
          // Well under the megabyte ceiling. Two videos in the queue this was
          // found on were 0.83 MB and 0.57 MB, and both were refused.
          sizeBytes: 600 * 1024,
          container: 'mp4',
          providerTag: '139',
        );
        var requests = 0;
        final source = YoutubeSource(
          httpClient: MockClient((_) async {
            requests++;
            return http.Response('', 403);
          }),
        );
        addTearDown(source.close);

        expect(
          await source.underBudget('abc', const [small]),
          isFalse,
          reason: 'it was refused, whatever its size says about the ceiling',
        );
        expect(requests, 1, reason: 'which can only be known by asking');
      });

      // The third state, and it is not the same as "capped". Nothing was
      // learned — the probe could not reach YouTube at all — and a guess in
      // either direction costs more than the session does.
      test('a video nothing is known about takes the session', () async {
        var requests = 0;
        final source = YoutubeSource(
          httpClient: MockClient((_) async {
            requests++;
            return http.Response('', 206);
          }),
        );
        addTearDown(source.close);

        expect(await source.servesWholeFile('abc', stream), isFalse);
        expect(requests, isZero);
      });
    });

    // The failure this whole routing exists to notice, and the one it used to
    // miss. A playback session that is itself held to the budget reports a
    // stall, and a stall says nothing about which route to take next — so the
    // retry took the identical one, stopped on the identical byte, and did it
    // again. Measured on a real session: 188 stops across fourteen videos in
    // forty minutes, each video stopping on the same byte every time.
    group('a playback session that is capped as well', () {
      /// A UMP part header. The long form matters here: a fixture that has to
      /// deliver most of a megabyte in one part cannot be written with the
      /// two-byte form, which tops out at 16 KB — and a "budget" fixture that
      /// quietly stops at sixteen kilobytes proves nothing about a ceiling at
      /// a megabyte.
      void umpVarint(BytesBuilder out, int value) {
        if (value < 128) {
          out.addByte(value);
        } else if (value < 16384) {
          out.addByte(0x80 | (value & 0x3F));
          out.addByte(value >> 6);
        } else {
          out.addByte(0xF0);
          final b = ByteData(4)..setUint32(0, value, Endian.little);
          out.add(b.buffer.asUint8List());
        }
      }

      Uint8List ump(List<(int, List<int>)> parts) {
        final out = BytesBuilder();
        for (final (type, payload) in parts) {
          umpVarint(out, type);
          umpVarint(out, payload.length);
          out.add(payload);
        }
        return out.toBytes();
      }

      Uint8List mediaHeader({required int id, required int start}) =>
          (ProtoWriter()
                ..varint(1, id)
                ..varint(3, 251)
                ..varint(4, 111)
                ..varint(6, start)
                ..varint(8, 0)
                ..varint(10, 16000)
                ..message(
                    15,
                    ProtoWriter()
                      ..varint(1, start)
                      ..varint(2, 16000)
                      ..varint(3, 1000)))
              .toBytes();

      Uint8List formatInit() => (ProtoWriter()
            ..message(2, ProtoWriter()..varint(1, 251)..varint(2, 111))
            ..varint(3, 200000))
          .toBytes();

      const stream = StreamCandidate(
        url: 'https://rr1.googlevideo.com/videoplayback?itag=251',
        codec: AudioCodec.opus,
        bitrateKbps: 150,
        // Three megabytes, so a stop just under one is plainly the budget
        // rather than the end of the file.
        sizeBytes: 3 * 1024 * 1024,
        container: 'webm',
        providerTag: '251',
      );

      const ref = SourceRef(provider: 'youtube', id: 'vid1');

      /// A source whose browser hands over a session, and whose playback
      /// endpoint serves [servedBytes] and then answers with [tail].
      ///
      /// [minted] counts page loads, which is what a capped video must stop
      /// paying for.
      (YoutubeSource, List<int>) cappedSource({
        required int servedBytes,
        required List<(int, List<int>)> Function() tail,
      }) {
        final minted = <int>[0];
        var delivered = 0;

        final sessions = SabrSessionStore(
          mint: (_) async {
            minted[0]++;
            return SabrSession(
              playbackUrl: 'https://rr1.googlevideo.com/videoplayback?sabr=1',
              ustreamerConfig: Uint8List.fromList(const [1]),
              streamerContext: Uint8List.fromList(const [2]),
            );
          },
        );

        final source = YoutubeSource(
          sabrSessions: sessions,
          httpClient: MockClient((request) async {
            if (delivered < servedBytes) {
              final chunk = servedBytes - delivered;
              final body = ump([
                (42, formatInit()),
                (20, mediaHeader(id: 0, start: delivered)),
                (21, [0, ...List<int>.filled(chunk, 7)]),
              ]);
              delivered = servedBytes;
              return http.Response.bytes(body, 200);
            }
            return http.Response.bytes(ump(tail()), 200);
          }),
        );
        return (source, minted);
      }

      Future<Object?> failureFrom(
        YoutubeSource source, {
        StreamCandidate candidate = stream,
      }) async {
        try {
          await source.download(ref, candidate).drain<void>();
          return null;
        } on Object catch (error) {
          return error;
        }
      }

      /// The same format, declared as a larger file.
      StreamCandidate sized(int bytes) => StreamCandidate(
            url: stream.url,
            codec: stream.codec,
            bitrateKbps: stream.bitrateKbps,
            sizeBytes: bytes,
            container: stream.container,
            providerTag: stream.providerTag,
          );

      test('a stop near the ceiling is recorded as the budget, not a stall',
          () async {
        // Answers that carry no media at all, which is how the budget arrives
        // when the server says nothing about why.
        final (source, minted) = cappedSource(
          servedBytes: 950107,
          tail: () => [(42, formatInit())],
        );
        addTearDown(source.close);

        final failure = await failureFrom(source);
        expect(failure, isA<NetworkFailure>());
        expect((failure! as XPlayFailure).isRetryable, isTrue,
            reason: 'the queue has to come back and take the other route');
        expect(
          (failure as XPlayFailure).cause.toString(),
          contains('950107'),
          reason: 'the fixture really did deliver most of a megabyte before '
              'stopping, which is the condition being recognised',
        );
        expect(
          source.sessionCapped('vid1'),
          isTrue,
          reason: 'the session route is what was just disproved',
        );
        expect(
          await source.servesWholeFile('vid1', stream),
          isFalse,
          reason: 'and the direct route is marked too, so the next resolve '
              'offers the playlist instead of the adaptive formats',
        );

        // The point of all of it: the second attempt is a different attempt.
        final before = minted[0];
        await failureFrom(source);
        expect(minted[0], before,
            reason: 'no second page load for a video whose session is spent');
      });

      // And the lower half. A walk that gives up early has not spent a
      // budget; it has dropped a connection, and taking the session away for
      // it would cost the video the one route that works.
      test('a stall well short of the ceiling is still just a stall', () async {
        final (source, minted) = cappedSource(
          servedBytes: 200 * 1024,
          tail: () => [(42, formatInit())],
        );
        addTearDown(source.close);

        expect(await failureFrom(source), isA<NetworkFailure>());
        expect(source.sessionCapped('vid1'), isFalse);
        expect(minted[0], 1);
      });

      // The other half of the rule, and what keeps it from swallowing every
      // dropped connection. A transfer that stops five megabytes in is a
      // stall: the budget was cleared long ago, the session is fine, and
      // striking it off would take away the route that was working.
      test('a stall far past the ceiling is still just a stall', () async {
        final (source, minted) = cappedSource(
          servedBytes: 5 * 1024 * 1024,
          tail: () => [(42, formatInit())],
        );
        addTearDown(source.close);

        expect(
          await failureFrom(source, candidate: sized(9 * 1024 * 1024)),
          isA<NetworkFailure>(),
        );
        expect(
          source.sessionCapped('vid1'),
          isFalse,
          reason: 'nothing here says the session is the problem',
        );
        expect(minted[0], 1);
      });

      test('an attestation refusal is believed the first time it is said',
          () async {
        var requests = 0;
        final sessions = SabrSessionStore(
          mint: (_) async => SabrSession(
            playbackUrl: 'https://rr1.googlevideo.com/videoplayback?sabr=1',
            ustreamerConfig: Uint8List.fromList(const [1]),
            streamerContext: Uint8List.fromList(const [2]),
          ),
        );
        final source = YoutubeSource(
          sabrSessions: sessions,
          httpClient: MockClient((_) async {
            requests++;
            if (requests == 1) {
              return http.Response.bytes(
                ump([
                  (42, formatInit()),
                  (20, mediaHeader(id: 0, start: 0)),
                  (21, [0, ...List<int>.filled(64, 7)]),
                ]),
                200,
              );
            }
            return http.Response.bytes(
              ump([(58, (ProtoWriter()..varint(1, 3)).toBytes())]),
              200,
            );
          }),
        );
        addTearDown(source.close);

        expect(await failureFrom(source), isA<NetworkFailure>());
        expect(source.sessionCapped('vid1'), isTrue);
        // Eight stalls plus the opening answer is what this used to cost.
        expect(requests, lessThan(4),
            reason: 'the server stated the reason; asking again cannot '
                'change it');
      });
    });

    group('telling a bot check apart from a real fault', () {
      // Google answers a client it has decided is a bot with a redirect to its
      // abuse-exemption page, which redirects again, and the HTTP client gives
      // up. Reported as an unexpected error that reads as an XPlay bug — and
      // an unexpected failure is not retried, so the download died on the spot
      // rather than backing off and succeeding a minute later.
      test('the redirect loop off the abuse page is rate limiting', () {
        expect(
          YoutubeSource.looksRateLimited(
            'Redirect limit exceeded, uri=https://www.youtube.com/results'
            '?search_query=DARTUL+SIRIUS&sp=EgIQAQ%253D%253D'
            '&google_abuse=GOOGLE_ABUSE_EXEMPTION%3DID%3D2b6adfef0c070ad6',
          ),
          isTrue,
        );
      });

      test('the sorry page and an explicit 429 count too', () {
        expect(
          YoutubeSource.looksRateLimited(
            'unexpected redirect to https://www.google.com/sorry/index',
          ),
          isTrue,
        );
        expect(
          YoutubeSource.looksRateLimited('429 Too Many Requests'),
          isTrue,
        );
      });

      test('an ordinary transport error is not', () {
        expect(
          YoutubeSource.looksRateLimited('Connection closed before full header'),
          isFalse,
        );
      });
    });

    /// The id in the message is what names the video in the error the user
    /// reads. An unanchored eleven-character match takes the head of the class
    /// name the exception prints first, so every one of these errors reached
    /// the user as `"VideoUnavai" is no longer available at its source.`
    group('naming the video an extractor error was about', () {
      test('takes the quoted id, not the head of the class name', () {
        expect(
          YoutubeSource.titleOf(
            "VideoUnavailableException: Video '81kxfF08bOA' is unavailable",
          ),
          '81kxfF08bOA',
        );
      });

      test('is not fooled by the unplayable exception either', () {
        expect(
          YoutubeSource.titleOf(
            "VideoUnplayableException: Video 'dQw4w9WgXcQ' is unplayable.",
          ),
          'dQw4w9WgXcQ',
        );
      });

      test('falls back to a bare id when nothing is quoted', () {
        expect(
          YoutubeSource.titleOf('could not resolve 81kxfF08bOA today'),
          '81kxfF08bOA',
        );
      });

      test('says something neutral when there is no id at all', () {
        expect(YoutubeSource.titleOf('Connection reset'), 'this video');
      });
    });
  });

  group('Spotify', () {
    test('recognises its own links and ignores others', () {
      final spotify = SpotifySource(clientId: null, clientSecret: null);
      addTearDown(spotify.close);

      expect(
        spotify.handles('https://open.spotify.com/track/4cOdK2wGLETKBW3PvgPW'),
        isTrue,
      );
      expect(spotify.handles('spotify:album:1ATL5GLyefJaxhQzSPVrLX'), isTrue);
      expect(spotify.handles('https://youtu.be/dQw4w9WgXcQ'), isFalse);
    });

    test('says what to do when no credentials are set up', () async {
      final spotify = SpotifySource(clientId: null, clientSecret: null);
      addTearDown(spotify.close);

      await expectLater(
        spotify.collection('https://open.spotify.com/playlist/abc123'),
        throwsA(
          isA<XPlayFailure>()
              .having((f) => f.code, 'code', 'import.credentials_missing')
              .having((f) => f.hint, 'hint', contains('Settings')),
        ),
      );
    });

    test('reads a playlist, following its pages', () async {
      var tokenCalls = 0;
      final spotify = SpotifySource(
        clientId: 'id',
        clientSecret: 'secret',
        http: _http('Spotify', (request) async {
          final path = request.url.path;
          if (path.contains('/api/token')) {
            tokenCalls++;
            return _json({'access_token': 'tok', 'expires_in': 3600});
          }
          if (path.endsWith('/tracks')) {
            final offset = request.url.queryParameters['offset'];
            if (offset == '0') {
              return _json({
                'items': [
                  {
                    'track': {
                      'id': 't1',
                      'name': 'One',
                      'duration_ms': 200000,
                      'artists': [
                        {'name': 'Artist A'},
                      ],
                      'album': {
                        'name': 'Album',
                        'release_date': '2019-05-01',
                      },
                    },
                  },
                  // A local file added to the playlist: no id, unmatchable.
                  {
                    'track': {
                      'name': 'Local file',
                      'duration_ms': 100,
                      'artists': <Object>[],
                    },
                  },
                ],
                'next': 'more',
              });
            }
            return _json({
              'items': [
                {
                  'track': {
                    'id': 't2',
                    'name': 'Two',
                    'duration_ms': 180000,
                    'artists': [
                      {'name': 'Artist B'},
                    ],
                  },
                },
              ],
            });
          }
          return _json({
            'name': 'My playlist',
            'owner': {'display_name': 'Someone'},
            'images': [
              {'url': 'https://img/1.jpg'},
            ],
          });
        }),
      );
      addTearDown(spotify.close);

      final collection = await spotify
          .collection('https://open.spotify.com/playlist/abc123');

      expect(collection.title, 'My playlist');
      expect(collection.author, 'Someone');
      expect(collection.tracks.map((t) => t.title), ['One', 'Two']);
      expect(collection.tracks.first.artist, 'Artist A');
      expect(collection.tracks.first.year, 2019);
      expect(collection.tracks.first.ref.provider, 'spotify');
      expect(tokenCalls, 1, reason: 'the token is reused across pages');
    });

    test('an empty or private playlist says which it is', () async {
      final spotify = SpotifySource(
        clientId: 'id',
        clientSecret: 'secret',
        http: _http('Spotify', (request) async {
          if (request.url.path.contains('/api/token')) {
            return _json({'access_token': 'tok', 'expires_in': 3600});
          }
          if (request.url.path.endsWith('/tracks')) {
            return _json({'items': <Object>[]});
          }
          return _json({'name': 'Hidden'});
        }),
      );
      addTearDown(spotify.close);

      await expectLater(
        spotify.collection('https://open.spotify.com/playlist/abc123'),
        throwsA(
          isA<XPlayFailure>()
              .having((f) => f.code, 'code', 'import.private_playlist'),
        ),
      );
    });

    test('credentials the server rejects are reported as such', () async {
      final spotify = SpotifySource(
        clientId: 'id',
        clientSecret: 'wrong',
        http: _http('Spotify', (request) async {
          if (request.url.path.contains('/api/token')) {
            return _json({'access_token': 'tok', 'expires_in': 3600});
          }
          return http.Response('nope', 401);
        }),
      );
      addTearDown(spotify.close);

      await expectLater(
        spotify.collection('https://open.spotify.com/playlist/abc123'),
        throwsA(
          isA<XPlayFailure>()
              .having((f) => f.code, 'code', 'import.credentials_missing'),
        ),
      );
    });
  });

  group('Deezer metadata', () {
    Map<String, Object?> hit({
      String title = 'Around the World',
      String artist = 'Daft Punk',
      int duration = 429,
    }) =>
        {
          'title': title,
          'duration': duration,
          'release_date': '1997-01-17',
          'artist': {'name': artist},
          'album': {
            'id': 42,
            'title': 'Homework',
            'cover_xl': 'https://img/cover.jpg',
          },
        };

    test('finds artwork, album, year and genre for a real match', () async {
      final deezer = DeezerSource(
        http: _http('Deezer', (request) async {
          if (request.url.path.startsWith('/album/')) {
            return _json({
              'genres': {
                'data': [
                  {'name': 'Electro'},
                ],
              },
            });
          }
          return _json({
            'data': [hit()],
          });
        }),
      );
      addTearDown(deezer.close);

      final metadata = await deezer.lookup(
        title: 'Around the World',
        artist: 'Daft Punk',
        duration: const Duration(seconds: 429),
      );

      expect(metadata, isNotNull);
      expect(metadata!.album, 'Homework');
      expect(metadata.artworkUrl, 'https://img/cover.jpg');
      expect(metadata.year, 1997);
      expect(metadata.genres, {'Electro'});
    });

    test('refuses a same-titled song by somebody else', () async {
      // The real report: "Murder In My Mind" by Kordhell came back wearing the
      // album art of an 8-bit cover of the same name. An exact title and a
      // length within three seconds used to clear the bar on their own, so
      // whichever cover, karaoke or chiptune rendition Deezer listed first won.
      final deezer = DeezerSource(
        http: _http('Deezer', (request) async => _json({
              'data': [
                hit(
                  title: 'Murder In My Mind',
                  artist: '8 Bit Arcade',
                  duration: 178,
                ),
              ],
            })),
      );
      addTearDown(deezer.close);

      expect(
        await deezer.lookup(
          title: 'Murder In My Mind',
          artist: 'Kordhell',
          duration: const Duration(seconds: 178),
        ),
        isNull,
        reason: 'a matching title is not proof it is the same recording',
      );
    });

    test('accepts a partial artist match, which is the common case', () async {
      final deezer = DeezerSource(
        http: _http('Deezer', (request) async {
          if (request.url.path.startsWith('/album/')) {
            return _json(<String, Object?>{});
          }
          return _json({
            'data': [
              hit(
                title: 'Murder In My Mind',
                artist: 'Kordhell & Someone',
                duration: 178,
              ),
            ],
          });
        }),
      );
      addTearDown(deezer.close);

      final metadata = await deezer.lookup(
        title: 'Murder In My Mind',
        artist: 'Kordhell',
        duration: const Duration(seconds: 178),
      );
      expect(metadata?.artworkUrl, 'https://img/cover.jpg');
    });

    test('refuses a result that is not really the same song', () async {
      final deezer = DeezerSource(
        http: _http('Deezer', (request) async => _json({
              'data': [
                hit(title: 'Something Else', artist: 'Nobody', duration: 90),
              ],
            })),
      );
      addTearDown(deezer.close);

      expect(
        await deezer.lookup(
          title: 'Around the World',
          artist: 'Daft Punk',
          duration: const Duration(seconds: 429),
        ),
        isNull,
        reason: 'the wrong cover art is worse than none',
      );
    });

    test('falls back to a looser search when the strict one misses', () async {
      var strictCalls = 0;
      final deezer = DeezerSource(
        http: _http('Deezer', (request) async {
          final query = request.url.queryParameters['q'] ?? '';
          if (query.startsWith('artist:')) {
            strictCalls++;
            return _json({'data': <Object>[]});
          }
          return _json({
            'data': [hit()],
          });
        }),
      );
      addTearDown(deezer.close);

      final metadata = await deezer.lookup(
        title: 'Around the World',
        artist: 'Daft Punk',
        duration: const Duration(seconds: 429),
      );

      expect(strictCalls, 1);
      expect(metadata?.album, 'Homework');
    });

    test('finds a cover for a title that kept its upload qualifiers',
        () async {
      // Same root cause as the lyrics case: Deezer answers
      // {"data":[],"total":0} to both its strict and its loose query for a
      // title with a leftover bracket, so the track kept the placeholder note.
      final asked = <String>[];
      final deezer = DeezerSource(
        http: _http('Deezer', (request) async {
          if (request.url.path.startsWith('/album/')) {
            return _json({'genres': {'data': <Object>[]}});
          }
          final query = request.url.queryParameters['q'] ?? '';
          asked.add(query);
          if (query.contains('[')) return _json({'data': <Object>[]});
          return _json({'data': [hit()]});
        }),
      );
      addTearDown(deezer.close);

      final metadata = await deezer.lookup(
        title: 'Around the World [4K Remaster]',
        artist: 'Daft PunkVEVO',
        duration: const Duration(seconds: 429),
      );

      expect(metadata?.artworkUrl, 'https://img/cover.jpg');
      expect(asked.first, startsWith('artist:'));
      expect(asked.length, greaterThan(1));
    });

    test('a service failure never breaks the caller', () async {
      final deezer = DeezerSource(
        http: _http('Deezer', (request) async => http.Response('boom', 500)),
      );
      addTearDown(deezer.close);

      expect(
        await deezer.lookup(title: 'Anything', artist: 'Anyone'),
        isNull,
        reason: 'metadata is optional and must not fail an import',
      );
    });
  });

  group('LRCLIB lyrics', () {
    test('prefers the exact match, synced', () async {
      final lrclib = LrclibSource(
        http: _http('LRCLIB', (request) async => _json({
              'syncedLyrics': '[00:12.00]First line\n[00:15.50]Second line',
              'plainLyrics': 'First line\nSecond line',
            })),
      );
      addTearDown(lrclib.close);

      final lyrics = await lrclib.find(
        trackId: 'track-1',
        title: 'Nightcall',
        artist: 'Kavinsky',
        duration: const Duration(minutes: 4, seconds: 18),
      );

      expect(lyrics, isNotNull);
      expect(lyrics!.isSynced, isTrue);
      expect(lyrics.trackId, 'track-1');
      expect(lyrics.lines.first.at, const Duration(seconds: 12));
      expect(lyrics.lines.last.text, 'Second line');
    });

    test('falls back to search when the exact lookup misses', () async {
      final lrclib = LrclibSource(
        http: _http('LRCLIB', (request) async {
          if (request.url.path == '/api/get') {
            return http.Response('not found', 404);
          }
          return _json([
            {
              'duration': 258,
              'plainLyrics': 'Only plain text here',
            },
          ]);
        }),
      );
      addTearDown(lrclib.close);

      final lyrics = await lrclib.find(
        trackId: 'track-1',
        title: 'Nightcall',
        artist: 'Kavinsky',
        duration: const Duration(minutes: 4, seconds: 18),
      );

      expect(lyrics?.plainText, 'Only plain text here');
      expect(lyrics?.isSynced, isFalse);
    });

    test('rejects a hit whose length is nowhere near the track', () async {
      final lrclib = LrclibSource(
        http: _http('LRCLIB', (request) async {
          if (request.url.path == '/api/get') {
            return http.Response('not found', 404);
          }
          return _json([
            {'duration': 600, 'plainLyrics': 'Wrong song entirely'},
          ]);
        }),
      );
      addTearDown(lrclib.close);

      expect(
        await lrclib.find(
          trackId: 'track-1',
          title: 'Nightcall',
          artist: 'Kavinsky',
          duration: const Duration(minutes: 4, seconds: 18),
        ),
        isNull,
      );
    });

    test('finds the lyrics for a title that kept its upload qualifiers',
        () async {
      // The bug this covers, in full: YouTube's own upload of the rickroll is
      // titled "... (Official Video) [4K Remaster]". The import strips the
      // first bracket and not the second, and LRCLIB answers 404 to the exact
      // lookup and [] to the search for anything carrying it — so the app
      // reported "no lyrics found" for one of the best-known songs there is.
      final asked = <String>[];
      final lrclib = LrclibSource(
        http: _http('LRCLIB', (request) async {
          final track = request.url.queryParameters['track_name'] ??
              request.url.queryParameters['q'] ??
              '';
          asked.add(track);
          if (track.contains('[')) {
            return request.url.path == '/api/get'
                ? http.Response('not found', 404)
                : _json(<Object>[]);
          }
          return _json({
            'syncedLyrics': "[00:18.00]We're no strangers to love",
            'plainLyrics': "We're no strangers to love",
          });
        }),
      );
      addTearDown(lrclib.close);

      final lyrics = await lrclib.find(
        trackId: 'track-1',
        title: 'Never Gonna Give You Up [4K Remaster]',
        artist: 'RickAstleyVEVO',
        duration: const Duration(seconds: 213),
      );

      expect(lyrics, isNotNull);
      expect(lyrics!.isSynced, isTrue);
      expect(
        asked.first,
        'Never Gonna Give You Up [4K Remaster]',
        reason: 'the faithful query is still tried first',
      );
      expect(
        asked.any((query) => query == 'Never Gonna Give You Up'),
        isTrue,
        reason: 'and the stripped one is tried when it misses',
      );
    });

    test('an exact hit costs exactly one request', () async {
      var requests = 0;
      final lrclib = LrclibSource(
        http: _http('LRCLIB', (request) async {
          requests++;
          return _json({'plainLyrics': 'Words'});
        }),
      );
      addTearDown(lrclib.close);

      await lrclib.find(
        trackId: 'track-1',
        title: 'Nightcall',
        artist: 'Kavinsky',
        duration: const Duration(minutes: 4, seconds: 18),
      );

      expect(requests, 1, reason: 'the fallbacks are only for a miss');
    });

    test('a free-text search picks the hit whose names agree', () async {
      final lrclib = LrclibSource(
        http: _http('LRCLIB', (request) async {
          if (request.url.path == '/api/get') {
            return http.Response('not found', 404);
          }
          // A `q` search returns several songs of similar length. Only the
          // names separate them.
          if (request.url.queryParameters.containsKey('q')) {
            return _json([
              {
                'trackName': 'Something Else',
                'artistName': 'Nobody',
                'duration': 258,
                'plainLyrics': 'Wrong words',
              },
              {
                'trackName': 'Nightcall',
                'artistName': 'Kavinsky',
                'duration': 258,
                'plainLyrics': 'Right words',
              },
            ]);
          }
          return _json(<Object>[]);
        }),
      );
      addTearDown(lrclib.close);

      final lyrics = await lrclib.find(
        trackId: 'track-1',
        title: 'Nightcall',
        artist: 'Kavinsky',
        duration: const Duration(minutes: 4, seconds: 18),
      );

      expect(lyrics?.plainText, 'Right words');
    });

    test('an instrumental has no lyrics to show', () async {
      final lrclib = LrclibSource(
        http: _http('LRCLIB', (request) async {
          if (request.url.path == '/api/get') {
            return _json({'instrumental': true});
          }
          return _json(<Object>[]);
        }),
      );
      addTearDown(lrclib.close);

      expect(
        await lrclib.find(
          trackId: 'track-1',
          title: 'Some Instrumental',
          artist: 'Someone',
          duration: const Duration(minutes: 3),
        ),
        isNull,
      );
    });
  });

  group('the shared JSON client', () {
    test('treats 404 as "nothing found", not as an error', () async {
      final client = _http('Test', (request) async => http.Response('', 404));
      addTearDown(client.close);

      expect(await client.getObject(Uri.https('x', '/')), isNull);
      expect(await client.getArray(Uri.https('x', '/')), isEmpty);
    });

    test('turns a rate limit into a failure that says to wait', () async {
      final client = _http(
        'Deezer',
        (request) async => http.Response('', 429, headers: {'retry-after': '30'}),
      );
      addTearDown(client.close);

      await expectLater(
        client.getObject(Uri.https('x', '/')),
        throwsA(
          isA<RateLimitFailure>()
              .having((f) => f.retryAfter, 'retryAfter',
                  const Duration(seconds: 30))
              .having((f) => f.message, 'message', contains('Deezer'))
              .having((f) => f.isRetryable, 'isRetryable', isTrue),
        ),
      );
    });

    test('names the service in a server error', () async {
      final client = _http('LRCLIB', (request) async => http.Response('', 503));
      addTearDown(client.close);

      await expectLater(
        client.getObject(Uri.https('x', '/')),
        throwsA(
          isA<XPlayFailure>()
              .having((f) => f.message, 'message', contains('LRCLIB'))
              .having((f) => f.hint, 'hint', contains('their side')),
        ),
      );
    });

    test('a login page instead of JSON is reported as a broken source',
        () async {
      final client = _http(
        'Deezer',
        (request) async => http.Response('<html>captive portal</html>', 200),
      );
      addTearDown(client.close);

      await expectLater(
        client.getObject(Uri.https('x', '/')),
        throwsA(
          isA<XPlayFailure>()
              .having((f) => f.code, 'code', 'source.extractor_broken'),
        ),
      );
    });

    test('identifies itself politely', () async {
      String? sentAgent;
      final client = _http('Test', (request) async {
        sentAgent = request.headers['User-Agent'];
        return _json(<String, Object?>{});
      });
      addTearDown(client.close);

      await client.getObject(Uri.https('x', '/'));
      expect(sentAgent, JsonHttp.userAgent);
    });
  });
}
