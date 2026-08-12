import 'package:meta/meta.dart';

/// One timed line of a synced lyric sheet.
@immutable
class LyricLine {
  const LyricLine({required this.at, required this.text});

  /// Offset from the start of the track.
  final Duration at;

  final String text;

  /// True for the blank lines LRC files use to mark instrumental gaps.
  bool get isBlank => text.trim().isEmpty;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is LyricLine && other.at == at && other.text == text);

  @override
  int get hashCode => Object.hash(at, text);

  @override
  String toString() => '[${at.inMilliseconds}ms] $text';
}

/// Lyrics for a track, plain or time-synced.
///
/// Parsing lives here rather than in the network layer so it can be unit tested
/// without touching a socket, and so a user-supplied .lrc file goes through
/// exactly the same code path as a downloaded one.
@immutable
class Lyrics {
  const Lyrics({
    required this.trackId,
    required this.source,
    required this.fetchedAt,
    this.plainText,
    this.lines = const [],
  });

  final String trackId;

  /// Where these came from: `lrclib`, `manual`, `embedded`.
  final String source;

  final DateTime fetchedAt;

  /// Unsynced full text. Always populated when lyrics exist at all.
  final String? plainText;

  /// Time-synced lines, sorted by [LyricLine.at]. Empty when only plain text
  /// was available.
  final List<LyricLine> lines;

  bool get isSynced => lines.isNotEmpty;

  bool get isEmpty => lines.isEmpty && (plainText?.trim().isEmpty ?? true);

  /// Index of the line that should be highlighted at [position].
  ///
  /// Returns null before the first line starts. Binary search, because this is
  /// called on every position tick during playback.
  int? indexAt(Duration position) {
    if (lines.isEmpty || position < lines.first.at) return null;
    var low = 0;
    var high = lines.length - 1;
    while (low < high) {
      final mid = (low + high + 1) ~/ 2;
      if (lines[mid].at <= position) {
        low = mid;
      } else {
        high = mid - 1;
      }
    }
    return low;
  }

  LyricLine? lineAt(Duration position) {
    final index = indexAt(position);
    return index == null ? null : lines[index];
  }

  /// Shifts every timestamp by [offset]. Used by the manual sync nudge control
  /// when a lyric sheet runs consistently early or late.
  Lyrics shifted(Duration offset) => Lyrics(
        trackId: trackId,
        source: source,
        fetchedAt: fetchedAt,
        plainText: plainText,
        lines: [
          for (final line in lines)
            LyricLine(
              at: line.at + offset < Duration.zero
                  ? Duration.zero
                  : line.at + offset,
              text: line.text,
            ),
        ],
      );

  /// Parses LRC content into a [Lyrics].
  ///
  /// Handles the parts of the format that appear in the wild:
  ///  - `[mm:ss.xx]`, `[mm:ss.xxx]` and `[mm:ss]` timestamps
  ///  - several timestamps on one line, for repeated choruses
  ///  - metadata tags such as `[ar:]`, `[ti:]`, `[offset:]`, which are skipped
  ///    except for `offset`, which is applied
  ///
  /// Lines that carry no timestamp are collected into [plainText] so a
  /// half-synced file still shows something.
  static Lyrics parseLrc(
    String content, {
    required String trackId,
    required String source,
    DateTime? fetchedAt,
    String? plainFallback,
  }) {
    final parsed = <LyricLine>[];
    final untimed = <String>[];
    var offsetMs = 0;

    for (final rawLine in const LineSplitter().split(content)) {
      final line = rawLine.trimRight();
      if (line.trim().isEmpty) continue;

      final matches = _timestamp.allMatches(line).toList();
      if (matches.isEmpty) {
        final metadata = _metadata.firstMatch(line);
        if (metadata != null) {
          if (metadata.group(1)!.toLowerCase() == 'offset') {
            offsetMs = int.tryParse(metadata.group(2)!.trim()) ?? 0;
          }
          continue;
        }
        untimed.add(line.trim());
        continue;
      }

      // Text is whatever follows the last timestamp on the line.
      final text = line.substring(matches.last.end).trim();
      for (final match in matches) {
        final minutes = int.parse(match.group(1)!);
        final seconds = int.parse(match.group(2)!);
        final fractionRaw = match.group(3);
        var fractionMs = 0;
        if (fractionRaw != null && fractionRaw.isNotEmpty) {
          // ".5" -> 500ms, ".05" -> 50ms, ".050" -> 50ms
          fractionMs = (double.parse('0.$fractionRaw') * 1000).round();
        }
        parsed.add(
          LyricLine(
            at: Duration(
              minutes: minutes,
              seconds: seconds,
              milliseconds: fractionMs,
            ),
            text: text,
          ),
        );
      }
    }

    parsed.sort((a, b) => a.at.compareTo(b.at));

    final lyrics = Lyrics(
      trackId: trackId,
      source: source,
      fetchedAt: fetchedAt ?? DateTime.now().toUtc(),
      plainText: plainFallback ??
          (untimed.isNotEmpty
              ? untimed.join('\n')
              : parsed.map((line) => line.text).join('\n')),
      lines: parsed,
    );

    // An LRC `offset` tag is milliseconds to shift playback, i.e. a positive
    // value means the lyrics should appear earlier.
    return offsetMs == 0
        ? lyrics
        : lyrics.shifted(Duration(milliseconds: -offsetMs));
  }

  /// `[mm:ss]`, `[mm:ss.xx]`, `[mm:ss.xxx]`
  static final RegExp _timestamp =
      RegExp(r'\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]');

  /// `[key:value]` where key is alphabetic — metadata rather than a timestamp.
  static final RegExp _metadata = RegExp(r'^\[([a-zA-Z_]+):(.*)\]$');

  Map<String, Object?> toJson() => {
        'trackId': trackId,
        'source': source,
        'fetchedAt': fetchedAt.toUtc().toIso8601String(),
        if (plainText != null) 'plainText': plainText,
        if (lines.isNotEmpty)
          'lines': [
            for (final line in lines)
              {'ms': line.at.inMilliseconds, 'text': line.text},
          ],
      };

  static Lyrics fromJson(Map<String, Object?> json) => Lyrics(
        trackId: json['trackId']! as String,
        source: json['source']! as String,
        fetchedAt: DateTime.parse(json['fetchedAt']! as String).toUtc(),
        plainText: json['plainText'] as String?,
        lines: [
          for (final raw in (json['lines'] as List<Object?>? ?? const []))
            LyricLine(
              at: Duration(
                milliseconds:
                    ((raw! as Map)['ms']! as num).toInt(),
              ),
              text: (raw as Map)['text']! as String,
            ),
        ],
      );
}

/// Minimal line splitter so this file stays free of `dart:convert`, keeping the
/// package importable from any target without pulling extra dependencies.
class LineSplitter {
  const LineSplitter();

  Iterable<String> split(String content) sync* {
    var start = 0;
    for (var i = 0; i < content.length; i++) {
      final unit = content.codeUnitAt(i);
      if (unit == 0x0A) {
        var end = i;
        if (end > start && content.codeUnitAt(end - 1) == 0x0D) end -= 1;
        yield content.substring(start, end);
        start = i + 1;
      }
    }
    if (start < content.length) yield content.substring(start);
  }
}
