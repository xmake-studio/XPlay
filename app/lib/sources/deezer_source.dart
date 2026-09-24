import '../core/app_log.dart';
import '../core/ids.dart';
import 'http_json.dart';
import 'search_terms.dart';
import 'track_source.dart';

/// Cover art, album and genre from Deezer's public catalogue API.
///
/// No key, no account, and it covers commercial music well. It is used only to
/// enrich what a download already gave us, so every failure here is soft: a
/// track with no cover art is still a perfectly good track.
///
/// Deezer's search is literal in the same way LRCLIB's is: a title that kept a
/// qualifier from its video upload returns `{"data":[],"total":0}` from both
/// the strict field query *and* the loose one, so a leftover `[4K Remaster]`
/// cost a track its cover art as surely as it cost it its lyrics. Each query
/// shape is therefore tried against progressively cleaner terms.
class DeezerSource implements MetadataSource {
  DeezerSource({JsonHttp? http})
      : _http = http ?? JsonHttp(serviceName: 'Deezer', forbiddenRetries: 3);

  final JsonHttp _http;

  static const String _tag = 'deezer';
  static const String _host = 'api.deezer.com';

  @override
  String get displayName => 'Deezer';

  /// How many query shapes one lookup may try before giving up.
  ///
  /// Cover art is a nicety fetched in the background for every download, so
  /// this is bounded rather than exhaustive: three round trips for a miss is
  /// already the worst case worth paying.
  static const int _maxQueries = 3;

  @override
  Future<TrackMetadata?> lookup({
    required String title,
    required String artist,
    Duration? duration,
  }) async {
    try {
      for (final query in _queriesFor(title, artist)) {
        final json = await _http.getObject(
          Uri.https(_host, '/search', {'q': query, 'limit': '5'}),
        );

        final data = json?['data'];
        if (data is! List || data.isEmpty) continue;

        // Scored against the *original* title and artist: the query was
        // loosened to get an answer, not to lower the bar for accepting one.
        final best =
            _pickBest(data, title: title, artist: artist, duration: duration);
        if (best != null) return _toMetadata(best);
      }
      return null;
    } on Object catch (error) {
      // Metadata is optional. Never let it break an import.
      log.warn(_tag, 'metadata lookup failed for $artist - $title', error);
      return null;
    }
  }

  /// Search strings to try, most precise first.
  ///
  /// The field-qualified form comes first because it never returns the wrong
  /// song; the loose forms come after because the strict one misses on any
  /// punctuation difference at all.
  static List<String> _queriesFor(String title, String artist) {
    final titles = SearchTerms.titleVariants(title);
    final artists = SearchTerms.artistVariants(artist);
    final cleanTitle = titles.last;
    final cleanArtist = artists.last;

    final candidates = [
      'artist:"$artist" track:"$title"',
      if (cleanTitle != title || cleanArtist != artist)
        'artist:"$cleanArtist" track:"$cleanTitle"',
      '$cleanArtist $cleanTitle',
      cleanTitle,
    ];

    final seen = <String>{};
    return [
      for (final candidate in candidates)
        if (candidate.trim().isNotEmpty && seen.add(candidate)) candidate,
    ].take(_maxQueries).toList();
  }

  /// Chooses the result whose title, artist and length agree best.
  ///
  /// Matching on normalised strings matters: Deezer writes `Don't Stop Me Now`
  /// where a video title might have `Dont Stop Me Now`, and a naive equality
  /// check would reject a perfect match.
  Map<String, Object?>? _pickBest(
    List<Object?> results, {
    required String title,
    required String artist,
    Duration? duration,
  }) {
    final wantedTitle = Ids.matchKey(title);
    final wantedArtist = Ids.matchKey(artist);

    // Nothing left to compare on. A title that reduces to nothing — a track
    // named only in emoji or in a script the key cannot represent — would
    // otherwise equal every candidate's key exactly and take the first result
    // Deezer happened to return, which is how a track ends up wearing a
    // stranger's album art. Better no cover than the wrong one.
    if (wantedTitle.isEmpty) return null;

    Map<String, Object?>? best;
    var bestScore = 0;

    for (final raw in results) {
      if (raw is! Map) continue;
      final candidate = raw.cast<String, Object?>();

      final candidateTitle = Ids.matchKey(candidate['title'] as String? ?? '');
      final candidateArtist = Ids.matchKey(
        ((candidate['artist'] as Map?)?['name'] as String?) ?? '',
      );

      // The artist has a veto. A song title on its own is not identifying:
      // "Murder In My Mind" is Kordhell's, and it is also the name of a track
      // by a chiptune cover channel whose length happens to be within three
      // seconds of it — which is how a phonk track ended up wearing "8 Bit
      // Arcade" album art. Title and duration alone used to clear the bar, so
      // any cover, karaoke or 8-bit rendition that charted first won.
      final artistScore = _artistScore(candidateArtist, wantedArtist);
      if (artistScore == 0 && wantedArtist.isNotEmpty) continue;

      var score = artistScore;
      if (candidateTitle == wantedTitle) {
        score += 50;
      } else if (candidateTitle.contains(wantedTitle) ||
          wantedTitle.contains(candidateTitle)) {
        score += 25;
      }

      if (duration != null && duration.inSeconds > 0) {
        final candidateSeconds = (candidate['duration'] as num?)?.toInt() ?? 0;
        final delta = (candidateSeconds - duration.inSeconds).abs();
        if (delta <= 3) {
          score += 25;
        } else if (delta <= 10) {
          score += 10;
        } else if (delta > 30) {
          score -= 20;
        }
      }

      if (score > bestScore) {
        bestScore = score;
        best = candidate;
      }
    }

    // Require a real match rather than the least-bad one, or every track ends
    // up with the cover art of something unrelated.
    return bestScore >= 55 ? best : null;
  }

  /// How well two artist names agree, or 0 when they do not agree at all.
  ///
  /// Substring containment covers "Kordhell" against "KORDHELL & Someone";
  /// word overlap covers the reverse, where the catalogue lists one name and
  /// the video title listed three. Anything with no word in common scores zero,
  /// which this file treats as a rejection rather than a low score.
  static int _artistScore(String candidate, String wanted) {
    if (wanted.isEmpty || candidate.isEmpty) return 0;
    if (candidate == wanted) return 40;
    if (candidate.contains(wanted) || wanted.contains(candidate)) return 20;

    final wantedWords = wanted.split(' ').where((w) => w.length > 2).toSet();
    if (wantedWords.isEmpty) return 0;
    final candidateWords = candidate.split(' ').toSet();
    final hits = wantedWords.where(candidateWords.contains).length;
    return hits == 0 ? 0 : (18 * hits / wantedWords.length).round();
  }

  Future<TrackMetadata> _toMetadata(Map<String, Object?> json) async {
    final album = json['album'] as Map?;
    final artist = json['artist'] as Map?;

    return TrackMetadata(
      album: album?['title'] as String?,
      artworkUrl: (album?['cover_xl'] ?? album?['cover_big']) as String?,
      canonicalTitle: json['title'] as String?,
      canonicalArtist: artist?['name'] as String?,
      genres: await _genresFor(album?['id']),
      year: _yearOf(json['release_date'] as String?),
    );
  }

  /// Deezer only exposes genre on the album, so this is a second request.
  Future<Set<String>> _genresFor(Object? albumId) async {
    if (albumId == null) return const {};
    try {
      final album = await _http.getObject(
        Uri.https(_host, '/album/$albumId'),
      );
      final genres = (album?['genres'] as Map?)?['data'];
      if (genres is! List) return const {};
      return {
        for (final genre in genres)
          if (genre is Map && genre['name'] is String) genre['name']! as String,
      };
    } on Object catch (error) {
      log.debug(_tag, 'genre lookup failed: $error');
      return const {};
    }
  }

  static int? _yearOf(String? releaseDate) {
    if (releaseDate == null || releaseDate.length < 4) return null;
    return int.tryParse(releaseDate.substring(0, 4));
  }

  @override
  void close() => _http.close();
}
