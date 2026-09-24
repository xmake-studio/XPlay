import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/data/settings/app_settings.dart';
import 'package:xplay/imports/import_service.dart';
import 'package:xplay/sources/audius_source.dart';
import 'package:xplay/sources/bandcamp_source.dart';
import 'package:xplay/sources/deezer_links.dart';
import 'package:xplay/sources/internet_archive_source.dart';
import 'package:xplay/sources/soundcloud_source.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/sources/source_registry.dart';
import 'package:xplay/sources/track_source.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';
import 'support/fakes.dart';

/// The providers beyond YouTube and Spotify, as the rest of the app sees them:
/// which link goes where, which sources get searched, and what a search or an
/// import does with more than one of them.
void main() {
  SourceTrack upload(
    String provider,
    String id, {
    String title = 'Nightcall',
    String artist = 'Kavinsky',
    TrackVariant variant = TrackVariant.original,
  }) => SourceTrack(
    ref: SourceRef(provider: provider, id: id),
    title: title,
    artist: artist,
    duration: const Duration(minutes: 4),
    variant: variant,
  );

  group('recognising what was pasted', () {
    final registry = SourceRegistry(settings: AppSettings.initial());
    tearDownAll(registry.close);

    test('each provider\'s links are its own', () {
      final expectations = {
        'https://soundcloud.com/kordhell/sets/phonk': LinkKind.soundcloud,
        'https://on.soundcloud.com/AbC123': LinkKind.soundcloud,
        'https://kavinsky.bandcamp.com/album/outrun': LinkKind.bandcamp,
        'https://kavinsky.bandcamp.com': LinkKind.bandcamp,
        'https://audius.co/kordhell/playlist/phonk': LinkKind.audius,
        'https://archive.org/details/gd1977-05-08': LinkKind.archive,
        'https://www.deezer.com/en/playlist/908622995': LinkKind.deezer,
        'https://deezer.page.link/AbC123': LinkKind.deezer,
      };
      for (final entry in expectations.entries) {
        expect(registry.classify(entry.key), entry.value, reason: entry.key);
        expect(entry.value.isCollection, isTrue);
      }
    });

    test('a path segment that looks like a video id is not one', () {
      // Eleven characters of the YouTube id alphabet, in a SoundCloud slug.
      expect(
        registry.classify('https://soundcloud.com/someone/abcdefghijk'),
        LinkKind.soundcloud,
      );
    });

    test('every provider link has a source that reads it', () {
      for (final url in [
        'https://soundcloud.com/kordhell/sets/phonk',
        'https://kavinsky.bandcamp.com/album/outrun',
        'https://audius.co/kordhell/playlist/phonk',
        'https://archive.org/details/gd1977-05-08',
        'https://www.deezer.com/playlist/908622995',
      ]) {
        expect(registry.collectionSourceFor(url), isNotNull, reason: url);
      }
      expect(
        registry.collectionSourceFor('https://www.deezer.com/playlist/1'),
        isA<DeezerLinkSource>(),
      );
      expect(
        registry.collectionSourceFor('https://kavinsky.bandcamp.com/album/x'),
        isA<BandcampSource>(),
      );
      expect(
        registry.collectionSourceFor('https://soundcloud.com/a/sets/b'),
        isA<SoundcloudSource>(),
      );
    });
  });

  group('which sources are searched', () {
    test('every provider serves audio, and the Archive is off for searching '
        'until asked for', () {
      final registry = SourceRegistry(settings: AppSettings.initial());
      addTearDown(registry.close);

      expect(registry.audioSources.map((s) => s.key), [
        'youtube',
        'soundcloud',
        'bandcamp',
        'audius',
        'archive',
      ]);
      expect(registry.searchSources.map((s) => s.key), [
        'youtube',
        'soundcloud',
        'bandcamp',
        'audius',
      ]);
      expect(
        registry.audioSourceFor('archive'),
        isA<InternetArchiveSource>(),
        reason: 'a track already matched to it must still download',
      );
      expect(registry.audioSourceFor('audius'), isA<AudiusSource>());
    });

    test('a switch takes effect on the next search, and the primary source '
        'cannot be switched off', () {
      final registry = SourceRegistry(settings: AppSettings.initial());
      addTearDown(registry.close);

      registry
        ..setSearchable('archive', enabled: true)
        ..setSearchable('soundcloud', enabled: false)
        ..setSearchable('youtube', enabled: false);

      expect(registry.searchSources.map((s) => s.key), [
        'youtube',
        'bandcamp',
        'audius',
        'archive',
      ]);
      expect(registry.isSearchable('youtube'), isTrue);
      expect(registry.isSearchable('soundcloud'), isFalse);
    });

    test('a refusal names its service the way people read it, and the queue '
        'finds the source by it', () {
      final registry = SourceRegistry(settings: AppSettings.initial());
      addTearDown(registry.close);

      expect(registry.providerKeyFor('Internet Archive'), 'archive');
      expect(registry.providerKeyFor('SoundCloud'), 'soundcloud');
      expect(registry.providerKeyFor('youtube'), 'youtube');
      expect(registry.providerKeyFor('Somewhere Else'), 'somewhere else');
      expect(registry.displayNameFor('bandcamp'), 'Bandcamp');
      expect(
        registry.displayNameFor('deezer'),
        isNull,
        reason: 'Deezer is a track list, not a place audio comes from',
      );
    });
  });

  group('the setting', () {
    test('a fresh install leaves only the Archive off', () {
      expect(AppSettings.initial().disabledSources, {'archive'});
    });

    test('survives a round trip, including being emptied', () {
      final changed = AppSettings.initial().copyWith(
        disabledSources: {'audius', 'bandcamp'},
      );
      expect(AppSettings.fromJson(changed.toJson()).disabledSources, {
        'audius',
        'bandcamp',
      });

      final none = AppSettings.initial().copyWith(disabledSources: {});
      expect(
        AppSettings.fromJson(none.toJson()).disabledSources,
        isEmpty,
        reason: 'turning everything on is a choice, not a missing value',
      );
    });

    test('a settings row from before the switch existed gets the defaults', () {
      final old = AppSettings.initial().toJson()..remove('disabledSources');
      expect(AppSettings.fromJson(old).disabledSources, {'archive'});
    });
  });

  group('searching from the search box', () {
    test(
      'asks every enabled source and puts each one\'s best near the top',
      () async {
        final env = await newTestEnv();
        env.audio.searchResults = [
          upload('youtube', 'y1'),
          upload('youtube', 'y2'),
          upload('youtube', 'y3'),
        ];
        env.fallback.searchResults = [
          upload('soundcloud', 's1'),
          upload('soundcloud', 's2'),
        ];

        final preview = await env.imports.preview('kavinsky nightcall');

        expect(preview.kind, LinkKind.searchQuery);
        expect(preview.tracks.map((t) => t.ref.id), [
          'y1',
          's1',
          'y2',
          's2',
          'y3',
        ]);
      },
    );

    test('one source refusing costs only its own results', () async {
      final env = await newTestEnv();
      env.audio.searchFailure = const RateLimitFailure(service: 'YouTube');
      env.fallback.searchResults = [upload('soundcloud', 's1')];

      final preview = await env.imports.preview('kavinsky nightcall');
      expect(preview.tracks.map((t) => t.ref.id), ['s1']);
    });

    test('every source refusing reports the primary\'s refusal', () async {
      final env = await newTestEnv();
      env.audio.searchFailure = const RateLimitFailure(service: 'YouTube');
      env.fallback.searchFailure = NetworkFailure.timeout(what: 'SoundCloud');

      await expectLater(
        env.imports.preview('kavinsky nightcall'),
        throwsA(
          isA<RateLimitFailure>().having(
            (f) => f.service,
            'service',
            'YouTube',
          ),
        ),
      );
    });

    test('a source switched off is not asked', () async {
      final env = await newTestEnv();
      env.audio.searchResults = [upload('youtube', 'y1')];
      env.fallback.searchResults = [upload('soundcloud', 's1')];
      env.sources.setSearchable('soundcloud', enabled: false);

      final preview = await env.imports.preview('kavinsky nightcall');

      expect(preview.tracks.map((t) => t.ref.id), ['y1']);
      expect(env.fallback.searchCalls, isEmpty);
    });

    test('the versions browser looks everywhere too', () async {
      final env = await newTestEnv();
      final track = env.addTrack(title: 'Nightcall', artist: 'Kavinsky');
      env.fallback.searchResults = [
        upload(
          'soundcloud',
          's1',
          title: 'Nightcall (Slowed + Reverb)',
          variant: TrackVariant.slowed,
        ),
      ];

      final found = await env.imports.findVariants(track, TrackVariant.slowed);

      expect(found.map((t) => t.ref.id), ['s1']);
      expect(env.fallback.searchCalls.single, contains('slowed'));
    });
  });

  group('the download queue', () {
    Track fromDeezer(TestEnv env) => env.addTrack(
      title: 'Nightcall',
      artist: 'Kavinsky',
      duration: const Duration(minutes: 4),
      source: const SourceRef(provider: 'deezer', id: '3135556'),
    );

    test('a Deezer entry is matched to a source that serves audio', () async {
      final env = await newTestEnv();
      final track = fromDeezer(env);
      env.audio.searchResults = const [];
      env.fallback.searchResults = [upload('soundcloud', 'sc1')];
      env.offerStream('sc1', from: env.fallback);

      env.downloads.enqueue(track);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      final stored = env.library.track(track.id)!;
      expect(stored.source!.provider, 'soundcloud');
      expect(stored.audio, isNotNull);
    });

    test('a source switched off is not matched to', () async {
      final env = await newTestEnv();
      final track = fromDeezer(env);
      env.audio.searchResults = const [];
      env.fallback.searchResults = [upload('soundcloud', 'sc1')];
      env.offerStream('sc1', from: env.fallback);
      env.sources.setSearchable('soundcloud', enabled: false);

      env.downloads.enqueue(track);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(env.fallback.searchCalls, isEmpty);
      expect(env.library.track(track.id)!.audio, isNull);
    });

    test('a track already matched to a switched-off source still downloads '
        'from it', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Nightcall',
        artist: 'Kavinsky',
        source: const SourceRef(provider: 'soundcloud', id: 'sc1'),
      );
      env.offerStream('sc1', from: env.fallback);
      env.sources.setSearchable('soundcloud', enabled: false);

      env.downloads.enqueue(track);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(env.fallback.resolveCalls, ['sc1']);
      expect(env.library.track(track.id)!.audio, isNotNull);
    });
  });

  group('importing a provider link', () {
    test(
      'sizes a collection by asking the source each track belongs to',
      () async {
        final env = await newTestEnv();
        final bandcamp = FakeAudioSource(key: 'bandcamp');
        bandcamp.streams['b1'] = [
          const StreamCandidate(
            url: 'https://example.invalid/b1',
            codec: AudioCodec.mp3,
            bitrateKbps: 128,
            sizeBytes: 240 * 16000,
            container: 'mp3',
            isSizeExact: false,
          ),
        ];
        final collection = FakeCollectionSource(prefix: 'bandcamp.com')
          ..result = SourceCollection(
            title: 'OutRun',
            origin: PlaylistOrigin.bandcamp,
            tracks: [
              SourceTrack(
                ref: const SourceRef(provider: 'bandcamp', id: 'b1'),
                title: 'Nightcall',
                artist: 'Kavinsky',
                duration: const Duration(minutes: 4),
              ),
            ],
          );
        final registry = SourceRegistry.of(
          audio: FakeAudioSource(),
          fallbacks: [bandcamp],
          links: [collection],
          spotify: FakeCollectionSource(),
          lyrics: FakeLyricsSource(),
          metadata: FakeMetadataSource(),
        );
        addTearDown(registry.close);
        // The fake primary claims every link it is shown, so it is asked second.
        final imports = ImportService(
          library: env.library,
          sources: _LinksFirst(registry),
          downloads: env.downloads,
        );

        final preview = await imports.preview(
          'https://kavinsky.bandcamp.com/album/outrun',
        );

        expect(preview.kind, LinkKind.bandcamp);
        expect(preview.origin, PlaylistOrigin.bandcamp);
        expect(bandcamp.resolveCalls, [
          'b1',
        ], reason: 'the Bandcamp track was measured by Bandcamp');
        expect(preview.calibratedBytesPerSecond, closeTo(16000, 1));
      },
    );
  });
}

/// A registry whose link-only sources are consulted before the primary.
///
/// The fake primary source claims any link it is shown, which is right for
/// the tests written against it and wrong for this one, which is about a link
/// the primary has nothing to do with.
class _LinksFirst extends SourceRegistry {
  _LinksFirst(SourceRegistry inner)
    : super.of(
        audio: inner.audio,
        fallbacks: inner.fallbacks,
        links: inner.links,
        spotify: inner.spotify,
        lyrics: inner.lyrics,
        metadata: inner.metadata,
      );

  @override
  List<CollectionSource> get collectionSources => [
    ...links,
    ...super.collectionSources,
  ];
}
