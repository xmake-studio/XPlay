import 'package:xplay_core/xplay_core.dart';

/// Display formatting shared across the UI.
///
/// Centralised so a duration looks identical in the track row, the player bar
/// and the download screen.
abstract final class Fmt {
  /// `3:07`, or `1:02:33` once past an hour.
  static String duration(Duration value) {
    if (value.isNegative) return '0:00';
    final hours = value.inHours;
    final minutes = value.inMinutes.remainder(60);
    final seconds = value.inSeconds.remainder(60);
    final paddedSeconds = seconds.toString().padLeft(2, '0');
    if (hours > 0) {
      return '$hours:${minutes.toString().padLeft(2, '0')}:$paddedSeconds';
    }
    return '$minutes:$paddedSeconds';
  }

  /// Long form for summaries: `2 hr 14 min`, `47 min`, `38 sec`.
  static String durationLong(Duration value) {
    if (value.inMinutes < 1) return '${value.inSeconds} sec';
    final hours = value.inHours;
    final minutes = value.inMinutes.remainder(60);
    if (hours == 0) return '$minutes min';
    if (minutes == 0) return '$hours hr';
    return '$hours hr $minutes min';
  }

  /// `412 MB`, `1.24 GB`. Delegates to the core formatter so the download
  /// estimate and the library size report never disagree.
  static String bytes(int value) => DownloadEstimate.formatBytes(value);

  /// `12 tracks`, `1 track`.
  static String count(int value, String singular, [String? plural]) =>
      '$value ${value == 1 ? singular : (plural ?? '${singular}s')}';

  /// `just now`, `4 min ago`, `Yesterday`, `12 Mar 2026`.
  static String relativeDate(DateTime value, {DateTime? now}) {
    final reference = now ?? DateTime.now();
    final local = value.toLocal();
    final delta = reference.difference(local);

    if (delta.inSeconds < 45) return 'just now';
    if (delta.inMinutes < 60) return '${delta.inMinutes} min ago';
    if (delta.inHours < 24 && reference.day == local.day) {
      return '${delta.inHours} hr ago';
    }

    final yesterday = reference.subtract(const Duration(days: 1));
    if (local.year == yesterday.year &&
        local.month == yesterday.month &&
        local.day == yesterday.day) {
      return 'Yesterday';
    }

    if (delta.inDays < 7) return '${delta.inDays} days ago';
    return date(local);
  }

  /// `12 Mar 2026`
  static String date(DateTime value) {
    final local = value.toLocal();
    return '${local.day} ${_months[local.month - 1]} ${local.year}';
  }

  /// `128 kbps Opus`
  static String audioSummary(LocalAudio audio) =>
      '${audio.bitrateKbps} kbps ${audio.codec.label}';

  /// Percentage with no decimals: `73%`.
  static String percent(double fraction) =>
      '${(fraction.clamp(0.0, 1.0) * 100).round()}%';

  /// Transfer rate: `1.4 MB/s`.
  static String speed(int bytesPerSecond) => '${bytes(bytesPerSecond)}/s';

  /// Remaining time for a transfer: `about 2 min left`.
  static String eta(Duration remaining) {
    if (remaining.inSeconds < 10) return 'almost done';
    if (remaining.inMinutes < 1) return 'about ${remaining.inSeconds} sec left';
    if (remaining.inHours < 1) return 'about ${remaining.inMinutes} min left';
    return 'about ${remaining.inHours} hr left';
  }

  static const List<String> _months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
}
