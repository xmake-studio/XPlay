import 'dart:math' as math;

import 'package:xplay_core/xplay_core.dart';

/// What the audio backend underneath is capable of.
///
/// Not a preference: it is discovered at runtime by asking mpv to accept a
/// filter and seeing whether it does. Windows bundles a full libmpv (see
/// `windows/libmpv_full.cmake`); Android gets media_kit's, which is built with
/// almost every filter compiled out.
enum DspBackend {
  /// media_kit's audio-only libmpv. One ffmpeg filter (`equalizer`), mpv's two
  /// stretchers, and nothing that can delay a sample.
  limited,

  /// A full libmpv: `rubberband`, and enough of libavfilter to convolve.
  full,
}

/// The impulse response file the reverb convolves against.
class ImpulseFile {
  const ImpulseFile({required this.path, required this.gain});

  /// Absolute path to a WAV the backend can read.
  final String path;

  /// Gain that undoes the file's peak normalisation.
  final double gain;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is ImpulseFile && other.path == path && other.gain == gain);

  @override
  int get hashCode => Object.hash(path, gain);
}

/// Everything the engine has to tell mpv to realise one set of DSP settings.
///
/// Pitch shifting cannot be expressed as a filter alone (see [DspFilters]), so
/// a filter string on its own is not enough: the `speed` property is part of
/// the same instruction and has to be applied with it.
class DspChain {
  const DspChain({
    required this.filters,
    required this.speed,
    required this.pitchCorrection,
  });

  /// Value for mpv's `af` property. Empty means "no filters at all".
  final String filters;

  /// Value for mpv's `speed` property.
  ///
  /// This is *not* necessarily the user's playback speed. With
  /// [pitchCorrection] off it is the resampling ratio, which moves pitch and
  /// tempo together and which [filters] may then correct back; with
  /// [pitchCorrection] on it is the tempo, and mpv's own `scaletempo2` does the
  /// stretching.
  final double speed;

  /// Value for mpv's `audio-pitch-correction` property.
  ///
  /// On means mpv inserts `scaletempo2` itself and drives it with [speed]. That
  /// is the best-sounding stretcher available here, but it leaves no room for a
  /// resampling stage, so it is only usable when no pitch shift is wanted.
  final bool pitchCorrection;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      (other is DspChain &&
          other.filters == filters &&
          other.speed == speed &&
          other.pitchCorrection == pitchCorrection);

  @override
  int get hashCode => Object.hash(filters, speed, pitchCorrection);

  @override
  String toString() => 'DspChain(af: "$filters", speed: $speed, '
      'pitch-correction: ${pitchCorrection ? 'yes' : 'no'})';
}

/// Builds the mpv filter chain that implements the equaliser, playback speed,
/// pitch shift and reverb.
///
/// ## Two backends, and why
///
/// Windows and Android run different libmpv builds, and the difference is not
/// cosmetic — see [DspBackend], and `windows/libmpv_full.cmake` for how the
/// Windows one gets there. Everything here is written twice, once for each,
/// and the backend is discovered at runtime rather than assumed from the
/// platform.
///
/// **The limited build** (media_kit's, on Android) has an ffmpeg configured
/// with `--disable-filters --enable-filter=overlay --enable-filter=equalizer`.
/// Two consequences drive the fallbacks below, both verified against the
/// shipped `libmpv-2.dll`:
///
///  * `equalizer` is the *only* audio filter available through `lavfi`. There
///    is no `asetrate`, no `atempo`, no `aresample` — and nothing that can
///    delay a sample, so no reverb is possible at all.
///  * Because `aresample` is missing, libavfilter cannot insert its own format
///    conversion either. Handing `lavfi` a packed sample format makes the graph
///    fail to configure with "'aresample' filter not present, cannot convert
///    formats", and mpv then quietly disables the filter — the equaliser
///    appears to be on and does nothing. Converting to planar float with mpv's
///    own `format` filter first (mpv converts via libswresample, which *is*
///    built in) avoids the conversion entirely.
///
/// Asking for a filter that is not there is worse than useless: the graph fails
/// to parse, mpv reports "Audio filter initialized failed!" and drops the audio
/// track, so playback stops outright.
///
/// ## How pitch and tempo are done
///
/// Three mechanisms exist, and which are available depends on the backend:
///
///  * mpv's `speed` property with `audio-pitch-correction=no` resamples, which
///    scales tempo *and* pitch by the same ratio. Exact — no stretcher runs.
///  * mpv's `speed` property with `audio-pitch-correction=yes` hands the speed
///    to a stretcher: `rubberband` if the chain contains one, otherwise the
///    `scaletempo2` mpv inserts for itself. Tempo moves, pitch does not.
///  * an explicit `scaletempo` in `af` stretches by a *static* factor.
///    `speed=none` tells it to ignore playback speed, which is what makes it
///    composable with a resampling stage.
///
/// The choice is per settings, because the first two cannot be combined: with
/// correction on, mpv spends the speed property on the stretcher and there is
/// no resampling left to shift pitch with; with correction off, every filter in
/// the chain is told the speed is 1.0, so a stretcher there would pass audio
/// straight through.
///
///  * **Pitch follows speed** (the tape effect) — correction off, `speed` = the
///    ratio, no filter. Nothing can go wrong in a resampler.
///  * **Anything else, full backend** — correction on, `speed` = the tempo, and
///    `rubberband` in the chain carrying the pitch shift in the same pass. This
///    is the good path, and the reason the Windows bundle carries its own
///    libmpv: `scaletempo2` is WSOLA, and WSOLA warbles on dense music even at
///    0.85x.
///  * **Speed alone, limited backend** — correction on, `speed` = the tempo,
///    `scaletempo2` inserted by mpv. Second best, and the best available there.
///  * **Speed and pitch, limited backend** — correction off, `speed` carries
///    the resampling, and the older `scaletempo` corrects the tempo back with a
///    static `scale`. Its defaults are tuned for speech and chop audibly on
///    music, so [_stretcher] overrides them.
///
/// mpv's own position reporting stays correct in every case, because every
/// stretcher rewrites timestamps as it goes.
///
/// ## Order
///
/// The graph comes first and the stretcher last. mpv warns that a
/// speed-changing filter placed ahead of libavfilter "can cause desyncs", and
/// the bridge is the thing that would have to reconcile the timestamps. The
/// side effect is that the reverb tail is stretched along with the music, which
/// for a track slowed to 0.8x is the sound people are after anyway.
///
/// Volume is deliberately not built here: it uses mpv's `volume` property so
/// the media keys and the OS mixer see a consistent level.
abstract final class DspFilters {
  /// mpv label on the libavfilter stage.
  ///
  /// Costs nothing to carry, and it is what an `af-command` would address if
  /// one were usable here. Today it is not — mpv reports failure for every
  /// filter and command tried against this build — so a change to the mix
  /// rebuilds the chain like every other change, and the controller coalesces
  /// them instead. See `PlayerController.setReverb`.
  static const String graphLabel = 'dsp';

  /// Builds the chain for the given settings.
  ///
  /// An empty [DspChain.filters] is meaningful: it tells mpv to clear the
  /// filter chain, which is how the DSP is bypassed entirely rather than left
  /// running at unity gain.
  ///
  /// [reverb] is only honoured on [DspBackend.full], and only when [impulse]
  /// names a file that the convolver can read; the caller is responsible for
  /// having written it. Asking for reverb without one is not an error, it just
  /// leaves the reverb out — that is how Android behaves.
  static DspChain build({
    required EqualizerSettings equalizer,
    required TempoSettings tempo,
    ReverbSettings reverb = ReverbSettings.off,
    DspBackend backend = DspBackend.limited,
    ImpulseFile? impulse,
    bool normalizeLoudness = false,
  }) {
    final speed = tempo.speed.clamp(
      TempoSettings.minSpeed,
      TempoSettings.maxSpeed,
    );
    final pitchRatio = semitoneRatio(tempo.semitones);

    // Where the two have to end up. Tape mode is the case where the user wants
    // pitch to follow speed, exactly as a slowed record does.
    final targetPitch = pitchRatio * (tempo.preservePitch ? 1.0 : speed);

    // Below this, a stage would only add artefacts: 0.05 % of tempo is five
    // milliseconds in a two-minute track.
    const audible = 0.0005;
    final shiftingPitch = (targetPitch - 1).abs() > audible;
    final changingTempo = (speed - 1).abs() > audible;

    // Plain resampling, when pitch and tempo move by the same ratio. It is not
    // a compromise: no stretcher runs, so there is nothing to produce an
    // artefact, and the result is exactly what a tape machine does.
    final resampleOnly = (targetPitch - speed).abs() <= audible;

    final tempoStage = _tempoStage(
      backend: backend,
      speed: speed,
      targetPitch: targetPitch,
      resampleOnly: resampleOnly,
      changingTempo: changingTempo,
      shiftingPitch: shiftingPitch,
    );

    final graph = _lavfiGraph(
      equalizer: equalizer,
      reverb: backend == DspBackend.full ? reverb : ReverbSettings.off,
      impulse: impulse,
      // `dynaudnorm` is not in the limited build — see the class comment, where
      // asking for a missing filter costs the whole audio track — so this is a
      // full-backend feature, and the settings row says so.
      normalizeLoudness: normalizeLoudness && backend == DspBackend.full,
    );

    return DspChain(
      pitchCorrection: tempoStage.pitchCorrection,
      speed: tempoStage.speed,
      filters: [
        if (graph != null) ...[
          // See the class comment: on the limited backend, without this the
          // graph cannot configure at all.
          'format=format=floatp',
          // Labelled so `af-command` can reach into it later, and
          // length-prefixed rather than bracketed, because the reverb graph
          // contains the brackets mpv would otherwise try to match.
          '@$graphLabel:lavfi=%${graph.length}%$graph',
        ],
        // After the graph, not before it. Putting a filter that changes speed
        // ahead of libavfilter makes mpv warn that it "can cause desyncs", and
        // it is right: the bridge sees timestamps it cannot reconcile. The
        // side effect is that the reverb tail is stretched along with the
        // music, which for a track slowed to 0.8x is the sound people are
        // after anyway.
        if (tempoStage.filter != null) tempoStage.filter!,
      ].join(','),
    );
  }

  /// How speed and pitch are realised, given what the backend can do.
  static _TempoStage _tempoStage({
    required DspBackend backend,
    required double speed,
    required double targetPitch,
    required bool resampleOnly,
    required bool changingTempo,
    required bool shiftingPitch,
  }) {
    if (!changingTempo && !shiftingPitch) {
      return const _TempoStage(speed: 1, pitchCorrection: false);
    }

    // Tape mode: one resampler, no artefacts, nothing to choose.
    if (resampleOnly) {
      return _TempoStage(speed: targetPitch, pitchCorrection: false);
    }

    if (backend == DspBackend.full) {
      // rubberband handles tempo and pitch in the same pass, and mpv drives it
      // with the playback speed as soon as it sees it in the chain — which is
      // what `audio-pitch-correction=yes` is for. No resampling stage, so
      // nothing has to be corrected back afterwards.
      return _TempoStage(
        speed: speed,
        pitchCorrection: true,
        filter: 'rubberband=engine=finer'
            ':channels=together'
            ':pitch-scale=${targetPitch.toStringAsFixed(6)}',
      );
    }

    // Limited backend. scaletempo2 is the better stretcher but it can only be
    // reached through the speed property, which the pitch shift needs for
    // resampling, so it is available exactly when no pitch shift is wanted.
    if (!shiftingPitch) {
      return _TempoStage(speed: speed, pitchCorrection: true);
    }
    return _TempoStage(
      speed: targetPitch,
      pitchCorrection: false,
      filter: _stretcher(speed / targetPitch),
    );
  }

  /// The fallback stretcher, for the cases `scaletempo2` cannot cover.
  ///
  /// mpv's `scaletempo` defaults — 60 ms grains overlapped 20 % with a 14 ms
  /// search window — are MPlayer's, chosen for speech at 1.5x on hardware from
  /// 2005. On music they are what the chopping is: 60 ms is long enough that a
  /// splice lands mid-note, and 20 % overlap is too short a cross-fade to hide
  /// it. Shorter grains, a much longer cross-fade and a wider search for the
  /// best splice point cost some CPU and remove nearly all of it.
  static String _stretcher(double stretch) =>
      'scaletempo=scale=${stretch.toStringAsFixed(6)}'
      ':speed=none'
      ':stride=24'
      ':overlap=0.6'
      ':search=28';

  /// The libavfilter graph: equaliser, then reverb.
  ///
  /// Returns null when neither is doing anything, which is what lets the
  /// caller drop `lavfi` and the format conversion in front of it.
  ///
  /// The reverb is a convolution, so the graph needs a second input carrying
  /// the impulse response, which `amovie` reads from the file the engine
  /// generated. `afir`'s first pad is the music and its second is the impulse,
  /// and the parser fills unlabelled pads in order — so the music is routed
  /// through a named `anull` and both of `afir`'s pads are wired explicitly,
  /// rather than left to a rule about ordering that is easy to get backwards.
  static String? _lavfiGraph({
    required EqualizerSettings equalizer,
    required ReverbSettings reverb,
    required ImpulseFile? impulse,
    bool normalizeLoudness = false,
  }) {
    final bands = [
      ...equalizerStages(equalizer),
      if (normalizeLoudness) loudnessStage,
    ];
    final reverbing = reverb.isActive && impulse != null;
    if (bands.isEmpty && !reverbing) return null;
    if (!reverbing) return bands.join(',');

    final dry = (1 - reverb.mix).toStringAsFixed(4);
    // Undoes the peak normalisation the WAV was written with; see
    // [GeneratedImpulse.gain].
    final wet = (reverb.mix * impulse.gain).toStringAsFixed(6);

    final music = bands.isEmpty ? '' : '${bands.join(',')},';
    return '${music}asplit=2[dry][src];'
        'amovie=${_escapeForFilter(impulse.path)}[ir];'
        // `irnorm=-1` is the one setting that leaves the impulse alone. Every
        // other value renormalises it, which would undo the loudness matching
        // the generator did and leave the mix meaning something different in
        // every room.
        '[src][ir]afir=irnorm=-1[wet];'
        // afir has no dry path of its own: its `dry` and `wet` options are
        // both gains on the convolved signal — measured against the shipped
        // build, not assumed — so with `wet=0` nothing comes out at all. The
        // dry signal therefore goes around the convolver, and the balance is
        // struck here. `normalize=0` keeps the weights as written rather than
        // scaling them to sum to one.
        '[dry][wet]amix=inputs=2:weights=$dry $wet'
        ':normalize=0:dropout_transition=0';
  }

  /// Escapes [path] so libavfilter reads it as one argument.
  ///
  /// A Windows path carries the character that matters most here: the drive
  /// colon, which otherwise ends the option and leaves the convolver trying to
  /// open a file called `C`. It has to be escaped *twice*, because libavfilter
  /// unescapes twice: once when the graph parser cuts the filter's arguments
  /// out of the description, and again when the filter splits its own
  /// arguments apart. One backslash survives the first pass and is eaten by
  /// it; two leave one for the second. Quoting instead of escaping does not
  /// work — the graph parser splits at the colon before the quotes are
  /// considered — and this was checked against the shipped build rather than
  /// reasoned about.
  ///
  /// Backslashes in the path itself are turned into forward slashes first,
  /// which libavfilter and Windows both accept, so none of the escapes below
  /// can collide with a separator that was already there.
  static String _escapeForFilter(String path) => path
      .replaceAll('\\', '/')
      .replaceAllMapped(RegExp(r"""[:',;\[\]]"""), (match) => '\\\\${match[0]}');

  /// Evens out how loud tracks are against each other.
  ///
  /// `dynaudnorm` rather than `loudnorm`: both measure to EBU R128, but
  /// `loudnorm` in the single pass available to a realtime player spends the
  /// first few seconds of every track working out what it is looking at, which
  /// is audible as the volume settling *after* the song starts.
  ///
  /// The settings are chosen to make it behave like a level match rather than
  /// like a compressor, which is what its defaults do:
  ///
  ///  * `f=500` — half-second frames, so the gain follows the song rather than
  ///    the bar.
  ///  * `g=31` — the maximum smoothing window, about fifteen seconds either
  ///    side. This is the setting that matters: a short window pumps every
  ///    quiet passage up to meet the chorus, and a long one leaves the track's
  ///    own dynamics alone and moves the whole thing instead.
  ///  * `p=0.9` — target peak, leaving headroom so the limiter below it stays
  ///    out of the way.
  ///  * `m=8` — a gain change of up to eighteen decibels is allowed, which is
  ///    the difference between a mastered-for-streaming single and a quiet
  ///    upload from 2009.
  ///  * `r=0.0` — RMS targeting off, so it works to the peak model and does not
  ///    fight material with an unusual crest factor.
  ///
  /// A true ReplayGain scan — measuring each file once and storing one number —
  /// would be better still, and is not something a realtime filter can do.
  static const String loudnessStage =
      'dynaudnorm=f=500:g=31:p=0.9:m=8:r=0.0:s=0';

  /// One peaking EQ biquad per active band.
  ///
  /// Bands sitting at 0 dB are omitted: a unity-gain biquad still costs CPU
  /// and still introduces phase shift, so there is no reason to run one.
  static List<String> equalizerStages(EqualizerSettings equalizer) {
    if (!equalizer.isActive) return const [];
    return [
      for (final band in equalizer.bands)
        if (band.gainDb.abs() >= 0.05)
          'equalizer=f=${band.centerHz}'
              ':t=q'
              ':w=${_qFor(band.centerHz).toStringAsFixed(3)}'
              ':g=${band.gainDb.toStringAsFixed(2)}',
    ];
  }

  /// Frequency ratio for a shift of [semitones]. One octave is 12 semitones.
  static double semitoneRatio(double semitones) =>
      semitones.abs() < 0.01 ? 1.0 : math.pow(2, semitones / 12).toDouble();

  /// Q factor for a band centred at [centerHz].
  ///
  /// A constant Q across a 10-band octave equaliser leaves audible gaps at the
  /// bottom, where the bands are far apart in Hz. Widening the low bands keeps
  /// the combined response smooth.
  static double _qFor(int centerHz) {
    if (centerHz <= 62) return 0.7;
    if (centerHz <= 250) return 0.9;
    return 1.1;
  }
}

/// How one set of tempo settings is realised.
class _TempoStage {
  const _TempoStage({
    required this.speed,
    required this.pitchCorrection,
    this.filter,
  });

  final double speed;
  final bool pitchCorrection;

  /// The `af` entry this stage needs, if any.
  final String? filter;
}
