import 'package:flutter/foundation.dart';
import 'package:xplay_core/xplay_core.dart';

/// The result of pulling a real artist and title out of a video title.
@immutable
class ParsedTitle {
  const ParsedTitle({
    required this.title,
    required this.artist,
    this.featuring = const [],
    this.variant = TrackVariant.original,
  });

  final String title;
  final String artist;

  /// Artists lifted out of a `feat. X` or `ft. X` fragment.
  final List<String> featuring;

  /// Detected from words like "instrumental" or "slowed + reverb".
  final TrackVariant variant;

  @override
  String toString() => '$artist - $title'
      '${featuring.isEmpty ? '' : ' feat. ${featuring.join(', ')}'}'
      '${variant.isOriginal ? '' : ' [${variant.label}]'}';
}

/// Turns a video title into an artist and a track name.
///
/// Video titles are written for a thumbnail, not a library: they carry
/// "(Official Music Video)", "[4K]", channel branding and emoji. Left alone,
/// a library ends up full of entries like
/// `ARTIST - Song (Official Video) [HD] 🔥`. Everything here is pure string
/// work so it can be tested exhaustively against real-world titles.
abstract final class TitleParser {
  /// Parses [rawTitle], optionally using the [uploader] as a fallback artist.
  static ParsedTitle parse(String rawTitle, {String? uploader}) {
    final working = _stripNoise(_stripUrls(_stripEmoji(rawTitle)).trim());

    final variant = detectVariant(rawTitle);

    // A "- Topic" channel is YouTube's auto-generated artist channel, and its
    // name is the most reliable artist string available anywhere on the site.
    final topicArtist = _topicChannelArtist(uploader);
    if (topicArtist != null) {
      final title = _withoutFeaturing(working);
      return ParsedTitle(
        title: title.$1,
        artist: topicArtist,
        featuring: title.$2,
        variant: variant,
      );
    }

    // The artist/title split happens *before* the featured artists are lifted
    // out, and that order is the whole point. A `ft.` fragment runs to the next
    // bracket, so in "Sinatic Ft. Veela - Forever Blue" pulling it out first
    // swallows the separator and the song name with it — leaving "Sinatic",
    // no separator to split on, and the uploader's channel filed as the artist.
    // Splitting first leaves each side a self-contained name.
    final split = _splitOnSeparator(working);
    if (split != null) {
      final artist = _withoutFeaturing(split.$1);
      final title = _withoutFeaturing(split.$2);
      return ParsedTitle(
        title: title.$1,
        artist: artist.$1,
        featuring: [...artist.$2, ...title.$2],
        variant: variant,
      );
    }

    // Quoted form: Artist "Track Name"
    final quoted = _quoted.firstMatch(working);
    // Not when the quote sits inside a bracket that opened before it: in
    // `Song (From "Some Film")` the quoted part is where the song is from, and
    // reading it as the title files the song's own name as the artist.
    if (quoted != null && !_hasOpenBracket(quoted.group(1) ?? '')) {
      final artist = _withoutFeaturing(quoted.group(1) ?? '');
      final title = _withoutFeaturing(quoted.group(2) ?? '');
      if (artist.$1.isNotEmpty && title.$1.isNotEmpty) {
        return ParsedTitle(
          title: title.$1,
          artist: artist.$1,
          featuring: [...artist.$2, ...title.$2],
          variant: variant,
        );
      }
    }

    final title = _withoutFeaturing(working);
    return ParsedTitle(
      title: title.$1,
      artist: _tidy(uploader ?? '').isEmpty ? 'Unknown artist' : _tidy(uploader!),
      featuring: title.$2,
      variant: variant,
    );
  }

  /// Detects a variant from words anywhere in [text].
  ///
  /// Order matters: "slowed + reverb remix" is primarily a slowed edit, and
  /// nightcore is checked before sped-up because it is the more specific term.
  static TrackVariant detectVariant(String text) {
    final lower = text.toLowerCase();
    if (lower.contains('instrumental')) return TrackVariant.instrumental;
    if (lower.contains('nightcore')) return TrackVariant.nightcore;
    // "Chopped and screwed" is the Houston slowed style, and is a slowed
    // edit by any other name.
    if (lower.contains('slowed') ||
        lower.contains('slow + reverb') ||
        RegExp(r'\bchopped\b|\bscrewed\b').hasMatch(lower)) {
      return TrackVariant.slowed;
    }
    if (lower.contains('sped up') || lower.contains('speed up')) {
      return TrackVariant.spedUp;
    }
    if (lower.contains('acoustic')) return TrackVariant.acoustic;
    if (RegExp(r'\b(cover|rendition)\b').hasMatch(lower)) {
      return TrackVariant.cover;
    }
    if (RegExp(r'\bremix\b').hasMatch(lower)) return TrackVariant.remix;
    // What a DJ calls their version of someone else's song, when they do not
    // call it a remix. Found the hard way, matching a real chart without
    // YouTube: "Janice STFU (SPOONE Flip)", "(AMAPIANO REFIX)" and "Be By You
    // (Mister Diesel Edit)" were all read as the original and all accepted.
    if (RegExp(r'\b(flip|refix|bootleg|rework|mashup|re-?edit)\b')
        .hasMatch(lower)) {
      return TrackVariant.remix;
    }
    if (RegExp(r'\b(live|live at|live from)\b').hasMatch(lower)) {
      return TrackVariant.live;
    }
    if (lower.contains('extended')) return TrackVariant.extended;
    // Somebody's edit is their version. A radio, single or album edit is the
    // release's own shorter cut — the song as it is usually heard — and
    // stays the original.
    if (RegExp(r'\bedit\b').hasMatch(lower) &&
        !RegExp(r'\b(radio|single|album|clean|explicit|short|original|video)'
                r'\s+edit\b')
            .hasMatch(lower)) {
      return TrackVariant.remix;
    }
    return TrackVariant.original;
  }

  /// Bracketed or trailing fragments that carry no information about the song.
  static final RegExp _noiseFragment = RegExp(
    r'\s*[\(\[\{]\s*(?:'
    r'official\s*(?:music\s*)?(?:video|audio|visualizer|visualiser|lyric[s]?\s*video|lyric[s]?)?'
    r'|music\s*video|lyric[s]?\s*video|lyric[s]?|visuali[sz]er'
    r'|audio|hd|hq|full\s*hd|4k|8k|1080p?|720p?|mv|m/v'
    r'|explicit|clean|radio\s*edit|album\s*version|original\s*mix'
    r'|out\s*now|new|free\s*download|download|hq\s*audio'
    r'|with\s*lyrics|letra|legendado'
    r')\s*[\)\]\}]',
    caseSensitive: false,
  );

  /// The same fragments when they appear bare at the end, without brackets.
  static final RegExp _trailingNoise = RegExp(
    r'\s*[-–—|]\s*(?:official\s*(?:music\s*)?video|official\s*audio'
    r'|music\s*video|lyric[s]?\s*video|visuali[sz]er|audio|hd|4k)\s*$',
    caseSensitive: false,
  );

  /// The `\b` is essential: without it the `ft` alternative matches inside
  /// ordinary words — "Daft Punk" becomes "Da" featuring "Punk".
  static final RegExp _featuring = RegExp(
    r'[\(\[]?\s*\b(?:feat\.?|ft\.?|featuring)\s+([^\)\]\[\(]+)[\)\]]?',
    caseSensitive: false,
  );

  static final RegExp _quoted = RegExp(r'^(.*?)\s*["“”]([^"“”]+)["“”]');

  /// Separators that divide an artist from a title, longest first so an
  /// en-dash surrounded by spaces wins over a bare hyphen inside a word.
  static const List<String> _separators = [' - ', ' – ', ' — ', ' | ', ' ~ '];

  static (String, String)? _splitOnSeparator(String input) {
    for (final separator in _separators) {
      final index = input.indexOf(separator);
      if (index <= 0) continue;
      final left = input.substring(0, index);
      final right = input.substring(index + separator.length);
      if (left.trim().isEmpty || right.trim().isEmpty) continue;
      return (left, right);
    }
    return null;
  }

  static bool _hasOpenBracket(String text) =>
      text.lastIndexOf(RegExp(r'[(\[]')) > text.lastIndexOf(RegExp(r'[)\]]'));

  static String? _topicChannelArtist(String? uploader) {
    if (uploader == null) return null;
    final trimmed = uploader.trim();
    if (!trimmed.toLowerCase().endsWith('- topic')) return null;
    final artist = trimmed.substring(0, trimmed.length - '- topic'.length);
    final tidied = _tidy(artist);
    return tidied.isEmpty ? null : tidied;
  }

  /// Splits [input] into the text without its `feat.` fragment, and the names
  /// that fragment held.
  static (String, List<String>) _withoutFeaturing(String input) {
    final match = _featuring.firstMatch(input);
    if (match == null) return (_tidy(input), const []);
    final names = (match.group(1) ?? '')
        .split(RegExp(r',|&|\band\b', caseSensitive: false))
        .map(_tidy)
        .where((name) => name.isNotEmpty)
        .toList();
    return (_tidy(input.replaceAll(_featuring, ' ')), names);
  }

  static String _stripNoise(String input) {
    var output = input;
    // Repeat: titles routinely stack several bracketed fragments.
    for (var i = 0; i < 4; i++) {
      final next = output.replaceAll(_noiseFragment, ' ');
      if (next == output) break;
      output = next;
    }
    output = output.replaceAll(_trailingNoise, '');
    return output;
  }

  /// Removes links, and any brackets left empty by their removal.
  ///
  /// Track lists in video descriptions routinely append a download or streaming
  /// link to each line — `Artist - Song (https://soundcloud.com/…)` — and
  /// without this the URL ends up in the track title.
  static String _stripUrls(String input) => input
      .replaceAll(
        RegExp(r'(https?://\S+|www\.\S+|\S+\.(?:com|net|org|io|me)/\S+)',
            caseSensitive: false),
        '',
      )
      // Brackets that contained nothing but the link.
      .replaceAll(RegExp(r'[\(\[\{]\s*[\)\]\}]'), '')
      .replaceAll(RegExp(r'\s+'), ' ');

  static String _stripEmoji(String input) => input.replaceAll(
        RegExp(
          r'[\u{1F000}-\u{1FAFF}\u{2600}-\u{27BF}\u{FE0F}\u{2190}-\u{21FF}]',
          unicode: true,
        ),
        '',
      );

  /// Collapses whitespace and trims stray punctuation left by stripping.
  static String _tidy(String input) => input
      .replaceAll(RegExp(r'\s+'), ' ')
      .replaceAll(RegExp(r'^[\s\-–—|,:]+'), '')
      .replaceAll(RegExp(r'[\s\-–—|,:]+$'), '')
      .trim();
}
