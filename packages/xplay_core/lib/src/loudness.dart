import 'dart:math' as math;

/// How a measured loudness becomes a gain to play the track at.
///
/// This is ReplayGain, done properly: every file is measured once against
/// EBU R128, one number is kept, and playback simply applies it. The realtime
/// alternative already in the app — `dynaudnorm`, see `DspFilters` — has to
/// work out what it is listening to while you are listening to it, only exists
/// on a libmpv with a full libavfilter (so: not Android), and costs CPU on
/// every frame forever. A number in a column costs nothing, works on every
/// platform, and does not touch the track's own dynamics at all.
///
/// Pure arithmetic on purpose: the measuring needs a decoder and the applying
/// needs an audio backend, but *what the number means* belongs to neither and
/// is the part worth testing exhaustively.
abstract final class Loudness {
  /// What every track is brought to, in LUFS.
  ///
  /// −14 is what streaming services normalise to (Spotify, YouTube, Tidal),
  /// and matching them is the point: it is the level people's ears are already
  /// calibrated to, and it means a library that came half from a 2009 upload
  /// and half from a modern master plays at one level.
  ///
  /// Not −23 (the broadcast R128 figure): that is chosen for programmes with
  /// dialogue and would leave a music library sounding quiet, and every track
  /// would need most of its boost from the [maxGainDb] budget below.
  static const double targetLufs = -14;

  /// The most a track may be moved, in either direction.
  ///
  /// A limit rather than a straight difference, because a measurement can be
  /// nonsense: a track that is silence with one drum hit in it measures around
  /// −40 LUFS and asking for +26 dB would be deafening. Nothing legitimately
  /// mastered needs more than about twelve.
  static const double maxGainDb = 12;

  /// Loudness below which the measurement is treated as a mistake.
  ///
  /// Under this the file is silence, near-silence, or was measured wrong, and
  /// the honest answer is to leave it alone rather than to multiply it by
  /// whatever the arithmetic says.
  static const double implausiblyQuietLufs = -50;

  /// The gain [measuredLufs] wants, in decibels, before any peak limiting.
  ///
  /// Null when there is nothing to go on, which the caller must read as "play
  /// this at the level it was recorded at" rather than as zero — the two are
  /// the same number and they are not the same decision.
  static double? gainDbFor(double? measuredLufs) {
    if (measuredLufs == null || measuredLufs.isNaN) return null;
    if (measuredLufs <= implausiblyQuietLufs) return null;
    // A positive measurement is not a level, it is a broken read.
    if (measuredLufs > 0) return null;
    return (targetLufs - measuredLufs).clamp(-maxGainDb, maxGainDb);
  }

  /// The gain actually safe to apply, given how close the file already runs to
  /// full scale.
  ///
  /// A modern master peaks at or just under 1.0, and it is also the loudest
  /// kind of file there is — so it wants attenuating, and the peak never comes
  /// into it. The case this exists for is the opposite one: a quiet upload
  /// that still has a sample near full scale, where the boost the loudness
  /// asks for would clip every one of them. There the boost is given up rather
  /// than the waveform.
  ///
  /// [peak] is the file's highest sample as a linear amplitude, or null when
  /// nobody measured one — in which case boosting is capped at a level no
  /// ordinary master can clip through.
  static double? safeGainDbFor({
    required double? measuredLufs,
    required double? peak,
  }) {
    final wanted = gainDbFor(measuredLufs);
    if (wanted == null || wanted <= 0) return wanted;

    // A hair under full scale: lossy decoding can overshoot the peak the
    // encoder saw, and leaving a fraction of a decibel of room costs nothing
    // audible.
    const ceiling = 0.98;
    if (peak == null || peak <= 0) {
      // Nothing measured. 3 dB is the boost a file peaking at 0.7 could take,
      // which is the quietest-peaking master anybody is likely to have.
      return math.min(wanted, 3);
    }
    final room = 20 * (math.log(ceiling / peak) / math.ln10);
    return room <= 0 ? 0 : math.min(wanted, room);
  }

  /// [gainDb] as the number an amplitude is multiplied by.
  static double amplitudeFor(double gainDb) =>
      math.pow(10, gainDb / 20).toDouble();
}
