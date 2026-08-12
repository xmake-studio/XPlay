import 'package:xplay_core/xplay_core.dart';

import 'source_models.dart';

/// A place XPlay can find and download audio from.
///
/// Adding a new provider means implementing this and registering it — nothing
/// else in the app changes. That is the whole point of the interface being
/// this small.
abstract interface class TrackSource {
  /// Stable key stored in [SourceRef.provider], e.g. `youtube`.
  String get key;

  /// Name shown in the UI.
  String get displayName;

  /// Free-text search.
  ///
  /// Throws [XPlayFailure] on network or provider problems.
  Future<List<SourceTrack>> search(String query, {int limit = 20});

  /// Full details for one track, including the description used for chapters.
  Future<SourceTrack> details(SourceRef ref);

  /// Downloadable audio streams, best-quality first is not required — the
  /// caller picks with [StreamCandidate.pickBest].
  ///
  /// The returned sizes must be exact wherever the provider reports them, as
  /// that is what makes the pre-download total trustworthy.
  Future<List<StreamCandidate>> resolveStreams(SourceRef ref);

  /// Streams the bytes of [stream].
  ///
  /// The source fetches its own bytes rather than handing back a URL for
  /// someone else to GET, because reading that URL correctly is provider
  /// knowledge. On YouTube a freshly resolved URL does serve an ordinary
  /// ranged GET, but two things a generic downloader gets wrong:
  ///
  ///  * throttled streams have to be pulled in bounded chunks, or the transfer
  ///    crawls;
  ///  * a URL resolved at import time is often expired by the time the job
  ///    runs, and recovering means re-fetching the manifest rather than
  ///    failing with 403.
  ///
  /// Implementations must tolerate [stream] carrying a stale URL and recover
  /// using its [StreamCandidate.providerTag].
  Stream<List<int>> download(SourceRef ref, StreamCandidate stream);

  /// Releases any long-lived client.
  void close();
}

/// A source that can also import whole playlists or albums.
abstract interface class CollectionSource {
  /// True when this source recognises [url].
  bool handles(String url);

  /// Reads the collection behind [url].
  Future<SourceCollection> collection(String url);

  /// Releases any long-lived client.
  void close();
}

/// A source that both serves audio and reads collections.
///
/// Exists so [SourceRegistry] can name the one provider that does both without
/// naming a concrete class, which is what lets the download and import paths be
/// tested against a fake instead of the live extractor.
abstract interface class AudioSource implements TrackSource, CollectionSource {}

/// A source of lyrics.
abstract interface class LyricsSource {
  String get displayName;

  /// Best match for a known track, or null when nothing was found.
  Future<Lyrics?> find({
    required String trackId,
    required String title,
    required String artist,
    required Duration duration,
    String? album,
  });

  /// Finds tracks by a line of their lyrics.
  Future<List<LyricsMatch>> searchByText(String text, {int limit = 20});

  void close();
}

/// A source of cover art, genre and release metadata.
abstract interface class MetadataSource {
  String get displayName;

  /// Enriches what we know about a track: artwork, genre, release year.
  ///
  /// Returns null when nothing convincing was found. Never throws for a simple
  /// miss — metadata is a nice-to-have and must not fail an import.
  Future<TrackMetadata?> lookup({
    required String title,
    required String artist,
    Duration? duration,
  });

  void close();
}

/// Extra facts about a track, all optional.
class TrackMetadata {
  const TrackMetadata({
    this.album,
    this.artworkUrl,
    this.genres = const {},
    this.year,
    this.canonicalTitle,
    this.canonicalArtist,
  });

  final String? album;
  final String? artworkUrl;
  final Set<String> genres;
  final int? year;

  /// Properly capitalised title from the metadata provider, used to clean up
  /// names like `ARTIST - Song (Official Video) [HD]`.
  final String? canonicalTitle;
  final String? canonicalArtist;

  bool get isEmpty =>
      album == null &&
      artworkUrl == null &&
      genres.isEmpty &&
      year == null &&
      canonicalTitle == null;
}
