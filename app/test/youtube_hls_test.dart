import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/youtube_hls.dart';

/// A master playlist shaped like YouTube's, cut down to what is parsed.
///
/// The attribute order is the real one and is the point of the fixture:
/// YouTube writes `URI` first, where the spec's examples write `TYPE` first.
/// A parser written against the examples finds no audio at all here, and
/// "no audio renditions" is indistinguishable from a video that has none.
const _master = '''
#EXTM3U
#EXT-X-INDEPENDENT-SEGMENTS
#EXT-X-MEDIA:URI="https://manifest.googlevideo.com/api/manifest/hls_playlist/expire/1787233120/id/750c38c3/itag/233/source/youtube/sgoap/clen%3D1300631%3Bdur%3D213.15/file/index.m3u8",TYPE=AUDIO,GROUP-ID="233",NAME="English",DEFAULT=YES
#EXT-X-MEDIA:URI="https://manifest.googlevideo.com/api/manifest/hls_playlist/expire/1787233120/id/750c38c3/itag/234/source/youtube/sgoap/clen%3D3449447%3Bdur%3D213.089/file/index.m3u8",TYPE=AUDIO,GROUP-ID="234",NAME="English",DEFAULT=NO
#EXT-X-MEDIA:URI="https://manifest.googlevideo.com/api/manifest/hls_timedtext_playlist/expire/1787233120/id/750c38c3/file/index.m3u8",TYPE=SUBTITLES,GROUP-ID="vtt",NAME="English"
#EXT-X-STREAM-INF:BANDWIDTH=300694,CODECS="avc1.4D4015,mp4a.40.5",RESOLUTION=426x240,AUDIO="233"
https://manifest.googlevideo.com/api/manifest/hls_playlist/itag/229/file/index.m3u8
''';

const _media = '''
#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:6
#EXT-X-MEDIA-SEQUENCE:0
#EXT-X-PLAYLIST-TYPE:VOD
#EXTINF:5.220,
https://rr3---sn-example.googlevideo.com/videoplayback/seg/0
#EXTINF:5.201,
https://rr3---sn-example.googlevideo.com/videoplayback/seg/1
#EXT-X-ENDLIST
''';

/// Builds an ID3v2 tag of [payload] bytes, plus [trailing] bytes after it.
Uint8List _withId3(int payload, List<int> trailing, {bool footer = false}) {
  final size = payload;
  return Uint8List.fromList([
    0x49, 0x44, 0x33, // "ID3"
    0x03, 0x00, // version
    footer ? 0x10 : 0x00, // flags
    // Synchsafe length: seven bits per byte.
    (size >> 21) & 0x7F,
    (size >> 14) & 0x7F,
    (size >> 7) & 0x7F,
    size & 0x7F,
    ...List.filled(size, 0),
    if (footer) ...List.filled(10, 0),
    ...trailing,
  ]);
}

void main() {
  group('parseAudioRenditions', () {
    test('finds audio renditions despite URI coming first', () {
      final found = parseAudioRenditions(_master);
      expect(found, hasLength(2));
      expect(found.map((r) => r.itag), ['233', '234']);
    });

    test('reads the exact length and runtime out of sgoap', () {
      final found = parseAudioRenditions(_master);
      expect(found[0].sizeBytes, 1300631);
      expect(found[0].duration, const Duration(milliseconds: 213150));
      expect(found[1].sizeBytes, 3449447);
      expect(found[1].duration, const Duration(milliseconds: 213089));
    });

    test('derives a bitrate from them', () {
      final found = parseAudioRenditions(_master);
      // 3449447 bytes over 213.089 s is about 129 kbps.
      expect(found[1].bitrateKbps, closeTo(129, 2));
    });

    test('ignores subtitles and video variants', () {
      final found = parseAudioRenditions(_master);
      expect(
        found.every((r) => !r.playlistUrl.contains('timedtext')),
        isTrue,
      );
      expect(found.every((r) => r.itag != '229'), isTrue);
    });

    test('returns nothing for a playlist with no audio', () {
      expect(parseAudioRenditions('#EXTM3U\n'), isEmpty);
    });
  });

  group('parseSegments', () {
    test('keeps the URLs in order and drops the tags', () {
      expect(parseSegments(_media), [
        'https://rr3---sn-example.googlevideo.com/videoplayback/seg/0',
        'https://rr3---sn-example.googlevideo.com/videoplayback/seg/1',
      ]);
    });

    test('returns nothing for an empty playlist', () {
      expect(parseSegments('#EXTM3U\n#EXT-X-ENDLIST\n'), isEmpty);
    });
  });

  group('id3Length', () {
    test('decodes a synchsafe length', () {
      // 0x7F in the lowest byte is 127, not a byte with the top bit set.
      expect(id3Length(_withId3(127, const [0xFF, 0xF1])), 10 + 127);
    });

    test('decodes a length that spans two synchsafe bytes', () {
      // 200 needs eight bits, so a naive big-endian read gets this wrong.
      expect(id3Length(_withId3(200, const [0xFF, 0xF1])), 10 + 200);
    });

    test('counts a footer when the flag is set', () {
      expect(
        id3Length(_withId3(63, const [0xFF, 0xF1], footer: true)),
        10 + 63 + 10,
      );
    });

    test('is zero when there is no tag', () {
      expect(id3Length(const [0xFF, 0xF1, 0x50, 0x80]), 0);
    });

    test('is zero for a malformed synchsafe length', () {
      final bad = Uint8List.fromList([
        0x49, 0x44, 0x33, 0x03, 0x00, 0x00,
        0x00, 0x00, 0x80, 0x00, // top bit set: not synchsafe
      ]);
      expect(id3Length(bad), 0);
    });

    test('is zero for something far too short to be a tag', () {
      expect(id3Length(const [0x49, 0x44]), 0);
    });
  });

  group('stripId3', () {
    test('removes the tag and leaves the audio on a frame boundary', () {
      final stripped = stripId3(_withId3(63, const [0xFF, 0xF1, 0x50, 0x80]));
      expect(stripped, [0xFF, 0xF1, 0x50, 0x80]);
      expect(looksLikeAdts(stripped), isTrue);
    });

    test('leaves a tagless segment alone', () {
      final raw = Uint8List.fromList(const [0xFF, 0xF1, 0x50, 0x80]);
      expect(stripId3(raw), same(raw));
    });

    test('yields nothing when the tag is the whole segment', () {
      expect(stripId3(_withId3(32, const [])), isEmpty);
    });
  });

  group('shape checks', () {
    test('tells ADTS from a transport stream', () {
      expect(looksLikeAdts(const [0xFF, 0xF1]), isTrue);
      expect(looksLikeAdts(const [0x47, 0x40]), isFalse);
      expect(looksLikeTransportStream(const [0x47, 0x40]), isTrue);
      expect(looksLikeTransportStream(const [0xFF, 0xF1]), isFalse);
    });

    test('does not mistake a half-byte match for a sync word', () {
      // 0xFF followed by a byte whose top four bits are not all set.
      expect(looksLikeAdts(const [0xFF, 0x0F]), isFalse);
    });

    test('handles empty input', () {
      expect(looksLikeAdts(const []), isFalse);
      expect(looksLikeTransportStream(const []), isFalse);
    });
  });
}
