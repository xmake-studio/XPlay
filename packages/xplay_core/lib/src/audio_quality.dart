import 'package:meta/meta.dart';

/// Codecs XPlay can store. Opus is the default target everywhere.
enum AudioCodec {
  opus('Opus'),
  aac('AAC'),
  mp3('MP3'),
  vorbis('Vorbis'),
  flac('FLAC'),
  alac('ALAC'),
  wav('WAV'),
  unknown('Unknown');

  const AudioCodec(this.label);

  final String label;

  /// Codecs the app can play back directly without transcoding.
  bool get isPlayable => this != AudioCodec.unknown;

  /// Modern codecs where a low bitrate still sounds transparent.
  bool get isModern => this == AudioCodec.opus || this == AudioCodec.aac;

  static AudioCodec fromName(String? raw) {
    if (raw == null) return AudioCodec.unknown;
    final normalised = raw.toLowerCase();
    for (final codec in AudioCodec.values) {
      if (normalised.contains(codec.name)) return codec;
    }
    if (normalised.contains('mp4a')) return AudioCodec.aac;
    if (normalised.contains('mpeg')) return AudioCodec.mp3;
    return AudioCodec.unknown;
  }
}

/// The quality tiers the user picks from when downloading.
///
/// Bitrates are chosen against Opus, not MP3. Opus at 128 kbps is widely held
/// to be transparent for music, which is why [high] is the default: it matches
/// or beats MP3 320 kbps while storing roughly 40% of the bytes.
enum AudioQuality {
  /// For spoken word, or for fitting a very large library on a phone.
  compact(
    id: 'compact',
    label: 'Compact',
    nominalKbps: 48,
    blurb: 'Smallest files. Fine for podcasts and background listening.',
  ),

  /// Good default for phones with limited storage.
  balanced(
    id: 'balanced',
    label: 'Balanced',
    nominalKbps: 96,
    blurb: 'Close to CD quality at a third the size of MP3 320.',
  ),

  /// The default. Transparent for practically all music.
  high(
    id: 'high',
    label: 'High',
    nominalKbps: 160,
    blurb: 'Matches MP3 320 quality at about half the file size.',
  ),

  /// Whatever the source offers, taken as-is with no re-encoding.
  best(
    id: 'best',
    label: 'Best available',
    nominalKbps: 256,
    blurb: 'Takes the highest bitrate the source provides. Largest files.',
  );

  const AudioQuality({
    required this.id,
    required this.label,
    required this.nominalKbps,
    required this.blurb,
  });

  /// Stable identifier used in the database and in sync payloads.
  final String id;

  final String label;

  /// Target bitrate in kilobits per second, used only for estimating size when
  /// the source has not told us the real byte count yet.
  final int nominalKbps;

  /// One-line explanation shown next to the option in the quality picker.
  final String blurb;

  static const AudioQuality defaultQuality = AudioQuality.high;

  static AudioQuality fromId(String? id) => AudioQuality.values.firstWhere(
        (quality) => quality.id == id,
        orElse: () => defaultQuality,
      );

  /// Rough size for [duration] at this tier.
  ///
  /// Only used before the real stream list has been fetched — once a concrete
  /// [StreamCandidate] is known, use its exact [StreamCandidate.sizeBytes]
  /// instead. Container overhead is about 2% for Ogg/WebM.
  int estimateBytes(Duration duration) {
    final bits = nominalKbps * 1000 * duration.inMilliseconds / 1000;
    return (bits / 8 * 1.02).round();
  }
}

/// One concrete downloadable audio stream offered by a source.
///
/// The whole point of this type is [sizeBytes]: providers report the exact
/// content length, which lets the download screen show a real total for a
/// playlist rather than a guess.
@immutable
class StreamCandidate {
  const StreamCandidate({
    required this.url,
    required this.codec,
    required this.bitrateKbps,
    required this.sizeBytes,
    required this.container,
    this.sampleRate = 48000,
    this.channels = 2,
    this.isSizeExact = true,
    this.providerTag,
  });

  final String url;
  final AudioCodec codec;
  final int bitrateKbps;

  /// Exact byte count when [isSizeExact], otherwise an estimate.
  final int sizeBytes;

  /// File extension without the dot, e.g. `webm`, `m4a`, `opus`.
  final String container;

  final int sampleRate;
  final int channels;

  /// False when the provider did not report a content length and we had to
  /// derive the size from bitrate and duration.
  final bool isSizeExact;

  /// Provider-specific identifier, e.g. a YouTube itag. Diagnostics only.
  final String? providerTag;

  /// How well this stream serves [quality].
  ///
  /// Lower is better. Modern codecs get a bonus so a 128 kbps Opus stream wins
  /// over a 128 kbps MP3 stream at the same distance from target.
  int _scoreFor(AudioQuality quality) {
    if (quality == AudioQuality.best) return -bitrateKbps;
    final distance = (bitrateKbps - quality.nominalKbps).abs();
    // Overshooting is better than undershooting: we can always store a few
    // extra kilobytes, but we cannot recover detail that was never there.
    final penalty = bitrateKbps < quality.nominalKbps ? distance * 2 : distance;
    return penalty - (codec.isModern ? 24 : 0);
  }

  /// Picks the stream that best matches [quality] from [candidates].
  ///
  /// Returns null only when [candidates] is empty.
  static StreamCandidate? pickBest(
    Iterable<StreamCandidate> candidates,
    AudioQuality quality,
  ) {
    StreamCandidate? best;
    var bestScore = 1 << 30;
    for (final candidate in candidates) {
      final score = candidate._scoreFor(quality);
      if (best == null || score < bestScore) {
        best = candidate;
        bestScore = score;
      }
    }
    return best;
  }

  @override
  String toString() =>
      'StreamCandidate(${codec.label} ${bitrateKbps}kbps '
      '${container.toUpperCase()} ${(sizeBytes / 1048576).toStringAsFixed(1)}MB'
      '${providerTag == null ? '' : ' tag=$providerTag'})';
}

/// Aggregated size of a pending download, shown before the user commits.
@immutable
class DownloadEstimate {
  const DownloadEstimate({
    required this.trackCount,
    required this.totalBytes,
    required this.exactCount,
    required this.totalDuration,
  });

  const DownloadEstimate.empty()
      : trackCount = 0,
        totalBytes = 0,
        exactCount = 0,
        totalDuration = Duration.zero;

  final int trackCount;
  final int totalBytes;

  /// How many of the [trackCount] sizes came from a real content length.
  final int exactCount;

  final Duration totalDuration;

  /// True when every track reported a real size, so the total is not a guess.
  bool get isExact => trackCount > 0 && exactCount == trackCount;

  DownloadEstimate add(StreamCandidate stream, Duration duration) =>
      DownloadEstimate(
        trackCount: trackCount + 1,
        totalBytes: totalBytes + stream.sizeBytes,
        exactCount: exactCount + (stream.isSizeExact ? 1 : 0),
        totalDuration: totalDuration + duration,
      );

  /// Human-readable total, e.g. `412 MB` or `~1.2 GB`.
  String get formattedSize {
    final prefix = isExact ? '' : '~';
    return '$prefix${formatBytes(totalBytes)}';
  }

  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(0)} KB';
    }
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(bytes < 10485760 ? 1 : 0)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}
