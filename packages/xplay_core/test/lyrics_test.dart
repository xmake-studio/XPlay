import 'package:test/test.dart';
import 'package:xplay_core/xplay_core.dart';

void main() {
  group('Lyrics.parseLrc', () {
    test('parses standard timestamped lines', () {
      final lyrics = Lyrics.parseLrc(
        '[00:12.00]First line\n'
        '[00:15.30]Second line\n'
        '[01:05.50]Third line',
        trackId: 't1',
        source: 'lrclib',
      );

      expect(lyrics.isSynced, isTrue);
      expect(lyrics.lines, hasLength(3));
      expect(lyrics.lines[0].at, const Duration(seconds: 12));
      expect(lyrics.lines[1].at, const Duration(seconds: 15, milliseconds: 300));
      expect(
        lyrics.lines[2].at,
        const Duration(minutes: 1, seconds: 5, milliseconds: 500),
      );
      expect(lyrics.lines[2].text, 'Third line');
    });

    test('handles two-digit and three-digit fractions', () {
      final lyrics = Lyrics.parseLrc(
        '[00:01.5]a\n[00:02.05]b\n[00:03.050]c\n[00:04]d',
        trackId: 't1',
        source: 'test',
      );
      expect(lyrics.lines[0].at.inMilliseconds, 1500);
      expect(lyrics.lines[1].at.inMilliseconds, 2050);
      expect(lyrics.lines[2].at.inMilliseconds, 3050);
      expect(lyrics.lines[3].at.inMilliseconds, 4000);
    });

    test('expands repeated timestamps on one line', () {
      final lyrics = Lyrics.parseLrc(
        '[00:10.00][01:10.00][02:10.00]Chorus',
        trackId: 't1',
        source: 'test',
      );
      expect(lyrics.lines, hasLength(3));
      expect(lyrics.lines.every((line) => line.text == 'Chorus'), isTrue);
      expect(lyrics.lines[2].at, const Duration(minutes: 2, seconds: 10));
    });

    test('skips metadata tags but applies offset', () {
      final lyrics = Lyrics.parseLrc(
        '[ar:Some Artist]\n[ti:Some Title]\n[offset:500]\n[00:10.00]Line',
        trackId: 't1',
        source: 'test',
      );
      expect(lyrics.lines, hasLength(1));
      // A positive offset means lyrics appear earlier.
      expect(lyrics.lines.first.at.inMilliseconds, 9500);
    });

    test('sorts out-of-order lines', () {
      final lyrics = Lyrics.parseLrc(
        '[00:30.00]late\n[00:10.00]early',
        trackId: 't1',
        source: 'test',
      );
      expect(lyrics.lines.first.text, 'early');
    });

    test('falls back to plain text when nothing is timestamped', () {
      final lyrics = Lyrics.parseLrc(
        'Just some words\nAnd more words',
        trackId: 't1',
        source: 'test',
      );
      expect(lyrics.isSynced, isFalse);
      expect(lyrics.plainText, 'Just some words\nAnd more words');
    });

    test('handles CRLF line endings', () {
      final lyrics = Lyrics.parseLrc(
        '[00:01.00]one\r\n[00:02.00]two\r\n',
        trackId: 't1',
        source: 'test',
      );
      expect(lyrics.lines, hasLength(2));
      expect(lyrics.lines.first.text, 'one');
    });
  });

  group('Lyrics.indexAt', () {
    final lyrics = Lyrics.parseLrc(
      '[00:10.00]a\n[00:20.00]b\n[00:30.00]c',
      trackId: 't1',
      source: 'test',
    );

    test('returns null before the first line', () {
      expect(lyrics.indexAt(const Duration(seconds: 5)), isNull);
    });

    test('returns the active line', () {
      expect(lyrics.indexAt(const Duration(seconds: 10)), 0);
      expect(lyrics.indexAt(const Duration(seconds: 19)), 0);
      expect(lyrics.indexAt(const Duration(seconds: 20)), 1);
      expect(lyrics.indexAt(const Duration(seconds: 25)), 1);
    });

    test('holds the last line past the end', () {
      expect(lyrics.indexAt(const Duration(minutes: 5)), 2);
    });

    test('shifting moves every line and never goes negative', () {
      final shifted = lyrics.shifted(const Duration(seconds: -15));
      expect(shifted.lines[0].at, Duration.zero);
      expect(shifted.lines[1].at, const Duration(seconds: 5));
    });
  });
}
