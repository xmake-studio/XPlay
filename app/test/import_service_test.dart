import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/domain/download_job.dart';
import 'package:xplay/imports/import_service.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/sources/source_registry.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// Turning a pasted link, a search result or a local file into library rows.
void main() {
  SourceTrack video({
    required String id,
    String title = 'A Song',
    String artist = 'An Artist',
    Duration duration = const Duration(minutes: 4),
    String? description,
  }) =>
      SourceTrack(
        ref: SourceRef(provider: 'youtube', id: id),
        title: title,
        artist: artist,
        duration: duration,
        description: description,
        artworkUrl: 'https://img/$id.jpg',
      );

  /// A description in the shape compilations actually use.
  const trackList = '''
Tracklist:
0:00 Artist One - First Song
3:30 Artist Two - Second Song
7:10 Artist Three - Third Song
11:00 Artist Four - Fourth Song
''';

  group('previewing a link', () {
    test('a single video previews as one track with a real size', () async {
      final env = await newTestEnv();
      env.audio.detailsById['abc12345678'] = video(
        id: 'abc12345678',
        title: 'Nightcall',
        artist: 'Kavinsky',
      );
      env.offerStream('abc12345678', sizeBytes: 4 * 1024 * 1024);

      final preview = await env.imports
          .preview('https://www.youtube.com/watch?v=abc12345678');

      expect(preview.kind, LinkKind.youtubeVideo);
      expect(preview.tracks.single.title, 'Nightcall');
      expect(preview.isSingleTrack, isTrue);
      expect(preview.alreadyInLibrary, 0);
      expect(preview.estimateFor(AudioQuality.high).totalBytes, greaterThan(0));
    });

    test('a compilation offers to split into its chapters', () async {
      final env = await newTestEnv();
      env.audio.detailsById['mix12345678'] = video(
        id: 'mix12345678',
        title: 'Two hours of something',
        duration: const Duration(minutes: 15),
        description: trackList,
      );
      env.offerStream('mix12345678');

      final preview = await env.imports
          .preview('https://www.youtube.com/watch?v=mix12345678');

      expect(preview.canSplitChapters, isTrue);
      expect(preview.chapterTracks.length, 4);
      expect(preview.chapterTracks.first.title, 'First Song');
      expect(preview.chapterTracks.first.artist, 'Artist One');
      expect(preview.chapterTracks[1].ref.id, 'mix12345678#210');
      expect(
        preview.chapterTracks.every((t) => t.ref.baseId == 'mix12345678'),
        isTrue,
        reason: 'every chapter points at the one recording',
      );
    });

    test('the estimate for a split video is the video, not the sum of parts',
        () async {
      final env = await newTestEnv();
      env.audio.detailsById['mix12345678'] = video(
        id: 'mix12345678',
        duration: const Duration(minutes: 15),
        description: trackList,
      );
      env.offerStream('mix12345678', sizeBytes: 9 * 1024 * 1024);

      final preview = await env.imports
          .preview('https://www.youtube.com/watch?v=mix12345678');

      final whole = preview.estimateFor(AudioQuality.high);
      final split =
          preview.estimateFor(AudioQuality.high, mode: ChapterMode.splitInPlace);
      expect(split.totalBytes, whole.totalBytes);
      expect(split.trackCount, 1);
    });

    test('a playlist previews every track it contains', () async {
      final env = await newTestEnv();
      env.spotify.result = SourceCollection(
        title: 'Road trip',
        author: 'Someone',
        origin: PlaylistOrigin.spotify,
        tracks: [
          for (var i = 0; i < 3; i++)
            SourceTrack(
              ref: SourceRef(provider: 'spotify', id: 'sp$i'),
              title: 'Track $i',
              artist: 'Artist $i',
              duration: const Duration(minutes: 3),
            ),
        ],
      );

      final preview = await env.imports
          .preview('https://open.spotify.com/playlist/abc123');

      expect(preview.kind, LinkKind.spotifyPlaylist);
      expect(preview.title, 'Road trip');
      expect(preview.tracks.length, 3);
    });

    test('a search phrase previews its results', () async {
      final env = await newTestEnv();
      env.audio.searchResults = [
        video(id: 'r1', title: 'First result'),
        video(id: 'r2', title: 'Second result'),
      ];

      final preview = await env.imports.preview('some song i half remember');

      expect(preview.kind, LinkKind.searchQuery);
      expect(preview.tracks.length, 2);
    });

    test('a search that finds nothing says so, with a way forward', () async {
      final env = await newTestEnv();
      env.audio.searchResults = const [];

      await expectLater(
        env.imports.preview('nothing at all like this exists'),
        throwsA(
          isA<XPlayFailure>()
              .having((f) => f.code, 'code', 'not_found')
              .having((f) => f.hint, 'hint', contains('paste a link')),
        ),
      );
    });

    test('an empty box is a validation problem, not a crash', () async {
      final env = await newTestEnv();
      await expectLater(
        env.imports.preview('   '),
        throwsA(isA<XPlayFailure>().having((f) => f.code, 'code', 'validation')),
      );
    });

    test('a link from somewhere else is refused clearly', () async {
      final env = await newTestEnv();
      await expectLater(
        env.imports.preview('https://example.com/some/song'),
        throwsA(
          isA<XPlayFailure>()
              .having((f) => f.code, 'code', 'import.unrecognised_link')
              .having((f) => f.isUserFault, 'isUserFault', isTrue),
        ),
      );
    });

    test('a preview knows what the library already has', () async {
      final env = await newTestEnv();
      env.addTrack(source: const SourceRef(provider: 'youtube', id: 'known'));
      env.audio.searchResults = [
        video(id: 'known'),
        video(id: 'fresh'),
      ];

      final preview = await env.imports.preview('a search');
      expect(preview.alreadyInLibrary, 1);
      expect(preview.newTrackCount, 1);
    });
  });

  group('committing an import', () {
    test('adds the tracks and queues them for download', () async {
      final env = await newTestEnv();
      env.audio.searchResults = [
        video(id: 'c1', title: 'One'),
        video(id: 'c2', title: 'Two'),
      ];
      env
        ..offerStream('c1')
        ..offerStream('c2');

      final preview = await env.imports.preview('a search');
      final result = await env.imports.commit(
        preview,
        quality: AudioQuality.balanced,
      );

      expect(result.added, 2);
      expect(result.queued, 2);
      expect(result.summary, contains('2 added'));
      await env.waitForIdle(timeout: const Duration(seconds: 10));
      expect(env.library.search(const LibraryQuery(downloadedOnly: true)).length,
          2);
    });

    test('importing the same playlist twice adds nothing new', () async {
      final env = await newTestEnv();
      env.spotify.result = SourceCollection(
        title: 'Road trip',
        origin: PlaylistOrigin.spotify,
        tracks: [
          for (var i = 0; i < 3; i++)
            SourceTrack(
              ref: SourceRef(provider: 'spotify', id: 'sp$i'),
              title: 'Track $i',
              artist: 'Artist $i',
              duration: const Duration(minutes: 3),
            ),
        ],
      );

      final preview = await env.imports
          .preview('https://open.spotify.com/playlist/abc123');
      await env.imports.commit(
        preview,
        quality: AudioQuality.high,
        startDownloads: false,
      );
      final second = await env.imports.commit(
        preview,
        quality: AudioQuality.high,
        startDownloads: false,
      );

      expect(second.added, 0);
      expect(second.skipped, 3);
      expect(env.library.stats().trackCount, 3);
    });

    test('a playlist import creates a playlist, and so does a search',
        () async {
      final env = await newTestEnv();
      env.spotify.result = SourceCollection(
        title: 'Road trip',
        origin: PlaylistOrigin.spotify,
        tracks: [
          for (var i = 0; i < 2; i++)
            SourceTrack(
              ref: SourceRef(provider: 'spotify', id: 'p$i'),
              title: 'Track $i',
              artist: 'A',
              duration: const Duration(minutes: 3),
            ),
        ],
      );
      final playlistPreview = await env.imports
          .preview('https://open.spotify.com/playlist/abc123');
      final playlistResult = await env.imports.commit(
        playlistPreview,
        quality: AudioQuality.high,
        startDownloads: false,
      );

      expect(playlistResult.playlist?.name, 'Road trip');
      expect(env.library.playlists().length, 1);

      // Two results taken from a search, with the switch left on, is a request
      // for a playlist like any other. It used to be silently ignored: the
      // import screen offered the switch and the service refused to honour it
      // for anything that came from the search box.
      env.audio.searchResults = [video(id: 's1'), video(id: 's2')];
      final searchPreview = await env.imports.preview('a search');
      final searchResult = await env.imports.commit(
        searchPreview,
        quality: AudioQuality.high,
        startDownloads: false,
      );

      expect(searchResult.playlist?.name, 'a search');
      expect(env.library.playlists().length, 2);
    });

    test('artwork is looked up at import, not only after a download',
        () async {
      // Cover art used to be fetched only when a download finished, so an
      // imported playlist showed placeholder notes for as long as its queue
      // took — and forever for anything whose download never ran.
      final env = await newTestEnv(autoFetchArtwork: true);
      env.spotify.result = SourceCollection(
        title: 'Road trip',
        origin: PlaylistOrigin.spotify,
        tracks: [
          SourceTrack(
            ref: const SourceRef(provider: 'spotify', id: 'e1'),
            title: 'Track',
            artist: 'A',
            duration: const Duration(minutes: 3),
            artworkUrl: 'https://img.invalid/cover.jpg',
          ),
        ],
      );

      final preview =
          await env.imports.preview('https://open.spotify.com/playlist/abc123');
      await env.imports.commit(
        preview,
        quality: AudioQuality.high,
        // Deliberately not queued: the point is that the cover arrives anyway.
        startDownloads: false,
      );

      await env.waitFor(
        () => env.library
            .search(const LibraryQuery())
            .every((track) => track.artworkPath != null),
        describe: 'the imported cover to be cached',
      );
    });

    test('a search import with the switch off creates no playlist', () async {
      final env = await newTestEnv();
      env.audio.searchResults = [video(id: 's1'), video(id: 's2')];
      final preview = await env.imports.preview('a search');
      final result = await env.imports.commit(
        preview,
        quality: AudioQuality.high,
        createPlaylist: false,
        startDownloads: false,
      );

      expect(result.playlist, isNull);
      expect(env.library.playlists(), isEmpty);
    });

    test('splitting a compilation downloads it once', () async {
      final env = await newTestEnv();
      env.audio.detailsById['mix12345678'] = video(
        id: 'mix12345678',
        duration: const Duration(minutes: 15),
        description: trackList,
      );
      env.offerStream('mix12345678');

      final preview = await env.imports
          .preview('https://www.youtube.com/watch?v=mix12345678');
      final result = await env.imports.commit(
        preview,
        quality: AudioQuality.high,
        mode: ChapterMode.splitInPlace,
      );

      expect(result.added, 4);
      await env.waitForIdle(timeout: const Duration(seconds: 10));

      expect(env.audio.downloadCalls.length, 1);
      final paths = {
        for (final track in env.library.search(LibraryQuery.all))
          track.audio!.relativePath,
      };
      expect(paths.length, 1);
      expect(env.library.stats().audioBytes, 1024);
    });

    test('the track list can be imported without the video at all', () async {
      // Timecodes in a description are typed by hand and are routinely a
      // second or two out, and plenty of mixes are cross-faded so there is no
      // clean cut to make. Both are barely noticeable played in order and
      // ruinous on shuffle. This mode keeps the names and finds each song
      // separately.
      final env = await newTestEnv();
      env.audio.detailsById['mix12345678'] = video(
        id: 'mix12345678',
        duration: const Duration(minutes: 15),
        description: trackList,
      );
      env.offerStream('mix12345678');

      final preview = await env.imports
          .preview('https://www.youtube.com/watch?v=mix12345678');
      final result = await env.imports.commit(
        preview,
        quality: AudioQuality.high,
        mode: ChapterMode.separateSources,
        startDownloads: false,
      );

      expect(result.added, 4);

      final tracks = env.library.search(LibraryQuery.all);
      expect(tracks.map((t) => t.title), contains('First Song'));
      expect(
        tracks.every((track) => track.source!.needsMatching),
        isTrue,
        reason: 'each song still has to be found at its own source',
      );
      expect(
        tracks.every((track) => track.source!.isClip),
        isFalse,
        reason: 'a shared base id is how the queue attaches siblings to one '
            'file, which is exactly what this mode exists to avoid',
      );
      expect(
        tracks.map((track) => track.source!.id).toSet().length,
        4,
        reason: 'every track needs its own id or they collapse into one',
      );
      expect(
        tracks.every((track) => track.album == null),
        isTrue,
        reason: "the compilation's title is not these songs' album",
      );
    });

    test('separately sourced chapters are each downloaded on their own',
        () async {
      final env = await newTestEnv();
      env.audio.detailsById['mix12345678'] = video(
        id: 'mix12345678',
        duration: const Duration(minutes: 15),
        description: trackList,
      );
      env.offerStream('mix12345678');
      // Whatever is searched for, one plausible match comes back.
      env.audio.searchResults = [
        SourceTrack(
          ref: const SourceRef(provider: 'youtube', id: 'found'),
          title: 'First Song',
          artist: 'Artist One',
          duration: const Duration(minutes: 3, seconds: 30),
        ),
      ];
      env.offerStream('found');

      final preview = await env.imports
          .preview('https://www.youtube.com/watch?v=mix12345678');
      await env.imports.commit(
        preview,
        quality: AudioQuality.high,
        mode: ChapterMode.separateSources,
      );
      await env.waitForIdle(timeout: const Duration(seconds: 15));

      expect(
        env.audio.downloadCalls,
        isNot(contains('mix12345678')),
        reason: 'the compilation itself must never be fetched in this mode',
      );
      expect(env.audio.searchCalls, isNotEmpty);
    });

    test('the size estimate follows the mode', () async {
      final env = await newTestEnv();
      env.audio.detailsById['mix12345678'] = video(
        id: 'mix12345678',
        duration: const Duration(minutes: 15),
        description: trackList,
      );
      env.offerStream('mix12345678', sizeBytes: 9 * 1024 * 1024);

      final preview = await env.imports
          .preview('https://www.youtube.com/watch?v=mix12345678');

      // Split in place is one download, so it is the video's own size.
      expect(
        preview.estimateFor(AudioQuality.high, mode: ChapterMode.splitInPlace)
            .totalBytes,
        preview.estimateFor(AudioQuality.high).totalBytes,
      );
      // Sourced separately, the parts really are separate downloads.
      expect(
        preview
            .estimateFor(AudioQuality.high, mode: ChapterMode.separateSources)
            .trackCount,
        4,
      );
    });

    test('a chapter mode chooses which list gets imported', () async {
      final env = await newTestEnv();
      env.audio.detailsById['mix12345678'] = video(
        id: 'mix12345678',
        duration: const Duration(minutes: 15),
        description: trackList,
      );
      env.offerStream('mix12345678');

      final preview = await env.imports
          .preview('https://www.youtube.com/watch?v=mix12345678');

      expect(preview.tracksFor(ChapterMode.wholeVideo).length, 1);
      expect(preview.tracksFor(ChapterMode.splitInPlace).length, 4);
      expect(preview.tracksFor(ChapterMode.separateSources).length, 4);
    });

    test('a subset of a playlist can be imported', () async {
      // Selection used to be offered for search results only, so importing a
      // playlist was all or nothing.
      final env = await newTestEnv();
      env.spotify.result = SourceCollection(
        title: 'Road trip',
        origin: PlaylistOrigin.spotify,
        tracks: [
          for (var i = 0; i < 4; i++)
            SourceTrack(
              ref: SourceRef(provider: 'spotify', id: 'pick$i'),
              title: 'Track $i',
              artist: 'Artist',
              duration: const Duration(minutes: 3),
            ),
        ],
      );

      final preview = await env.imports
          .preview('https://open.spotify.com/playlist/abc123');
      final result = await env.imports.commit(
        preview,
        quality: AudioQuality.high,
        startDownloads: false,
        only: [preview.tracks[0], preview.tracks[2]],
      );

      expect(result.added, 2);
      expect(
        env.library.search(LibraryQuery.all).map((t) => t.title).toSet(),
        {'Track 0', 'Track 2'},
      );
      expect(
        result.playlist?.trackIds.length,
        2,
        reason: 'the playlist holds what was imported, not what was offered',
      );
    });

    test('only the tracks the user ticked are imported', () async {
      final env = await newTestEnv();
      env.audio.searchResults = [
        video(id: 'x1', title: 'Wanted'),
        video(id: 'x2', title: 'Not wanted'),
      ];

      final preview = await env.imports.preview('a search');
      await env.imports.commit(
        preview,
        quality: AudioQuality.high,
        startDownloads: false,
        only: [preview.tracks.first],
      );

      expect(
        env.library.search(LibraryQuery.all).map((t) => t.title),
        ['Wanted'],
      );
    });

    test('nothing selected means nothing happens', () async {
      final env = await newTestEnv();
      env.audio.searchResults = [video(id: 'y1')];
      final preview = await env.imports.preview('a search');

      final result = await env.imports.commit(
        preview,
        quality: AudioQuality.high,
        only: const [],
      );

      expect(result.summary, 'Nothing to import');
      expect(env.library.stats().trackCount, 0);
    });
  });

  group('importing a file already on the device', () {
    File writeTempAudio(TestEnv env, String name) {
      final file = File('${env.tempRoot.path}/$name');
      file.writeAsBytesSync(List<int>.filled(2048, 3));
      return file;
    }

    test('copies it into the library and reads its name', () async {
      final env = await newTestEnv();
      final file = writeTempAudio(env, 'Daft Punk - Around the World.mp3');

      final track = await env.imports.importLocalFile(file.path);

      expect(track.artist, 'Daft Punk');
      expect(track.title, 'Around the World');
      expect(track.source, SourceRef.local);
      expect(track.audio!.codec, AudioCodec.mp3);
      expect(track.audio!.sizeBytes, 2048);
      expect(track.duration, env.probe.duration);
      expect(
        File(env.storage.absolutePath(track.audio!.relativePath)).existsSync(),
        isTrue,
        reason: 'the copy survives the original being moved',
      );
    });

    test('an explicit name and artist win over the filename', () async {
      final env = await newTestEnv();
      final file = writeTempAudio(env, 'track01.flac');

      final track = await env.imports.importLocalFile(
        file.path,
        title: 'Real Title',
        artist: 'Real Artist',
        album: 'Real Album',
      );

      expect(track.title, 'Real Title');
      expect(track.artist, 'Real Artist');
      expect(track.album, 'Real Album');
      expect(track.audio!.codec, AudioCodec.flac);
    });

    test('an unsupported file is refused with the list of what works',
        () async {
      final env = await newTestEnv();
      final file = writeTempAudio(env, 'notes.txt');

      await expectLater(
        env.imports.importLocalFile(file.path),
        throwsA(
          isA<XPlayFailure>()
              .having((f) => f.code, 'code', 'import.unsupported_file')
              .having((f) => f.hint, 'hint', contains('mp3')),
        ),
      );
    });

    test('a file that is not there is a storage problem', () async {
      final env = await newTestEnv();
      await expectLater(
        env.imports.importLocalFile('${env.tempRoot.path}/missing.mp3'),
        throwsA(isA<XPlayFailure>().having((f) => f.code, 'code', 'storage.io')),
      );
    });
  });

  group('other versions of a track', () {
    test('a variant search prefers results that really are that variant',
        () async {
      final env = await newTestEnv();
      final original = env.addTrack(title: 'Song', artist: 'Artist');
      env.audio.searchResults = [
        video(id: 'v1', title: 'Song'),
        SourceTrack(
          ref: const SourceRef(provider: 'youtube', id: 'v2'),
          title: 'Song (Instrumental)',
          artist: 'Artist',
          duration: const Duration(minutes: 4),
          variant: TrackVariant.instrumental,
        ),
      ];

      final found = await env.imports
          .findVariants(original, TrackVariant.instrumental);

      expect(found.single.ref.id, 'v2');
    });

    test('nothing plausible means nothing shown', () async {
      // This used to fall back to the raw search results, so the "Sped up" tab
      // for a song nobody had ever sped up filled with whatever YouTube
      // returned — including a slowed edit of a different song by a different
      // artist, offered as a sped-up version of this one.
      final env = await newTestEnv();
      final original = env.addTrack(title: 'Song', artist: 'Artist');
      env.audio.searchResults = [
        video(id: 'v1', title: 'Something Else', artist: 'Somebody Else'),
        SourceTrack(
          ref: const SourceRef(provider: 'youtube', id: 'v2'),
          title: 'A Different Song (slowed + reverb)',
          artist: 'Somebody Else',
          duration: const Duration(minutes: 4),
          variant: TrackVariant.slowed,
        ),
      ];

      expect(
        await env.imports.findVariants(original, TrackVariant.spedUp),
        isEmpty,
      );
    });

    test('a matching title by the wrong artist is not a version of it',
        () async {
      final env = await newTestEnv();
      final original = env.addTrack(title: 'Song', artist: 'Artist');
      env.audio.searchResults = [
        SourceTrack(
          ref: const SourceRef(provider: 'youtube', id: 'v9'),
          title: 'Song (Instrumental)',
          artist: 'A Completely Different Band',
          duration: const Duration(minutes: 4),
          variant: TrackVariant.instrumental,
        ),
      ];

      expect(
        await env.imports.findVariants(original, TrackVariant.instrumental),
        isEmpty,
      );
    });

    test('adding a variant links it to the original and queues it', () async {
      final env = await newTestEnv();
      final original = env.addTrack(title: 'Song', artist: 'Artist');
      final chosen = SourceTrack(
        ref: const SourceRef(provider: 'youtube', id: 'inst'),
        title: 'Song (Instrumental)',
        artist: 'Artist',
        duration: const Duration(minutes: 4),
        variant: TrackVariant.instrumental,
      );
      env.offerStream('inst');

      final added = await env.imports.addVariant(
        original,
        chosen,
        TrackVariant.instrumental,
        quality: AudioQuality.high,
      );

      expect(added.parentTrackId, original.id);
      expect(added.variant, TrackVariant.instrumental);
      expect(env.library.variantsOf(original.id).single.id, added.id);
      expect(env.downloadDao.byTrack(added.id), isNotNull);
      await env.waitForIdle(timeout: const Duration(seconds: 10));
      expect(env.stateOf(added.id), DownloadState.completed);
    });
  });

  // What the picker shows when the matcher has refused. It is deliberately
  // *not* the matcher's shortlist: the refusal is the reason the list is on
  // screen, so filtering by the rule that produced it would show nothing.
  group('offering every source for a track', () {
    test('candidates come back ranked, refused ones included', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Dancing on the Edge',
        artist: 'Gaijin Entertainment',
        duration: const Duration(minutes: 4),
      );
      env.audio.searchResults = [
        video(id: 'weak', title: 'Something Else', artist: 'Nobody'),
        video(
          id: 'strong',
          title: 'Dancing on the Edge',
          artist: 'Gaijin Entertainment',
        ),
      ];

      final found = (await env.imports.findSourcesFor(track)).candidates;

      expect(found.length, 2, reason: 'the weak one is offered too');
      expect(found.first.candidate.ref.id, 'strong');
      expect(found.first.isConfident, isTrue);
      expect(found.last.isConfident, isFalse);
      // The provider's display name, which the row shows: choosing between two
      // near-identical uploads is partly choosing which service to take it from.
      expect(found.first.sourceName, env.sources.audio.displayName);
    });

    test('a candidate several queries return is offered once', () async {
      // The fake answers every query with the same list, which is exactly the
      // shape a real search has: three queries, heavily overlapping results.
      final env = await newTestEnv();
      final track = env.addTrack(title: 'Song', artist: 'Artist');
      env.audio.searchResults = [video(id: 'v1', title: 'Song')];

      expect((await env.imports.findSourcesFor(track)).candidates.length, 1);
    });

    test('the track nothing could be matched to still gets a list', () async {
      // The exact case: an OST credited to a studio no upload names. The
      // matcher refuses every candidate, and the picker has to show them
      // anyway or the refusal is a dead end.
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Dancing on the Edge',
        artist: 'Gaijin Entertainment',
        duration: const Duration(minutes: 4),
      );
      env.audio.searchResults = [
        video(
          id: 'ost',
          title: 'Dancing on the Edge',
          artist: 'War Thunder OST',
          // Eleven seconds off, so nothing corroborates the artist. At the
          // track's own length this is now a confident match — see the test
          // below — and the point here is the unstarred case.
          duration: const Duration(minutes: 4, seconds: 11),
        ),
      ];

      expect(
        () => env.imports.findSourcesFor(track),
        returnsNormally,
      );
      final found = (await env.imports.findSourcesFor(track)).candidates;
      expect(found.single.candidate.ref.id, 'ost');
      expect(
        found.single.isConfident,
        isFalse,
        reason: 'nothing vouches for the artist, so it is shown unstarred',
      );
    });

    // The other half, and the reason the studio-credited case stopped being
    // hopeless. An upload of exactly the right length, carrying the whole
    // title, is that recording — the channel being called something else is
    // what a rights holder in the artist column always looks like.
    test('an upload of exactly the right length is starred anyway', () async {
      final env = await newTestEnv();
      final track = env.addTrack(
        title: 'Dancing on the Edge',
        artist: 'Gaijin Entertainment',
        duration: const Duration(minutes: 4),
      );
      env.audio.searchResults = [
        video(
          id: 'ost',
          title: 'Dancing on the Edge',
          artist: 'War Thunder OST',
        ),
      ];

      final found = (await env.imports.findSourcesFor(track)).candidates;
      expect(found.single.isConfident, isTrue);
    });

    test('a source that refused a query is named, not quietly dropped',
        () async {
      // The real case: the first query is the specific one — the artist's own
      // name — and it is the one a cold session gets refused. The later,
      // looser queries answer fine, so the list fills with near misses and the
      // upload that was actually being looked for is simply not in it.
      final env = await newTestEnv();
      final track = env.addTrack(title: 'Autumn Feels', artist: 'Frothurn');
      env.audio.searchFailureQueue.add(
        const RateLimitFailure(service: 'YouTube'),
      );
      env.audio.searchResults = [video(id: 'loose', title: 'Autumn Feels')];

      final found = await env.imports.findSourcesFor(track);

      expect(found.candidates, isNotEmpty, reason: 'later queries answered');
      expect(found.incompleteSources, [env.sources.audio.displayName]);
    });

    test('a search nothing refused reports no gaps', () async {
      final env = await newTestEnv();
      final track = env.addTrack(title: 'Song', artist: 'Artist');
      env.audio.searchResults = [video(id: 'v1', title: 'Song')];

      expect((await env.imports.findSourcesFor(track)).incompleteSources,
          isEmpty);
    });
  });
}
