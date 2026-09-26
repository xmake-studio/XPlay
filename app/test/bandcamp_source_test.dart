import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:xplay/sources/audio_fetch.dart';
import 'package:xplay/sources/bandcamp_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// The Bandcamp adapter, driven with canned pages.
///
/// Bandcamp has no API for any of this, so the shapes here are the page's own:
/// player data carried as HTML-escaped JSON in a `data-tralbum` attribute,
/// the album a track belongs to in the structured data search engines read,
/// and a discography whose later releases only exist in another attribute
/// until someone scrolls.
void main() {
  String escape(String text) =>
      text.replaceAll('&', '&amp;').replaceAll('"', '&quot;');

  String page(Map<String, Object?> tralbum, {Map<String, Object?>? ld}) =>
      '''
<!DOCTYPE html>
<html><head>
${ld == null ? '' : '<script type="application/ld+json">${jsonEncode(ld)}</script>'}
</head><body>
<script type="text/javascript" src="https://s4.bcbits.com/bundle/tralbum.js"
  data-tralbum="${escape(jsonEncode(tralbum))}" data-cart="{}"></script>
</body></html>''';

  Map<String, Object?> trackInfo(
    String title, {
    String? link,
    double duration = 258.4,
    String? artist,
    bool streamable = true,
    int id = 1,
  }) => {
    'id': id,
    'track_id': id,
    'title': title,
    'artist': artist,
    'duration': duration,
    'title_link': link,
    'track_num': id,
    'file': streamable
        ? {
            'mp3-128':
                'https://t4.bcbits.com/stream/abc/mp3-128/$id?p=0&ts=1&t=x&token=y',
          }
        : null,
  };

  final nightcall = page(
    {
      'item_type': 'track',
      'artist': 'Kavinsky',
      'art_id': 2929683071,
      'url': 'https://kavinsky.bandcamp.com/track/nightcall',
      'current': {
        'title': 'Nightcall',
        'release_date': '01 Jan 2010 00:00:00 GMT',
      },
      'trackinfo': [trackInfo('Nightcall (feat. Lovefoxxx)')],
    },
    ld: {
      '@type': 'MusicRecording',
      'name': 'Nightcall',
      'inAlbum': {'@type': 'MusicAlbum', 'name': 'OutRun'},
    },
  );

  final outrun = page({
    'item_type': 'album',
    'artist': 'Kavinsky',
    'art_id': 111,
    'url': 'https://kavinsky.bandcamp.com/album/outrun',
    'current': {'title': 'OutRun', 'release_date': '22 Feb 2013 00:00:00 GMT'},
    'trackinfo': [
      trackInfo('Prelude', link: '/track/prelude', id: 1, duration: 61),
      trackInfo('Intro - Reprise', link: '/track/intro-reprise', id: 2),
      trackInfo('Hidden', link: '/track/hidden', id: 3, streamable: false),
    ],
  });

  final compilation = page({
    'item_type': 'album',
    'artist': 'Various Artists',
    'current': {'title': 'Label Sampler'},
    'trackinfo': [
      trackInfo(
        'Perturbator - Humans Are Such Easy Prey',
        link: '/track/humans',
        id: 1,
      ),
      trackInfo('Tokyo Rose', link: '/track/tokyo', id: 2, artist: 'Gunship'),
    ],
  });

  http.Client canned(
    Map<String, String> pages, {
    List<http.Request>? seen,
    Object? searchBody,
    int Function(Uri url)? audioStatus,
  }) => MockClient((request) async {
    seen?.add(request);
    final url = request.url;
    if (url.host == 'bandcamp.com' &&
        url.path.contains('autocomplete_elastic')) {
      return http.Response(
        jsonEncode(
          searchBody ??
              {
                'auto': {'results': <Object?>[]},
              },
        ),
        200,
        headers: {'content-type': 'application/json'},
      );
    }
    if (url.host == 't4.bcbits.com') {
      final status = audioStatus?.call(url) ?? 200;
      return http.Response.bytes(
        status == 200 ? List<int>.filled(2048, 9) : const <int>[],
        status,
        headers: {'content-type': 'audio/mpeg'},
      );
    }
    final body = pages['${url.host}${url.path}'];
    if (body == null) return http.Response('not here', 404);
    return http.Response(body, 200, headers: {'content-type': 'text/html'});
  });

  group('recognising links', () {
    test('tracks, albums and artist pages', () {
      expect(
        BandcampSource.parseLink(
          'https://kavinsky.bandcamp.com/track/nightcall',
        )?.kind,
        BandcampLinkKind.track,
      );
      final album = BandcampSource.parseLink(
        'kavinsky.bandcamp.com/album/outrun?from=search',
      );
      expect(album?.kind, BandcampLinkKind.album);
      expect(album?.path, '/album/outrun');
      for (final artist in [
        'https://kavinsky.bandcamp.com',
        'https://kavinsky.bandcamp.com/',
        'https://kavinsky.bandcamp.com/music',
      ]) {
        expect(
          BandcampSource.parseLink(artist)?.kind,
          BandcampLinkKind.artist,
          reason: artist,
        );
      }
    });

    test('the site itself is not an artist', () {
      expect(
        BandcampSource.parseLink('https://bandcamp.com/search?q=x'),
        isNull,
      );
      expect(
        BandcampSource.parseLink('https://daily.bandcamp.com/lists'),
        isNull,
      );
      expect(BandcampSource.parseLink('https://example.com/track/x'), isNull);
      expect(
        BandcampSource.parseLink('https://kavinsky.bandcamp.com/merch'),
        isNull,
      );
    });
  });

  group('searching', () {
    test(
      'asks the autocomplete endpoint for tracks and keeps only tracks',
      () async {
        final seen = <http.Request>[];
        final source = BandcampSource(
          httpClient: canned(
            const {},
            seen: seen,
            searchBody: {
              'auto': {
                'results': [
                  {
                    'type': 't',
                    'id': 1,
                    'name': 'Nightcall',
                    'band_name': 'Kavinsky',
                    'album_name': 'OutRun',
                    'item_url_path':
                        'https://kavinsky.bandcamp.com/track/nightcall',
                    'img': 'https://f4.bcbits.com/img/a2929683071_3.jpg',
                  },
                  {
                    'type': 'a',
                    'id': 2,
                    'name': 'OutRun',
                    'band_name': 'Kavinsky',
                    'item_url_path':
                        'https://kavinsky.bandcamp.com/album/outrun',
                  },
                ],
              },
            },
          ),
        );
        addTearDown(source.close);

        final results = await source.search('kavinsky nightcall');

        final sent = jsonDecode(seen.single.body) as Map;
        expect(sent['search_text'], 'kavinsky nightcall');
        expect(sent['search_filter'], 't');

        final hit = results.single;
        expect(hit.title, 'Nightcall');
        expect(hit.artist, 'Kavinsky');
        expect(hit.album, 'OutRun');
        expect(hit.ref.provider, 'bandcamp');
        expect(hit.ref.id, 'kavinsky.bandcamp.com/track/nightcall');
        expect(hit.ref.url, 'https://kavinsky.bandcamp.com/track/nightcall');
        expect(
          hit.artworkUrl,
          'https://f4.bcbits.com/img/a2929683071_10.jpg',
          reason: 'the thumbnail search hands out, at a size worth keeping',
        );
        expect(
          hit.duration,
          Duration.zero,
          reason: 'search does not report one, and zero reads as unknown',
        );
      },
    );
  });

  group('reading a track page', () {
    test('title, album, year, cover and the featured name', () async {
      final source = BandcampSource(
        httpClient: canned({
          'kavinsky.bandcamp.com/track/nightcall': nightcall,
        }),
      );
      addTearDown(source.close);

      final track = await source.details(
        const SourceRef(
          provider: 'bandcamp',
          id: 'kavinsky.bandcamp.com/track/nightcall',
        ),
      );

      expect(track.title, 'Nightcall');
      expect(track.artist, 'Kavinsky');
      expect(track.featuring, ['Lovefoxxx']);
      expect(track.album, 'OutRun', reason: 'from the structured data');
      expect(track.year, 2010);
      expect(track.duration.inMilliseconds, 258400);
      expect(track.artworkUrl, 'https://f4.bcbits.com/img/a2929683071_10.jpg');
    });

    test('offers the page\'s own MP3, sized from its length', () async {
      final source = BandcampSource(
        httpClient: canned({
          'kavinsky.bandcamp.com/track/nightcall': nightcall,
        }),
      );
      addTearDown(source.close);

      final streams = await source.resolveStreams(
        const SourceRef(
          provider: 'bandcamp',
          id: 'kavinsky.bandcamp.com/track/nightcall',
        ),
      );

      final stream = streams.single;
      expect(stream.codec, AudioCodec.mp3);
      expect(stream.bitrateKbps, 128);
      expect(stream.container, 'mp3');
      expect(stream.isSizeExact, isFalse);
      expect(stream.sizeBytes, 258 * 16000);
      expect(
        stream.url,
        contains('&ts=1&t=x&token=y'),
        reason: 'the escaped ampersands are undone',
      );
    });

    test('a track with no stream sends the queue elsewhere', () async {
      final source = BandcampSource(
        httpClient: canned({
          'kavinsky.bandcamp.com/album/outrun': outrun,
          'kavinsky.bandcamp.com/track/hidden': page({
            'item_type': 'track',
            'artist': 'Kavinsky',
            'current': {'title': 'Hidden'},
            'url': 'https://kavinsky.bandcamp.com/track/hidden',
            'trackinfo': [trackInfo('Hidden', streamable: false)],
          }),
        }),
      );
      addTearDown(source.close);

      await expectLater(
        source.resolveStreams(
          const SourceRef(
            provider: 'bandcamp',
            id: 'kavinsky.bandcamp.com/track/hidden',
          ),
        ),
        throwsA(
          isA<SourceFailure>().having(
            (f) => f.code,
            'code',
            'source.no_audio_stream',
          ),
        ),
      );
    });

    test('a page that no longer carries player data reads as a broken '
        'extractor, not a missing track', () async {
      final source = BandcampSource(
        httpClient: canned({
          'kavinsky.bandcamp.com/track/nightcall': '<html>redesigned</html>',
        }),
      );
      addTearDown(source.close);

      await expectLater(
        source.details(
          const SourceRef(
            provider: 'bandcamp',
            id: 'kavinsky.bandcamp.com/track/nightcall',
          ),
        ),
        throwsA(
          isA<SourceFailure>().having(
            (f) => f.code,
            'code',
            'source.extractor_broken',
          ),
        ),
      );
    });
  });

  group('telling "gone" from "not now"', () {
    const ref = SourceRef(
      provider: 'bandcamp',
      id: 'kavinsky.bandcamp.com/track/nightcall',
    );

    test('a page that is not there means the track is gone', () async {
      final source = BandcampSource(httpClient: canned(const {}));
      addTearDown(source.close);

      await expectLater(
        source.resolveStreams(ref),
        throwsA(
          isA<SourceFailure>().having(
            (f) => f.code,
            'code',
            'source.unavailable',
          ),
        ),
      );
    });

    test('a server error is a retryable fault, not a verdict', () async {
      final source = BandcampSource(
        httpClient: MockClient((_) async => http.Response('busy', 503)),
      );
      addTearDown(source.close);

      // Read as "unavailable", this would send the track to another source,
      // and have the audit report it deleted, over a moment's bad network.
      await expectLater(
        source.resolveStreams(ref),
        throwsA(
          isA<NetworkFailure>()
              .having((f) => f.code, 'code', 'network.server.503')
              .having((f) => f.isRetryable, 'isRetryable', isTrue),
        ),
      );
    });

    test('being asked to slow down says so', () async {
      final source = BandcampSource(
        httpClient: MockClient((_) async => http.Response('', 429)),
      );
      addTearDown(source.close);

      await expectLater(
        source.resolveStreams(ref),
        throwsA(
          isA<RateLimitFailure>().having(
            (f) => f.service,
            'service',
            'Bandcamp',
          ),
        ),
      );
    });
  });

  group('downloading', () {
    test('a lapsed stream link is read again from the page', () async {
      final seen = <http.Request>[];
      var refusals = 1;
      final source = BandcampSource(
        httpClient: canned(
          {'kavinsky.bandcamp.com/track/nightcall': nightcall},
          seen: seen,
          audioStatus: (_) => refusals-- > 0 ? 410 : 200,
        ),
      );
      addTearDown(source.close);

      const ref = SourceRef(
        provider: 'bandcamp',
        id: 'kavinsky.bandcamp.com/track/nightcall',
      );
      final stale = StreamCandidate(
        url: 'https://t4.bcbits.com/stream/old',
        codec: AudioCodec.mp3,
        bitrateKbps: 128,
        sizeBytes: 0,
        container: 'mp3',
        isSizeExact: false,
      );

      final bytes = await source
          .download(ref, stale)
          .fold<int>(0, (sum, chunk) => sum + chunk.length);

      expect(bytes, 2048);
      expect(
        seen.where((r) => r.url.host == 'kavinsky.bandcamp.com').length,
        1,
        reason: 'the page was read once, for a fresh link',
      );
    });
  });

  group('importing a link', () {
    test(
      'an album imports every track, in order, under its own links',
      () async {
        final source = BandcampSource(
          httpClient: canned({'kavinsky.bandcamp.com/album/outrun': outrun}),
        );
        addTearDown(source.close);

        final album = await source.collection(
          'https://kavinsky.bandcamp.com/album/outrun',
        );

        expect(album.title, 'OutRun');
        expect(album.author, 'Kavinsky');
        expect(album.origin, PlaylistOrigin.bandcamp);
        expect(
          album.tracks.map((t) => t.title),
          ['Prelude', 'Intro - Reprise', 'Hidden'],
          reason:
              'a dash in an artist\'s own title is part of the title, '
              'and an unstreamable track is still listed for the queue to '
              'find elsewhere',
        );
        expect(album.tracks.every((t) => t.artist == 'Kavinsky'), isTrue);
        expect(album.tracks.every((t) => t.album == 'OutRun'), isTrue);
        expect(
          album.tracks[1].ref.id,
          'kavinsky.bandcamp.com/track/intro-reprise',
        );
        expect(album.tracks.first.year, 2013);
      },
    );

    test(
      'a various-artists compilation reads the artist out of each title',
      () async {
        final source = BandcampSource(
          httpClient: canned({'label.bandcamp.com/album/sampler': compilation}),
        );
        addTearDown(source.close);

        final album = await source.collection(
          'https://label.bandcamp.com/album/sampler',
        );

        expect(album.tracks[0].artist, 'Perturbator');
        expect(album.tracks[0].title, 'Humans Are Such Easy Prey');
        expect(
          album.tracks[1].artist,
          'Gunship',
          reason: 'a stated per-track artist wins',
        );
        expect(album.tracks[1].title, 'Tokyo Rose');
      },
    );

    test('an artist page imports every release it lists, including the ones '
        'only rendered on scroll', () async {
      final clientItems = escape(
        jsonEncode([
          {'page_url': '/album/later', 'title': 'Later'},
          {'page_url': '/album/outrun', 'title': 'OutRun'},
        ]),
      );
      final grid =
          '''
<ol id="music-grid" data-client-items="$clientItems">
  <li><a href="/album/outrun?from=grid">OutRun</a></li>
  <li><a href="/track/nightcall">Nightcall</a></li>
</ol>''';
      final later = page({
        'item_type': 'album',
        'artist': 'Kavinsky',
        'current': {'title': 'Later'},
        'trackinfo': [trackInfo('Renegade', link: '/track/renegade')],
      });

      final source = BandcampSource(
        httpClient: canned({
          'kavinsky.bandcamp.com/music': grid,
          'kavinsky.bandcamp.com/album/outrun': outrun,
          'kavinsky.bandcamp.com/track/nightcall': nightcall,
          'kavinsky.bandcamp.com/album/later': later,
        }),
      );
      addTearDown(source.close);

      final all = await source.collection('https://kavinsky.bandcamp.com');

      expect(all.title, 'Kavinsky');
      expect(all.tracks.map((t) => t.title), [
        'Prelude',
        'Intro - Reprise',
        'Hidden',
        'Nightcall',
        'Renegade',
      ]);
    });

    test('an artist with a single release is that release', () async {
      final source = BandcampSource(
        httpClient: canned({'kavinsky.bandcamp.com/music': outrun}),
      );
      addTearDown(source.close);

      final all = await source.collection(
        'https://kavinsky.bandcamp.com/music',
      );
      expect(all.title, 'OutRun');
      expect(all.tracks, hasLength(3));
    });
  });

  group('reading escaped attributes', () {
    test('named and numeric entities', () {
      expect(
        unescapeHtml('&quot;a&quot; &amp; b &lt;c&gt; &#39;d&#x27; &#1046;'),
        '"a" & b <c> \'d\' Ж',
      );
      expect(unescapeHtml('no entities'), 'no entities');
      expect(unescapeHtml('&bogus; stays'), '&bogus; stays');
    });
  });
}
