import 'package:flutter/foundation.dart';

import 'title_parser.dart';

/// One track inside a long compilation video.
@immutable
class Chapter {
  const Chapter({
    required this.start,
    required this.end,
    required this.rawTitle,
    required this.index,
  });

  final Duration start;
  final Duration end;

  /// Text as written in the description, before artist/title splitting.
  final String rawTitle;

  /// Position in the list, from zero.
  final int index;

  Duration get duration => end - start;

  /// Artist and title, using the same cleanup as video titles.
  ParsedTitle parsed({String? fallbackArtist}) =>
      TitleParser.parse(rawTitle, uploader: fallbackArtist);

  @override
  String toString() => '[$index] $start-$end $rawTitle';
}

/// Finds a track list inside a video description.
///
/// A very common way to share music is one long video with the track list in
/// the description as timestamps. This turns that text into chapters so each
/// song becomes its own library entry with correct start and end points.
///
/// Pure string handling, so the awkward real-world formats can be covered by
/// tests rather than discovered in production.
abstract final class ChapterParser {
  /// Parses [description], returning chapters ordered by start time.
  ///
  /// Returns an empty list when the text does not look like a track list.
  /// [totalDuration] provides the end time of the final chapter.
  static List<Chapter> fromDescription(
    String description, {
    required Duration totalDuration,
  }) {
    final found = <({Duration at, String title})>[];

    for (final line in description.split('\n')) {
      final entry = _parseLine(line);
      if (entry != null) found.add(entry);
    }

    if (found.length < _minimumChapters) return const [];

    // Sort by time; some descriptions list tracks out of order.
    found.sort((a, b) => a.at.compareTo(b.at));

    // Drop duplicates at the same timestamp, keeping the more descriptive one.
    final deduped = <({Duration at, String title})>[];
    for (final entry in found) {
      if (deduped.isNotEmpty && deduped.last.at == entry.at) {
        if (entry.title.length > deduped.last.title.length) {
          deduped[deduped.length - 1] = entry;
        }
        continue;
      }
      deduped.add(entry);
    }

    // A timestamp past the end of the video means we misread something, most
    // often a date or a version number.
    final usable = totalDuration > Duration.zero
        ? deduped.where((entry) => entry.at < totalDuration).toList()
        : deduped;
    if (usable.length < _minimumChapters) return const [];

    final chapters = <Chapter>[];
    for (var i = 0; i < usable.length; i++) {
      final start = usable[i].at;
      final end = i + 1 < usable.length
          ? usable[i + 1].at
          : (totalDuration > start ? totalDuration : start);

      // Skip anything implausibly short: those are section markers such as
      // "0:00 Intro" sitting next to the real first track.
      if (end - start < _minimumChapterLength && i + 1 < usable.length) {
        continue;
      }

      chapters.add(
        Chapter(
          start: start,
          end: end,
          rawTitle: usable[i].title,
          index: chapters.length,
        ),
      );
    }

    return chapters.length >= _minimumChapters ? chapters : const [];
  }

  /// A description needs at least this many timestamps to count as a track
  /// list, so a single "0:15 the good bit" comment is not mistaken for one.
  static const int _minimumChapters = 3;

  /// Chapters shorter than this are treated as markers, not songs.
  static const Duration _minimumChapterLength = Duration(seconds: 20);

  /// `1:23`, `01:23`, `1:23:45`, optionally bracketed.
  static final RegExp _timestamp =
      RegExp(r'[\(\[]?\b(\d{1,2}):([0-5]\d)(?::([0-5]\d))?\b[\)\]]?');

  /// Leading list numbering: `1.`, `01)`, `#3`, `1 -`.
  static final RegExp _leadingIndex =
      RegExp(r'^\s*(?:#\s*)?\d{1,3}\s*[\.\)\-–:]\s*');

  static ({Duration at, String title})? _parseLine(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return null;

    final match = _timestamp.firstMatch(trimmed);
    if (match == null) return null;

    // A line with several timestamps is a range like "0:00 - 3:12 Song";
    // the first is the start, and the rest belong to the title text we strip.
    final hours = match.group(3) == null ? 0 : int.parse(match.group(1)!);
    final minutes =
        match.group(3) == null ? int.parse(match.group(1)!) : int.parse(match.group(2)!);
    final seconds = int.parse(match.group(3) ?? match.group(2)!);

    final at = Duration(hours: hours, minutes: minutes, seconds: seconds);

    // Everything that is not a timestamp becomes the title.
    var title = trimmed.replaceAll(_timestamp, ' ');
    title = title.replaceAll(_leadingIndex, '');
    title = title
        .replaceAll(RegExp(r'^\s*[-–—:|]+\s*'), '')
        .replaceAll(RegExp(r'\s*[-–—:|]+\s*$'), '')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();

    if (title.isEmpty) return null;
    // Lines that are only decoration, e.g. "0:00 ===========".
    if (!RegExp(r'[A-Za-z0-9À-ɏЀ-ӿ]').hasMatch(title)) {
      return null;
    }

    return (at: at, title: title);
  }
}
