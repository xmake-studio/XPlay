/// YouTube's HLS audio renditions: parsing, and the one transform their
/// segments need before they concatenate into a playable file.
///
/// ## Why this exists
///
/// Everything here is a response to one measurement. YouTube serves its
/// ordinary progressive stream URLs — the `videoplayback` links with an itag
/// and a content length — under a hard budget when it has decided a network
/// has not proved itself: the first 1,048,576 bytes are served and every byte
/// past that is refused with HTTP 403. It is a property of the *address*, not
/// of the video, the client or the caller. Measured on 2026-08-20 the refusal
/// survived a fresh client version, a correctly bound proof-of-origin token,
/// being fetched from youtube.com's own page context, and yt-dlp with a
/// working JavaScript runtime. Videos whose audio happens to be under a
/// megabyte download fine, which is exactly what makes the bug so confusing to
/// report: short clips work and songs do not.
///
/// The HLS renditions are not under that budget. They are the same audio, cut
/// into a few dozen segments of a few hundred kilobytes, each its own URL, and
/// they transfer whole and at full speed from the same refused address — the
/// first complete download this connection produced was 3.48 MB in 2.8
/// seconds through this path, at a moment when every progressive URL for the
/// same video was refusing byte 1,048,577.
///
/// So this is not a fallback in the sense of "worse but better than nothing".
/// It is the route that works when the direct one is closed, and the only
/// thing it costs is the codec: the renditions are AAC where the progressive
/// list also offers Opus.
///
/// ## What the segments actually are
///
/// Despite arriving through a playlist of `.ts`-shaped URLs, YouTube's
/// audio-only segments are not MPEG-TS. Each one is a short ID3v2 tag followed
/// by raw ADTS AAC frames. That is a happy accident for this app's no-ffmpeg
/// rule: strip the tag from each segment and the concatenation is a valid,
/// untranscoded `.aac` file that any player opens. There is nothing to demux
/// and nothing to re-encode.
///
/// The tags are also why a naive concatenation is a few kilobytes larger than
/// the length YouTube reports: 38 segments of one song carried 26,241 bytes of
/// ID3 between them. Stripping them lands on the reported length exactly,
/// which is what lets these candidates keep [StreamCandidate.isSizeExact].
library;

import 'dart:typed_data';

/// One audio-only rendition offered by a master playlist.
class HlsAudioRendition {
  const HlsAudioRendition({
    required this.itag,
    required this.playlistUrl,
    this.sizeBytes,
    this.duration,
  });

  /// YouTube's format id, e.g. `233` (HE-AAC, ~48 kbps) or `234` (AAC-LC,
  /// ~128 kbps). Kept as a string because it only ever travels as one.
  final String itag;

  /// The media playlist for this rendition — a list of segment URLs, fetched
  /// separately.
  final String playlistUrl;

  /// Exact audio byte count, when the URL declared one.
  final int? sizeBytes;

  final Duration? duration;

  /// Average bitrate in kbps, or null when the size or duration is missing.
  int? get bitrateKbps {
    final bytes = sizeBytes;
    final seconds = duration?.inMilliseconds;
    if (bytes == null || seconds == null || seconds <= 0) return null;
    return (bytes * 8 / seconds).round();
  }

  @override
  String toString() => 'HlsAudioRendition(itag=$itag, '
      '${sizeBytes ?? '?'} bytes, ${duration ?? '?'})';
}

/// Reads the audio-only renditions out of an HLS master playlist.
///
/// Audio renditions are declared as `#EXT-X-MEDIA:TYPE=AUDIO` lines, and the
/// video variants below them reference one by group id. Only the `EXT-X-MEDIA`
/// lines matter here: a variant is video with audio muxed into it, which is
/// several times the size for the same song.
///
/// The attributes are matched by name rather than by position. YouTube writes
/// `URI` first, which is unusual enough that a parser written against the
/// spec's example ordering finds nothing at all — and finding nothing looks
/// identical to a video that has no audio rendition.
List<HlsAudioRendition> parseAudioRenditions(String masterPlaylist) {
  final out = <HlsAudioRendition>[];
  for (final line in masterPlaylist.split('\n')) {
    final trimmed = line.trim();
    if (!trimmed.startsWith('#EXT-X-MEDIA:')) continue;
    if (!trimmed.contains('TYPE=AUDIO')) continue;

    final uri = RegExp(r'URI="([^"]+)"').firstMatch(trimmed)?.group(1);
    if (uri == null) continue;

    out.add(
      HlsAudioRendition(
        itag: RegExp(r'/itag/(\d+)').firstMatch(uri)?.group(1) ?? '?',
        playlistUrl: uri,
        sizeBytes: _sgoapInt(uri, 'clen'),
        duration: _sgoapDuration(uri),
      ),
    );
  }
  return out;
}

/// The exact length and runtime YouTube stapled into the playlist URL.
///
/// They travel in a path segment named `sgoap`, percent-encoded, as
/// `clen=<bytes>;dur=<seconds>`. Reading them here is what lets the download
/// screen show a real total before a single segment has been fetched — the
/// media playlist itself declares neither.
int? _sgoapInt(String url, String key) {
  final raw = _sgoap(url);
  if (raw == null) return null;
  return int.tryParse(
    RegExp('$key=(\\d+)').firstMatch(raw)?.group(1) ?? '',
  );
}

Duration? _sgoapDuration(String url) {
  final raw = _sgoap(url);
  if (raw == null) return null;
  final seconds = double.tryParse(
    RegExp(r'dur=([\d.]+)').firstMatch(raw)?.group(1) ?? '',
  );
  if (seconds == null) return null;
  return Duration(milliseconds: (seconds * 1000).round());
}

String? _sgoap(String url) {
  final match = RegExp(r'/sgoap/([^/]+)').firstMatch(url);
  if (match == null) return null;
  return Uri.decodeComponent(match.group(1)!);
}

/// Segment URLs from a media playlist, in order.
///
/// Everything that is not a comment, a tag or blank is a segment. YouTube
/// writes absolute URLs, so there is no base to resolve against.
List<String> parseSegments(String mediaPlaylist) => [
      for (final line in mediaPlaylist.split('\n'))
        if (line.trim().isNotEmpty && !line.trim().startsWith('#')) line.trim(),
    ];

/// How many bytes of ID3v2 tag [bytes] opens with, or zero if it does not.
///
/// The header is `ID3`, two version bytes, one flags byte and four
/// "synchsafe" length bytes — synchsafe meaning the top bit of each is always
/// clear, so the length is seven bits per byte rather than eight. Reading it
/// as a plain big-endian integer is the classic bug here and yields a length
/// roughly twice too large, which silently eats the first audio frames.
///
/// Bit 4 of the flags marks a footer, which is a further ten bytes.
int id3Length(List<int> bytes) {
  if (bytes.length < 10) return 0;
  if (bytes[0] != 0x49 || bytes[1] != 0x44 || bytes[2] != 0x33) return 0;

  // A synchsafe byte with its top bit set is not synchsafe, so the tag is
  // malformed and trusting the length would be worse than ignoring it.
  for (var i = 6; i < 10; i++) {
    if (bytes[i] & 0x80 != 0) return 0;
  }

  final size = (bytes[6] << 21) | (bytes[7] << 14) | (bytes[8] << 7) | bytes[9];
  final hasFooter = bytes[5] & 0x10 != 0;
  return 10 + size + (hasFooter ? 10 : 0);
}

/// [segment] with any leading ID3v2 tag removed.
///
/// Returns the segment unchanged when there is no tag, and an empty list when
/// the tag claims to be the whole segment — which would otherwise index past
/// the end.
Uint8List stripId3(Uint8List segment) {
  final length = id3Length(segment);
  if (length <= 0) return segment;
  if (length >= segment.length) return Uint8List(0);
  return Uint8List.sublistView(segment, length);
}

/// Whether [bytes] begins with an ADTS AAC frame header.
///
/// Twelve set sync bits, which is `0xFF` followed by a byte whose top four
/// bits are set. Used to check the assumption this file rests on — that the
/// segments are a raw AAC elementary stream — rather than to parse anything.
bool looksLikeAdts(List<int> bytes) =>
    bytes.length >= 2 && bytes[0] == 0xFF && (bytes[1] & 0xF0) == 0xF0;

/// Whether [bytes] begins with an MPEG-TS packet.
///
/// Not what YouTube serves for these renditions today, and worth telling apart
/// from ADTS anyway: a transport stream would need demuxing rather than
/// concatenating, and quietly appending it to a `.aac` file would produce
/// something that looks downloaded and plays as noise.
bool looksLikeTransportStream(List<int> bytes) =>
    bytes.isNotEmpty && bytes[0] == 0x47;
