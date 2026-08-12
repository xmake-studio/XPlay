/// Turns a library title and artist into the strings a metadata service will
/// actually match on.
///
/// [TitleParser] cleans a video title enough to be a good library entry, and
/// deliberately stops there: `love me (++ baeldorf)` is part of the song's
/// name and throwing it away would be wrong. A lookup wants the opposite
/// trade-off. LRCLIB and Deezer both match on the literal string, and both
/// return *nothing at all* for a title carrying a qualifier they do not know:
///
/// ```
/// /api/get?track_name=Never Gonna Give You Up [4K Remaster]  -> 404
/// /api/get?track_name=Never Gonna Give You Up                -> the lyrics
/// ```
///
/// That is why lyrics and cover art went missing for tracks whose titles are
/// perfectly readable — including, famously, the rickroll, whose official
/// upload is titled `... (Official Video) [4K Remaster]`. `(Official Video)`
/// was stripped at import; `[4K Remaster]` was not, and one leftover bracket
/// is enough to miss every time.
///
/// Nothing here is destructive: these strings are only ever used to *ask* a
/// service, never stored. So the variants are tried from the most faithful to
/// the most aggressive, and the first that answers wins.
abstract final class SearchTerms {
  /// Title variants to try, most faithful first, without duplicates.
  ///
  /// Always non-empty, and the first entry is always [title] itself so an
  /// exact match still costs exactly one request.
  static List<String> titleVariants(String title) => _distinct([
        title,
        stripQualifiers(title),
        stripFeaturing(stripQualifiers(title)),
        _beforeDash(stripFeaturing(stripQualifiers(title))),
      ]);

  /// Artist variants to try, most faithful first.
  static List<String> artistVariants(String artist) => _distinct([
        artist,
        cleanArtist(artist),
        _primaryArtist(cleanArtist(artist)),
      ]);

  /// Removes bracketed qualifiers and trailing decoration.
  ///
  /// `Song (Remastered 2011) [4K]` becomes `Song`. A bracketed fragment is
  /// dropped whether or not it is one of the phrases anybody thought to list,
  /// because a lookup that ignores a genuine subtitle still finds the song,
  /// while one that keeps a stray `[4K Remaster]` finds nothing.
  static String stripQualifiers(String title) {
    var working = title;
    // Repeat: titles stack several brackets, and removing the outer one can
    // expose the next.
    for (var i = 0; i < 4; i++) {
      final next = working.replaceAll(_bracketed, ' ');
      if (next == working) break;
      working = next;
    }
    working = working.replaceAll(_trailingQualifier, '');
    return _tidy(working);
  }

  /// Removes a `feat. X` fragment, bracketed or bare.
  static String stripFeaturing(String title) =>
      _tidy(title.replaceAll(_featuring, ' '));

  /// Cleans a channel name into something resembling an artist.
  ///
  /// YouTube artists are published as `RickAstleyVEVO`, `Kavinsky - Topic` and
  /// `Some Band Official`, none of which a music database has ever heard of.
  static String cleanArtist(String artist) {
    var working = artist.trim();

    final topic = RegExp(r'\s*-\s*topic\s*$', caseSensitive: false);
    working = working.replaceAll(topic, '');

    // VEVO is glued to the name with no separator: `RickAstleyVEVO`.
    working = working.replaceAll(RegExp('vevo\$', caseSensitive: false), '');

    working = working.replaceAll(
      RegExp(
        r'\s*[-–—|]?\s*\b(?:official(?:\s*(?:channel|music|videos?|audio))?'
        r'|music|records|recordings|tv|hd)\b\s*$',
        caseSensitive: false,
      ),
      '',
    );

    working = _tidy(stripQualifiers(working));
    return working.isEmpty ? artist.trim() : working;
  }

  /// The first of several artists: `A, B & C` becomes `A`.
  ///
  /// Databases index a collaboration under one primary name far more often
  /// than under the whole list.
  static String _primaryArtist(String artist) {
    final split = artist.split(RegExp(r'\s*(?:,|&|\bx\b|\bft\.?\b|\bfeat\.?\b)\s*',
        caseSensitive: false));
    final first = _tidy(split.first);
    return first.isEmpty ? artist : first;
  }

  /// Everything before a ` - `, for titles that kept an `Artist - Song` shape
  /// in the title field because the split failed upstream.
  static String _beforeDash(String title) {
    final index = title.indexOf(' - ');
    if (index <= 0) return title;
    final right = _tidy(title.substring(index + 3));
    return right.isEmpty ? title : right;
  }

  static final RegExp _bracketed = RegExp(r'\s*[\(\[\{][^\)\]\}]*[\)\]\}]\s*');

  /// Bare trailing decoration: `Song - Official Video`, `Song | 4K`.
  static final RegExp _trailingQualifier = RegExp(
    r'\s*[-–—|]\s*(?:official[\w\s]*|music\s*video|lyrics?(?:\s*video)?'
    r'|visuali[sz]er|audio|hd|hq|4k|8k|60\s*fps|remaster(?:ed)?[\w\s]*)\s*$',
    caseSensitive: false,
  );

  static final RegExp _featuring = RegExp(
    r'[\(\[]?\s*\b(?:feat\.?|ft\.?|featuring|with)\s+[^\)\]\[\(]*[\)\]]?',
    caseSensitive: false,
  );

  static String _tidy(String input) => input
      .replaceAll(RegExp(r'\s+'), ' ')
      .replaceAll(RegExp(r'^[\s\-–—|,:]+'), '')
      .replaceAll(RegExp(r'[\s\-–—|,:]+$'), '')
      .trim();

  /// Keeps order, drops blanks and repeats.
  static List<String> _distinct(List<String> values) {
    final seen = <String>{};
    final result = <String>[];
    for (final value in values) {
      final trimmed = value.trim();
      if (trimmed.isEmpty) continue;
      if (seen.add(trimmed.toLowerCase())) result.add(trimmed);
    }
    return result;
  }
}
