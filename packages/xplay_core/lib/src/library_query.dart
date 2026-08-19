import 'package:meta/meta.dart';

import 'text_search.dart';
import 'track.dart';

/// Ordering options for library views.
enum TrackSort {
  recentlyAdded('Recently added'),
  titleAsc('Title A-Z'),
  artistAsc('Artist A-Z'),
  albumAsc('Album A-Z'),
  recentlyPlayed('Recently played'),
  mostPlayed('Most played'),
  longest('Longest first'),
  shortest('Shortest first');

  const TrackSort(this.label);

  final String label;

  static TrackSort fromName(String? name) => TrackSort.values.firstWhere(
        (sort) => sort.name == name,
        orElse: () => TrackSort.recentlyAdded,
      );
}

/// A declarative description of "which tracks am I looking at".
///
/// The same object drives both the in-memory filter used for small result sets
/// and the SQL builder in the data layer, so the two can never drift apart in
/// behaviour. [matches] is the reference implementation.
@immutable
class LibraryQuery {
  const LibraryQuery({
    this.text = '',
    this.genres = const {},
    this.moods = const {},
    this.artists = const {},
    this.variants = const {},
    this.downloadedOnly = false,
    this.favouritesOnly = false,
    this.sort = TrackSort.recentlyAdded,
  });

  static const LibraryQuery all = LibraryQuery();

  /// Free-text search across title, artist and album.
  final String text;

  /// Selected filters. Empty means "no constraint"; multiple values within one
  /// set are OR-ed, and the sets are AND-ed together.
  final Set<String> genres;
  final Set<String> moods;
  final Set<String> artists;
  final Set<TrackVariant> variants;

  final bool downloadedOnly;
  final bool favouritesOnly;

  final TrackSort sort;

  bool get hasFilters =>
      text.trim().isNotEmpty ||
      genres.isNotEmpty ||
      moods.isNotEmpty ||
      artists.isNotEmpty ||
      variants.isNotEmpty ||
      downloadedOnly ||
      favouritesOnly;

  /// Number of active filter chips, for the "Filters (3)" badge.
  int get activeFilterCount =>
      genres.length +
      moods.length +
      artists.length +
      variants.length +
      (downloadedOnly ? 1 : 0) +
      (favouritesOnly ? 1 : 0);

  bool matches(Track track) {
    if (track.deleted) return false;
    if (downloadedOnly && !track.isDownloaded) return false;
    if (favouritesOnly && !track.favorite) return false;

    if (genres.isNotEmpty && !_intersectsIgnoringCase(track.genres, genres)) {
      return false;
    }
    if (moods.isNotEmpty && !_intersectsIgnoringCase(track.moods, moods)) {
      return false;
    }
    if (artists.isNotEmpty) {
      final trackArtists = {
        track.artist.toLowerCase(),
        ...track.additionalArtists.map((a) => a.toLowerCase()),
      };
      if (!artists.any((a) => trackArtists.contains(a.toLowerCase()))) {
        return false;
      }
    }
    if (variants.isNotEmpty && !variants.contains(track.variant)) return false;

    // Folded, not merely lowercased, and on both sides — see [TextSearch.fold].
    // This is the same comparison the SQL builder makes, which is what keeps a
    // filtered playlist and the library from disagreeing about a word.
    final needle = TextSearch.fold(text.trim());
    if (needle.isEmpty) return true;
    return TextSearch.fold(track.title).contains(needle) ||
        TextSearch.fold(track.artist).contains(needle) ||
        TextSearch.fold(track.album ?? '').contains(needle) ||
        track.additionalArtists
            .any((a) => TextSearch.fold(a).contains(needle));
  }

  /// Filters and sorts [tracks].
  List<Track> apply(Iterable<Track> tracks) {
    final result = tracks.where(matches).toList();
    result.sort(comparator);
    return result;
  }

  /// Ordering for [sort].
  ///
  /// Every ordering ends in a tie-break on title, and the data layer's SQL
  /// carries the identical tie-break. Without one, two tracks that compare
  /// equal fall back to whatever order they happened to arrive in — insertion
  /// order in memory, the query planner's choice in SQLite — so the same
  /// library renders in two different orders depending on which path produced
  /// the list, and a list can reshuffle itself on an unrelated rebuild.
  Comparator<Track> get comparator => switch (sort) {
        TrackSort.recentlyAdded => (a, b) =>
            _then(b.addedAt.compareTo(a.addedAt), a, b),
        TrackSort.titleAsc => (a, b) {
            final byTitle = _ci(a.title, b.title);
            return byTitle != 0 ? byTitle : _ci(a.artist, b.artist);
          },
        TrackSort.artistAsc => (a, b) {
            final byArtist = _ci(a.artist, b.artist);
            return byArtist != 0 ? byArtist : _ci(a.title, b.title);
          },
        TrackSort.albumAsc => (a, b) {
            final byAlbum = _ci(a.album ?? '', b.album ?? '');
            if (byAlbum != 0) return byAlbum;
            final byNumber = (a.trackNumber ?? 0).compareTo(b.trackNumber ?? 0);
            return _then(byNumber, a, b);
          },
        TrackSort.recentlyPlayed => (a, b) {
            final aPlayed = a.lastPlayedAt;
            final bPlayed = b.lastPlayedAt;
            if (aPlayed == null && bPlayed != null) return 1;
            if (aPlayed != null && bPlayed == null) return -1;
            final byPlayed =
                aPlayed == null ? 0 : bPlayed!.compareTo(aPlayed);
            return _then(byPlayed, a, b);
          },
        TrackSort.mostPlayed => (a, b) =>
            _then(b.playCount.compareTo(a.playCount), a, b),
        TrackSort.longest => (a, b) =>
            _then(b.duration.compareTo(a.duration), a, b),
        TrackSort.shortest => (a, b) =>
            _then(a.duration.compareTo(b.duration), a, b),
      };

  /// Falls back to title order when [primary] found no difference.
  static int _then(int primary, Track a, Track b) =>
      primary != 0 ? primary : _ci(a.title, b.title);

  LibraryQuery copyWith({
    String? text,
    Set<String>? genres,
    Set<String>? moods,
    Set<String>? artists,
    Set<TrackVariant>? variants,
    bool? downloadedOnly,
    bool? favouritesOnly,
    TrackSort? sort,
  }) =>
      LibraryQuery(
        text: text ?? this.text,
        genres: genres ?? this.genres,
        moods: moods ?? this.moods,
        artists: artists ?? this.artists,
        variants: variants ?? this.variants,
        downloadedOnly: downloadedOnly ?? this.downloadedOnly,
        favouritesOnly: favouritesOnly ?? this.favouritesOnly,
        sort: sort ?? this.sort,
      );

  /// Adds or removes [value] from the named facet. Used by filter chips.
  LibraryQuery toggleGenre(String value) =>
      copyWith(genres: _toggle(genres, value));

  LibraryQuery toggleMood(String value) => copyWith(moods: _toggle(moods, value));

  LibraryQuery toggleArtist(String value) =>
      copyWith(artists: _toggle(artists, value));

  LibraryQuery toggleVariant(TrackVariant value) => copyWith(
        variants: variants.contains(value)
            ? ({...variants}..remove(value))
            : {...variants, value},
      );

  LibraryQuery cleared() => LibraryQuery(sort: sort);

  static Set<String> _toggle(Set<String> set, String value) =>
      set.contains(value) ? ({...set}..remove(value)) : {...set, value};

  static bool _intersectsIgnoringCase(Set<String> a, Set<String> b) {
    if (a.isEmpty) return false;
    final lowered = a.map((value) => value.toLowerCase()).toSet();
    return b.any((value) => lowered.contains(value.toLowerCase()));
  }

  static int _ci(String a, String b) => a.toLowerCase().compareTo(b.toLowerCase());

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is LibraryQuery &&
          other.text == text &&
          other.sort == sort &&
          other.downloadedOnly == downloadedOnly &&
          other.favouritesOnly == favouritesOnly &&
          _sameSet(other.genres, genres) &&
          _sameSet(other.moods, moods) &&
          _sameSet(other.artists, artists) &&
          _sameSet(other.variants, variants));

  @override
  int get hashCode => Object.hash(
        text,
        sort,
        downloadedOnly,
        favouritesOnly,
        Object.hashAllUnordered(genres),
        Object.hashAllUnordered(moods),
        Object.hashAllUnordered(artists),
        Object.hashAllUnordered(variants),
      );

  static bool _sameSet<T>(Set<T> a, Set<T> b) =>
      a.length == b.length && a.containsAll(b);
}

/// A facet value with how many tracks carry it, for filter chips that show
/// counts and hide themselves when empty.
@immutable
class FacetCount {
  const FacetCount({required this.value, required this.count});

  final String value;
  final int count;

  @override
  String toString() => '$value ($count)';
}

/// The moods XPlay suggests. Users can type their own; these just seed the UI
/// and the auto-tagger.
const List<String> suggestedMoods = [
  'Energetic',
  'Chill',
  'Melancholic',
  'Happy',
  'Dark',
  'Romantic',
  'Aggressive',
  'Dreamy',
  'Focus',
  'Nostalgic',
  'Uplifting',
  'Sleep',
];
