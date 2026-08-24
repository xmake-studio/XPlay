import 'dart:convert';
import 'dart:io';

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
