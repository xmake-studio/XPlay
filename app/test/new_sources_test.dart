import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:xplay/sources/audius_source.dart';
import 'package:xplay/sources/bandcamp_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// Offline tests for the three sources added alongside SoundCloud.
///
/// Against captured shapes rather than the live services, which is what makes
/// them worth running on every commit: the live probes in `test/manual` prove
/// the services still answer, and these prove that what they answer is read
/// correctly — including the parts that only show up in real data, like a
/// Bandcamp title that repeats the artist.
void main() {
  group('Audius', () {
    test('reads a search result into a track the matcher can score', () async {
      final source = AudiusSource(
        httpClient: routedClient({
          'https://api.audius.co': jsonEncode({
            'data': ['https://node.example'],
          }),
          'https://node.example/v1/tracks/search': jsonEncode({
            'data': [
              {
                'id': 'abc123',
                'title': 'Weaver Beats - Ecco Phonk',
                'duration': 152,
                'permalink': '/weaver/ecco-phonk',
                'play_count': 4210,
                'release_date': '2024-03-01T00:00:00Z',
                'artwork': {'1000x1000': 'https://img/1000.jpg'},
                'user': {'name': 'Weaver Beats', 'handle': 'weaver'},
              },
            ],
          }),
        }),
      );
      addTearDown(source.close);

      final results = await source.search('ecco phonk');

      expect(results, hasLength(1));
      final track = results.single;
      expect(track.ref.provider, 'audius');
      expect(track.ref.id, 'abc123');
      expect(track.ref.url, 'https://audius.co/weaver/ecco-phonk');
      // The artist is in the title in the SoundCloud house style, so it is
      // taken out of it rather than repeated.
      expect(track.artist, 'Weaver Beats');
      expect(track.title, 'Ecco Phonk');
      expect(track.duration, const Duration(seconds: 152));
      expect(track.year, 2024);
    });

    test('drops a teaser too short to be the song', () async {
      final source = AudiusSource(
        httpClient: routedClient({
          'https://api.audius.co': jsonEncode({
            'data': ['https://node.example'],
          }),
          'https://node.example/v1/tracks/search': jsonEncode({
            'data': [
              {
                'id': 'short',
                'title': 'Preview',
                'duration': 20,
                'user': {'name': 'Someone'},
              },
            ],
          }),
        }),
      );
      addTearDown(source.close);

      expect(await source.search('preview'), isEmpty);
    });

    test('refuses a track whose stream the artist has withheld', () async {
      final source = AudiusSource(
        httpClient: routedClient({
          'https://api.audius.co': jsonEncode({
            'data': ['https://node.example'],
          }),
          'https://node.example/v1/tracks/gated': jsonEncode({
            'data': {
              'id': 'gated',
              'title': 'Not Yours Yet',
              'duration': 180,
              'is_streamable': false,
            },
          }),
        }),
      );
      addTearDown(source.close);

      await expectLater(
        source.resolveStreams(
          const SourceRef(provider: 'audius', id: 'gated'),
        ),
        throwsA(isA<SourceFailure>()),
      );
    });
  });

  group('Bandcamp', () {
    test('does not put the artist in the title twice', () async {
      // The real shape: the search states the band separately *and* the title
      // repeats it. Taking both gave "Lowercase Noises and Blurstem -
      // Lowercase Noises and Blurstem - Ochre", which is a title no other
      // catalogue would ever agree with.
      final source = BandcampSource(
        httpClient: routedClient({
          'https://bandcamp.com/api/bcsearch_public_api/1/autocomplete_elastic':
              jsonEncode({
            'auto': {
              'results': [
                {
                  'type': 't',
                  'id': 78244105,
                  'name': 'Lowercase Noises and Blurstem - Ochre',
                  'band_name': 'Lowercase Noises and Blurstem',
                  'album_name': 'Ambient Songs',
                  'img': 'https://f4.bcbits.com/img/x.jpg',
                  'item_url_path': 'https://lowercasenoises.bandcamp.com/'
                      'track/ochre',
                },
              ],
            },
          }),
        }),
      );
      addTearDown(source.close);

      final track = (await source.search('ochre')).single;
      expect(track.artist, 'Lowercase Noises and Blurstem');
      expect(track.title, 'Ochre');
      expect(track.album, 'Ambient Songs');
      expect(
        track.ref.url,
        'https://lowercasenoises.bandcamp.com/track/ochre',
        reason: 'the page URL is the only way back to the track',
      );
      expect(
        track.duration,
        Duration.zero,
        reason: 'a search result states no length, and none is invented',
      );
    });

    test('reads the length and the stream out of the page data', () async {
      final source = BandcampSource(
        httpClient: routedClient({
          'https://lowercasenoises.bandcamp.com/track/ochre': _trackPage,
        }),
      );
      addTearDown(source.close);

      const ref = SourceRef(
        provider: 'bandcamp',
        id: '78244105',
        url: 'https://lowercasenoises.bandcamp.com/track/ochre',
      );

      final details = await source.details(ref);
      expect(details.artist, 'Lowercase Noises');
      expect(details.title, 'Ochre');
      expect(details.duration, const Duration(milliseconds: 192500));

      final streams = await source.resolveStreams(ref);
      expect(streams, hasLength(1));
      expect(streams.single.codec, AudioCodec.mp3);
      expect(streams.single.bitrateKbps, 128);
      expect(
        streams.single.isSizeExact,
        isFalse,
        reason: 'the size is derived from the bitrate, and must say so',
      );
    });

    test('a track with no streamable file is refused, not half-read',
        () async {
      final source = BandcampSource(
        httpClient: routedClient({
          'https://x.bandcamp.com/track/gated': _pageWith(
            '{"artist":"X","trackinfo":[{"title":"Gated","duration":100,'
            '"file":null}]}',
          ),
        }),
      );
      addTearDown(source.close);

      await expectLater(
        source.resolveStreams(
          const SourceRef(
            provider: 'bandcamp',
            id: '1',
            url: 'https://x.bandcamp.com/track/gated',
          ),
        ),
        throwsA(isA<SourceFailure>()),
      );
    });

    test('a page with no player data on it is a broken extractor, not a miss',
        () async {
      final source = BandcampSource(
        httpClient: routedClient({
          'https://x.bandcamp.com/track/changed': '<html>redesigned</html>',
        }),
      );
      addTearDown(source.close);

      await expectLater(
        source.details(
          const SourceRef(
            provider: 'bandcamp',
            id: '1',
            url: 'https://x.bandcamp.com/track/changed',
          ),
        ),
        throwsA(
          isA<SourceFailure>().having(
            (failure) => failure.code,
            'code',
            'source.extractor_broken',
          ),
        ),
      );
    });
  });
}

/// A Bandcamp track page, cut down to the attribute this app reads.
final String _trackPage = _pageWith(
  '{"artist":"Lowercase Noises","current":{"title":"Ambient Songs"},'
  '"trackinfo":[{"title":"Lowercase Noises - Ochre","duration":192.5,'
  '"file":{"mp3-128":"https://t4.bcbits.com/stream/abc/mp3-128/78244105"}}]}',
);

/// Wraps [json] the way Bandcamp does: HTML-escaped inside an attribute.
String _pageWith(String json) {
  final escaped = json
      .replaceAll('&', '&amp;')
      .replaceAll('"', '&quot;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
  return '<html><body data-tralbum="$escaped">…</body></html>';
}

/// A client that answers from a table keyed by URL without the query string.
///
/// Deliberately tiny and local rather than a mocking package: every one of
/// these sources is a request-in, JSON-out adapter, and what a test needs to
/// say is "when asked this, answer that".
http.Client routedClient(Map<String, String> routes) =>
    _RoutedClient(routes);

class _RoutedClient extends http.BaseClient {
  _RoutedClient(this._routes);

  final Map<String, String> _routes;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    // Scheme, host and path only. `Uri.replace(query: '')` looks like the way
    // to drop a query string and is not: it leaves a trailing `?` on every URL
    // that never had one, so nothing ever matched.
    final url = request.url;
    final key = '${url.scheme}://${url.authority}${url.path}';
    final body = _routes[key];
    if (body == null) {
      return http.StreamedResponse(
        const Stream<List<int>>.empty(),
        404,
        request: request,
      );
    }
    final bytes = utf8.encode(body);
    return http.StreamedResponse(
      Stream<List<int>>.value(bytes),
      200,
      contentLength: bytes.length,
      request: request,
    );
  }
}
