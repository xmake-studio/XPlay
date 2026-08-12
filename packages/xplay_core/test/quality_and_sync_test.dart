import 'package:test/test.dart';
import 'package:xplay_core/xplay_core.dart';

StreamCandidate _stream({
  required AudioCodec codec,
  required int kbps,
  int? bytes,
  bool exact = true,
}) =>
    StreamCandidate(
      url: 'https://example.invalid/$kbps',
      codec: codec,
      bitrateKbps: kbps,
      sizeBytes: bytes ?? kbps * 1000,
      container: codec == AudioCodec.opus ? 'webm' : 'm4a',
      isSizeExact: exact,
    );

Track _track({
  required String id,
  required DateTime updatedAt,
  String title = 'Song',
  int playCount = 0,
  bool deleted = false,
  Set<String> genres = const {},
  Set<String> moods = const {},
  String artist = 'Artist',
  bool downloaded = false,
  bool favourite = false,
}) =>
    Track(
      id: id,
      title: title,
      artist: artist,
      duration: const Duration(minutes: 3),
      addedAt: DateTime.utc(2026, 1, 1),
      updatedAt: updatedAt,
      playCount: playCount,
      deleted: deleted,
      genres: genres,
      moods: moods,
      favorite: favourite,
      audio: downloaded
          ? LocalAudio(
              relativePath: '$id.webm',
              codec: AudioCodec.opus,
              bitrateKbps: 160,
              sizeBytes: 1000,
              quality: AudioQuality.high,
              downloadedAt: DateTime.utc(2026, 1, 1),
            )
          : null,
    );

void main() {
  group('AudioQuality', () {
    test('estimates size from bitrate and duration', () {
      // 160 kbps for 4 minutes = 160000 * 240 / 8 bytes, plus ~2% container.
      final bytes = AudioQuality.high.estimateBytes(const Duration(minutes: 4));
      expect(bytes, closeTo(4_896_000, 20_000));
    });

    test('high tier is meaningfully smaller than MP3 320', () {
      const duration = Duration(minutes: 4);
      final mp3_320 = 320 * 1000 * 240 ~/ 8;
      expect(AudioQuality.high.estimateBytes(duration), lessThan(mp3_320 * 0.6));
    });

    test('round trips through its id', () {
      for (final quality in AudioQuality.values) {
        expect(AudioQuality.fromId(quality.id), quality);
      }
      expect(AudioQuality.fromId('nonsense'), AudioQuality.defaultQuality);
    });
  });

  group('StreamCandidate.pickBest', () {
    test('returns null for an empty list', () {
      expect(StreamCandidate.pickBest(const [], AudioQuality.high), isNull);
    });

    test('picks the stream nearest the target bitrate', () {
      final chosen = StreamCandidate.pickBest(
        [
          _stream(codec: AudioCodec.opus, kbps: 50),
          _stream(codec: AudioCodec.opus, kbps: 160),
          _stream(codec: AudioCodec.opus, kbps: 256),
        ],
        AudioQuality.balanced,
      );
      // 96 kbps target: 160 overshoots by 64, 50 undershoots by 46 but is
      // penalised double, so 160 wins.
      expect(chosen!.bitrateKbps, 160);
    });

    test('prefers a modern codec at equal distance', () {
      final chosen = StreamCandidate.pickBest(
        [
          _stream(codec: AudioCodec.mp3, kbps: 160),
          _stream(codec: AudioCodec.opus, kbps: 160),
        ],
        AudioQuality.high,
      );
      expect(chosen!.codec, AudioCodec.opus);
    });

    test('best-available takes the highest bitrate', () {
      final chosen = StreamCandidate.pickBest(
        [
          _stream(codec: AudioCodec.opus, kbps: 50),
          _stream(codec: AudioCodec.aac, kbps: 256),
        ],
        AudioQuality.best,
      );
      expect(chosen!.bitrateKbps, 256);
    });
  });

  group('DownloadEstimate', () {
    test('accumulates exact sizes and reports them as exact', () {
      var estimate = const DownloadEstimate.empty();
      estimate = estimate.add(
        _stream(codec: AudioCodec.opus, kbps: 160, bytes: 5_000_000),
        const Duration(minutes: 4),
      );
      estimate = estimate.add(
        _stream(codec: AudioCodec.opus, kbps: 160, bytes: 3_000_000),
        const Duration(minutes: 3),
      );

      expect(estimate.trackCount, 2);
      expect(estimate.totalBytes, 8_000_000);
      expect(estimate.isExact, isTrue);
      expect(estimate.totalDuration, const Duration(minutes: 7));
      expect(estimate.formattedSize, startsWith('7.6'));
    });

    test('marks the total approximate when any size was guessed', () {
      final estimate = const DownloadEstimate.empty()
          .add(
            _stream(codec: AudioCodec.opus, kbps: 160, bytes: 5_000_000),
            const Duration(minutes: 4),
          )
          .add(
            _stream(
              codec: AudioCodec.opus,
              kbps: 160,
              bytes: 3_000_000,
              exact: false,
            ),
            const Duration(minutes: 3),
          );
      expect(estimate.isExact, isFalse);
      expect(estimate.formattedSize, startsWith('~'));
    });

    test('formats bytes across unit boundaries', () {
      expect(DownloadEstimate.formatBytes(512), '512 B');
      expect(DownloadEstimate.formatBytes(2048), '2 KB');
      expect(DownloadEstimate.formatBytes(5 * 1024 * 1024), '5.0 MB');
      expect(DownloadEstimate.formatBytes(1024 * 1024 * 1024), '1.00 GB');
    });
  });

  group('SyncMerge', () {
    final early = DateTime.utc(2026, 1, 1);
    final late_ = DateTime.utc(2026, 6, 1);

    test('newer update wins', () {
      final merged = SyncMerge.track(
        _track(id: 'a', updatedAt: early, title: 'Old'),
        _track(id: 'a', updatedAt: late_, title: 'New'),
      );
      expect(merged.title, 'New');
    });

    test('play counts take the maximum instead of clobbering', () {
      final merged = SyncMerge.track(
        _track(id: 'a', updatedAt: late_, playCount: 3),
        _track(id: 'a', updatedAt: early, playCount: 11),
      );
      expect(merged.playCount, 11);
    });

    test('a delete beats a concurrent edit at the same timestamp', () {
      final merged = SyncMerge.track(
        _track(id: 'a', updatedAt: early, deleted: true),
        _track(id: 'a', updatedAt: early, title: 'Edited'),
      );
      expect(merged.deleted, isTrue);
    });

    test('identical timestamps converge on the remote value', () {
      final merged = SyncMerge.track(
        _track(id: 'a', updatedAt: early, title: 'Local'),
        _track(id: 'a', updatedAt: early, title: 'Remote'),
      );
      expect(merged.title, 'Remote');
    });
  });

  group('LibraryQuery', () {
    final tracks = [
      _track(
        id: '1',
        updatedAt: DateTime.utc(2026),
        title: 'Midnight City',
        artist: 'M83',
        genres: {'Electronic'},
        moods: {'Dreamy'},
        downloaded: true,
      ),
      _track(
        id: '2',
        updatedAt: DateTime.utc(2026),
        title: 'Bohemian Rhapsody',
        artist: 'Queen',
        genres: {'Rock'},
        moods: {'Dramatic'},
        favourite: true,
      ),
      _track(
        id: '3',
        updatedAt: DateTime.utc(2026),
        title: 'Nightcall',
        artist: 'Kavinsky',
        genres: {'Electronic', 'Synthwave'},
        moods: {'Dark'},
        downloaded: true,
      ),
    ];

    test('empty query matches everything', () {
      expect(LibraryQuery.all.apply(tracks), hasLength(3));
    });

    test('text search covers title and artist', () {
      expect(
        const LibraryQuery(text: 'night').apply(tracks).map((t) => t.id),
        ['1', '3'],
      );
      expect(
        const LibraryQuery(text: 'queen').apply(tracks).single.id,
        '2',
      );
    });

    test('genre filters are OR within the facet', () {
      expect(
        const LibraryQuery(genres: {'Rock', 'Synthwave'})
            .apply(tracks)
            .map((t) => t.id)
            .toSet(),
        {'2', '3'},
      );
    });

    test('facets are AND across each other', () {
      expect(
        const LibraryQuery(genres: {'Electronic'}, moods: {'Dark'})
            .apply(tracks)
            .single
            .id,
        '3',
      );
    });

    test('downloaded and favourite toggles', () {
      expect(
        const LibraryQuery(downloadedOnly: true).apply(tracks), hasLength(2),);
      expect(
        const LibraryQuery(favouritesOnly: true).apply(tracks).single.id, '2',);
    });

    test('excludes tombstoned tracks', () {
      final withDeleted = [
        ...tracks,
        _track(id: '4', updatedAt: DateTime.utc(2026), deleted: true),
      ];
      expect(LibraryQuery.all.apply(withDeleted), hasLength(3));
    });

    test('sorts by title', () {
      expect(
        const LibraryQuery(sort: TrackSort.titleAsc)
            .apply(tracks)
            .map((t) => t.title),
        ['Bohemian Rhapsody', 'Midnight City', 'Nightcall'],
      );
    });

    test('toggling a facet adds then removes it', () {
      final once = LibraryQuery.all.toggleGenre('Rock');
      expect(once.genres, {'Rock'});
      expect(once.toggleGenre('Rock').genres, isEmpty);
      expect(once.activeFilterCount, 1);
    });
  });
}
