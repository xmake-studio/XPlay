import 'package:flutter/foundation.dart';
import 'package:xplay_core/xplay_core.dart';

/// A track as a remote source describes it, before it enters the library.
///
/// Separate from [Track] on purpose: a search result has no id, no play count
/// and no local file, and modelling it as a half-built [Track] would leak that
/// emptiness into every part of the app that handles real tracks.
@immutable
class SourceTrack {
  const SourceTrack({
    required this.ref,
    required this.title,
    required this.artist,
    required this.duration,
    this.featuring = const [],
    this.album,
    this.artworkUrl,
    this.description,
    this.year,
    this.variant = TrackVariant.original,
    this.uploaderName,
    this.viewCount,
    this.addedAt,
  });

  final SourceRef ref;
  final String title;
  final String artist;

  /// Everyone else credited: the names lifted out of a `feat.` fragment.
  ///
  /// Carried rather than dropped, because they are how a guest gets a page of
  /// their own. Until this field existed the fragment was parsed correctly —
  /// cut out of the title, so the title was clean — and then the names in it
  /// were thrown away, and the library recorded one artist for a track that
  /// plainly names two.
  final List<String> featuring;

  final String? album;
  final Duration duration;
  final String? artworkUrl;

  /// Raw description text, used to find chapter timestamps.
  final String? description;

  final int? year;
  final TrackVariant variant;

  /// Channel or uploader, shown in search results to help pick the right one.
  final String? uploaderName;

  final int? viewCount;

  /// When the user added it where the list came from, if the list says.
  final DateTime? addedAt;

  SourceTrack withAddedAt(DateTime? addedAt) => SourceTrack(
        ref: ref,
        title: title,
        artist: artist,
        duration: duration,
        featuring: featuring,
        album: album,
        artworkUrl: artworkUrl,
        description: description,
        year: year,
        variant: variant,
        uploaderName: uploaderName,
        viewCount: viewCount,
        addedAt: addedAt,
      );

  /// Converts to a library [Track], generating an id and timestamps.
  Track toTrack({
    String? parentTrackId,
    Set<String> genres = const {},
    Set<String> moods = const {},
    required String id,
  }) {
    final now = DateTime.now().toUtc();
    return Track(
      id: id,
      title: title,
      artist: artist,
      additionalArtists: featuring,
      album: album,
      duration: duration,
      artworkUrl: artworkUrl,
      year: year,
      variant: variant,
      parentTrackId: parentTrackId,
      source: ref,
      genres: genres,
      moods: moods,
      addedAt: addedAt ?? now,
      updatedAt: now,
    );
  }

  @override
  String toString() => 'SourceTrack($ref, $artist - $title)';
}

/// A playlist or album as a remote source describes it.
@immutable
class SourceCollection {
  const SourceCollection({
    required this.title,
    required this.tracks,
    required this.origin,
    this.author,
    this.sourceUrl,
    this.description,
    this.artworkUrl,
  });

  final String title;
  final String? author;
  final String? description;
  final String? artworkUrl;
  final String? sourceUrl;
  final List<SourceTrack> tracks;
  final PlaylistOrigin origin;

  Duration get totalDuration =>
      tracks.fold(Duration.zero, (sum, track) => sum + track.duration);

  int get length => tracks.length;
}

/// A lyrics hit when searching by a remembered line.
@immutable
class LyricsMatch {
  const LyricsMatch({
    required this.title,
    required this.artist,
    required this.duration,
    this.album,
    this.plainText,
    this.syncedLrc,
  });

  final String title;
  final String artist;
  final String? album;
  final Duration duration;
  final String? plainText;
  final String? syncedLrc;

  bool get isSynced => syncedLrc != null && syncedLrc!.isNotEmpty;
}
