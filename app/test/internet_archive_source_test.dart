import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:xplay/sources/internet_archive_source.dart';
import 'package:xplay_core/xplay_core.dart';

/// The Internet Archive adapter, driven with canned item listings.
///
/// An item's listing is where everything interesting happens: one song is an
/// original file plus the copies derived from it, lent-only files sit beside
/// public ones, `length` comes as seconds or as a clock, and the track order
/// lives in a tag that is not always there.
void main() {
  Map<String, Object?> file(
    String name,
    String format, {
    String source = 'original',
    String? original,
    int size = 1000,
    String? title,
    String? length,
    String? track,
    String? artist,
    bool private = false,
  }) => {
    'name': name,
    'format': format,
    'source': source,
    'original': ?original,
    'size': '$size',
    'title': ?title,
    'length': ?length,
    'track': ?track,
    'artist': ?artist,
    if (private) 'private': 'true',
  };

  final concert = {
    'metadata': {
      'identifier': 'gd1977-05-08',
      'title': 'Grateful Dead Live at Barton Hall on 1977-05-08',
      'creator': 'Grateful Dead',
      'date': '1977-05-08',
      'mediatype': 'etree',
    },
    'files': [
      // Out of order on purpose: the listing's order is not the album's.
      file(
        'gd77-05-08d1t02.flac',
        'Flac',
        size: 30000000,
        title: 'Minglewood Blues',
        length: '5:30',
        track: '2',
      ),
      file(
        'gd77-05-08d1t01.flac',
        'Flac',
        size: 40000000,
        title: 'New Minglewood',
        length: '327.4',
        track: '1',
      ),
      file(
        'gd77-05-08d1t01.mp3',
        'VBR MP3',
        source: 'derivative',
        original: 'gd77-05-08d1t01.flac',
        size: 8000000,
      ),
      file(
        'gd77-05-08d1t01.ogg',
        'Ogg Vorbis',
        source: 'derivative',
        original: 'gd77-05-08d1t01.flac',
        size: 6000000,
      ),
      file(
        'gd77-05-08d1t02.mp3',
        'VBR MP3',
        source: 'derivative',
        original: 'gd77-05-08d1t02.flac',
        size: 7000000,
      ),
      file(
        'gd77-05-08d1t03 #2.flac',
        'Flac',
        size: 1,
        title: 'Lent Only',
        length: '10',
        private: true,
      ),
      file('gd77-05-08.ffp', 'Flac FingerPrint'),
      file('gd77-05-08d1t01_spectrogram.png', 'PNG'),
    ],
  };

  http.Response json(Object body) => http.Response(
    jsonEncode(body),
    200,
    headers: {'content-type': 'application/json'},
  );

  http.Client canned(
    Map<String, Object?> items, {
    List<String>? identifiers,
    List<Uri>? seen,
  }) => MockClient((request) async {
    final url = request.url;
    seen?.add(url);
    if (url.path == '/advancedsearch.php') {
      return json({
        'response': {
          'docs': [
            for (final id in identifiers ?? items.keys) {'identifier': id},
          ],
        },
      });
    }
    if (url.path.startsWith('/metadata/')) {
      return json(items[url.pathSegments.last] ?? <String, Object?>{});
    }
    if (url.path.startsWith('/download/')) {
      return http.Response.bytes(
        List<int>.filled(512, 3),
        200,
        headers: {'content-type': 'audio/flac'},
      );
    }
    return http.Response('', 404);
  });

  group('recognising links', () {
    test('item pages, download folders and single files', () {
      expect(
        InternetArchiveSource.parseLink(
          'https://archive.org/details/gd1977-05-08',
        ),
        (identifier: 'gd1977-05-08', file: null),
      );
      expect(
        InternetArchiveSource.parseLink(
          'archive.org/download/gd1977-05-08/gd77-05-08d1t01.flac',
        ),
        (identifier: 'gd1977-05-08', file: 'gd77-05-08d1t01.flac'),
      );
      expect(
        InternetArchiveSource.parseLink('https://archive.org/search?q=x'),
        isNull,
      );
      expect(
        InternetArchiveSource.parseLink('https://example.com/details/x'),
        isNull,
      );
    });
  });

  group('reading an item', () {
    test(
      'one track per original, in track order, lent files left out',
      () async {
        final source = InternetArchiveSource(
          httpClient: canned({'gd1977-05-08': concert}),
        );
        addTearDown(source.close);

        final item = await source.collection(
          'https://archive.org/details/gd1977-05-08',
        );

        expect(item.origin, PlaylistOrigin.archive);
        expect(item.title, 'Grateful Dead Live at Barton Hall on 1977-05-08');
        expect(item.author, 'Grateful Dead');
        expect(
          item.artworkUrl,
          'https://archive.org/services/img/gd1977-05-08',
        );
        expect(item.tracks.map((t) => t.title), [
          'New Minglewood',
          'Minglewood Blues',
        ]);

        final first = item.tracks.first;
        expect(first.artist, 'Grateful Dead');
        expect(first.album, item.title);
        expect(first.year, 1977);
        expect(first.duration, const Duration(milliseconds: 327400));
        expect(
          item.tracks.last.duration,
          const Duration(minutes: 5, seconds: 30),
          reason: 'a clock-style length reads the same as seconds',
        );
        expect(first.ref.provider, 'archive');
        expect(first.ref.id, 'gd1977-05-08/gd77-05-08d1t01.flac');
      },
    );

    test('a link to one file imports that file', () async {
      final source = InternetArchiveSource(
        httpClient: canned({'gd1977-05-08': concert}),
      );
      addTearDown(source.close);

      final one = await source.collection(
        'https://archive.org/download/gd1977-05-08/gd77-05-08d1t01.mp3',
      );
      expect(
        one.tracks.single.title,
        'New Minglewood',
        reason: 'a derived copy stands for the song it was made from',
      );
    });

    test('a collection of items is refused with a way forward', () async {
      final source = InternetArchiveSource(
        httpClient: canned({
          'georgeblood': {
            'metadata': {'mediatype': 'collection', 'title': '78s'},
            'files': <Object?>[],
          },
        }),
      );
      addTearDown(source.close);

      await expectLater(
        source.collection('https://archive.org/details/georgeblood'),
        throwsA(
          isA<NotFoundFailure>().having(
            (f) => f.hint,
            'hint',
            contains('Open one of them'),
          ),
        ),
      );
    });

    test('an item that does not exist is unavailable', () async {
      final source = InternetArchiveSource(httpClient: canned(const {}));
      addTearDown(source.close);

      await expectLater(
        source.collection('https://archive.org/details/nothing-here'),
        throwsA(
          isA<SourceFailure>().having(
            (f) => f.code,
            'code',
            'source.unavailable',
          ),
        ),
      );
    });

    test('file names stand in for missing titles', () async {
      final source = InternetArchiveSource(
        httpClient: canned({
          'netlabel': {
            'metadata': {'title': 'EP', 'creator': 'Someone'},
            'files': [
              file('01_-_first_light.mp3', 'VBR MP3', length: '200'),
              file('02 Other Artist - Second.mp3', 'VBR MP3', length: '100'),
            ],
          },
        }),
      );
      addTearDown(source.close);

      final ep = await source.collection(
        'https://archive.org/details/netlabel',
      );
      expect(ep.tracks[0].title, 'first light');
      expect(ep.tracks[0].artist, 'Someone');
      expect(ep.tracks[1].title, 'Second');
      expect(ep.tracks[1].artist, 'Other Artist');
    });
  });

  group('streams', () {
    test('the original and every copy, each with its exact size', () async {
      final source = InternetArchiveSource(
        httpClient: canned({'gd1977-05-08': concert}),
      );
      addTearDown(source.close);

      final streams = await source.resolveStreams(
        InternetArchiveSource.refFor('gd1977-05-08', 'gd77-05-08d1t01.flac'),
      );

      expect(streams.map((s) => s.codec), [
        AudioCodec.flac,
        AudioCodec.mp3,
        AudioCodec.vorbis,
      ]);
      expect(streams.every((s) => s.isSizeExact), isTrue);
      expect(streams.first.sizeBytes, 40000000);
      expect(streams.first.bitrateKbps, (40000000 * 8 / 327.4 / 1000).round());
      expect(streams.last.container, 'ogg');

      expect(
        StreamCandidate.pickBest(streams, AudioQuality.best)?.codec,
        AudioCodec.flac,
        reason: 'Best available keeps the lossless original',
      );
      expect(
        StreamCandidate.pickBest(streams, AudioQuality.high)?.codec,
        isNot(AudioCodec.flac),
      );

      expect(
        streams.first.url,
        'https://archive.org/download/gd1977-05-08/gd77-05-08d1t01.flac',
      );
    });

    test('a file name with a hash in it survives the round trip', () async {
      final ref = InternetArchiveSource.refFor('item', 'd1t03 #2.flac');
      expect(
        ref.isClip,
        isFalse,
        reason: 'a # in a file name is not a clip offset',
      );
      expect(ref.baseId, 'item/d1t03 %232.flac');

      final source = InternetArchiveSource(
        httpClient: canned({
          'item': {
            'metadata': {'title': 'x'},
            'files': [file('d1t03 #2.flac', 'Flac', length: '10')],
          },
        }),
      );
      addTearDown(source.close);

      final stream = (await source.resolveStreams(ref)).single;
      expect(stream.url, 'https://archive.org/download/item/d1t03%20%232.flac');
    });

    test('the listing is read once for several tracks of one item', () async {
      final seen = <Uri>[];
      final source = InternetArchiveSource(
        httpClient: canned({'gd1977-05-08': concert}, seen: seen),
      );
      addTearDown(source.close);

      await source.resolveStreams(
        InternetArchiveSource.refFor('gd1977-05-08', 'gd77-05-08d1t01.flac'),
      );
      await source.details(
        InternetArchiveSource.refFor('gd1977-05-08', 'gd77-05-08d1t02.flac'),
      );

      expect(seen.where((u) => u.path.startsWith('/metadata/')).length, 1);
    });
  });

  group('searching', () {
    test(
      'searches audio only, with the query made safe for the index',
      () async {
        final seen = <Uri>[];
        final source = InternetArchiveSource(
          httpClient: canned({'gd1977-05-08': concert}, seen: seen),
        );
        addTearDown(source.close);

        await source.search('AC/DC: "Minglewood" (live)');

        final query = seen.first.queryParameters['q']!;
        expect(query, '(AC DC Minglewood live) AND mediatype:(audio)');
      },
    );

    test('a large item offers only the files the query names', () async {
      final big = {
        'metadata': {'title': 'Box set', 'creator': 'Band'},
        'files': [
          for (var i = 1; i <= 6; i++)
            file(
              't$i.mp3',
              'VBR MP3',
              title: i == 4 ? 'Minglewood Blues' : 'Song $i',
              length: '100',
            ),
        ],
      };
      final source = InternetArchiveSource(
        httpClient: canned({'box': big, 'gd1977-05-08': concert}),
      );
      addTearDown(source.close);

      final results = await source.search('minglewood');

      expect(
        results.map((t) => t.title),
        ['Minglewood Blues', 'New Minglewood', 'Minglewood Blues'],
        reason:
            'the six-track box offers its one match; the two-track item '
            'is small enough to offer whole',
      );
    });
  });
}
