// Checks the filter chains `DspFilters` builds against a real libmpv, by
// rendering audio through them and measuring what comes out.
//
// None of this can be unit-tested: the chains are strings handed to another
// process, and every mistake in one — a filter that does not exist, an
// argument separator inside a Windows path, a convolver whose `dry` option
// turns out not to mean "dry" — fails silently, leaving an effect that appears
// to be on and does nothing. Each of those three actually happened, and each
// was found here.
//
// Needs the mpv from the same build the Windows bundle ships; see
// `windows/libmpv_full.cmake` for where that comes from.
//
//   dart run tool/verify_dsp.dart <path-to-mpv.com>
//
// ignore_for_file: avoid_print
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:xplay/playback/dsp_filters.dart';
import 'package:xplay/playback/impulse_response.dart';
import 'package:xplay_core/xplay_core.dart';

const rate = 48000;

Uint8List wav(List<Float64List> channels) {
  final frames = channels[0].length;
  final bytes = Uint8List(44 + frames * 4);
  final view = ByteData.view(bytes.buffer);
  void ascii(int at, String s) {
    for (var i = 0; i < s.length; i++) {
      bytes[at + i] = s.codeUnitAt(i);
    }
  }

  ascii(0, 'RIFF');
  view.setUint32(4, 36 + frames * 4, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  view.setUint32(16, 16, Endian.little);
  view.setUint16(20, 1, Endian.little);
  view.setUint16(22, 2, Endian.little);
  view.setUint32(24, rate, Endian.little);
  view.setUint32(28, rate * 4, Endian.little);
  view.setUint16(32, 4, Endian.little);
  view.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  view.setUint32(40, frames * 4, Endian.little);
  var at = 44;
  for (var f = 0; f < frames; f++) {
    for (final c in channels) {
      view.setInt16(at, (c[f] * 32000).round().clamp(-32000, 32000),
          Endian.little);
      at += 2;
    }
  }
  return bytes;
}

List<Float64List> readWav(File file) {
  final bytes = file.readAsBytesSync();
  final view = ByteData.view(bytes.buffer);
  // Walk the chunks: mpv's writer puts more than one before `data`.
  var at = 12;
  var channels = 2;
  var bits = 16;
  while (at + 8 <= bytes.length) {
    final id = String.fromCharCodes(bytes.sublist(at, at + 4));
    final size = view.getUint32(at + 4, Endian.little);
    if (id == 'fmt ') {
      channels = view.getUint16(at + 10, Endian.little);
      bits = view.getUint16(at + 22, Endian.little);
    }
    if (id == 'data') {
      final frames = size ~/ (channels * bits ~/ 8);
      final out = [for (var c = 0; c < channels; c++) Float64List(frames)];
      var offset = at + 8;
      for (var f = 0; f < frames; f++) {
        for (var c = 0; c < channels; c++) {
          out[c][f] = bits == 16
              ? view.getInt16(offset, Endian.little) / 32768
              : view.getFloat32(offset, Endian.little);
          offset += bits ~/ 8;
        }
      }
      return out;
    }
    at += 8 + size + (size.isOdd ? 1 : 0);
  }
  throw StateError('no data chunk in ${file.path}');
}

double rms(List<Float64List> channels, double from, double to) {
  final start = (from * rate).round();
  final end = math.min(channels[0].length, (to * rate).round());
  if (start >= end) return 0;
  var energy = 0.0;
  for (final c in channels) {
    for (var i = start; i < end; i++) {
      energy += c[i] * c[i];
    }
  }
  return math.sqrt(energy / ((end - start) * channels.length));
}

int failures = 0;
void check(String what, bool ok, [String detail = '']) {
  print('${ok ? 'ok  ' : 'FAIL'}  $what${detail.isEmpty ? '' : '   $detail'}');
  if (!ok) failures++;
}

void main(List<String> args) {
  final mpv = args.isEmpty ? 'mpv' : args.first;
  final dir = Directory.systemTemp.createTempSync('xplay-verify');

  // A click, then silence: the cleanest possible way to see a reverb tail.
  final click = [Float64List(rate * 3), Float64List(rate * 3)];
  for (var c = 0; c < 2; c++) {
    for (var i = 0; i < 200; i++) {
      click[c][rate ~/ 2 + i] = math.sin(i / 3) * (1 - i / 200);
    }
  }
  final clickFile = File('${dir.path}/click.wav')..writeAsBytesSync(wav(click));

  // Two seconds of a steady tone, for the tempo tests.
  final tone = [Float64List(rate * 2), Float64List(rate * 2)];
  for (var c = 0; c < 2; c++) {
    for (var i = 0; i < tone[c].length; i++) {
      tone[c][i] = 0.5 * math.sin(2 * math.pi * 440 * i / rate);
    }
  }
  final toneFile = File('${dir.path}/tone.wav')..writeAsBytesSync(wav(tone));

  final impulseFile = File('${dir.path}/ir.wav');
  const reverb = ReverbSettings(enabled: true, mix: 0.5, decaySeconds: 2.0);
  final generated = ImpulseResponse.build(reverb);
  impulseFile.writeAsBytesSync(generated.wav);
  final impulse =
      ImpulseFile(path: impulseFile.path, gain: generated.gain);

  List<Float64List>? render(String name, File input, DspChain chain) {
    final out = File('${dir.path}/$name.wav');
    final result = Process.runSync(mpv, [
      '--no-config',
      '--ao=pcm',
      '--ao-pcm-file=${out.path}',
      '--untimed',
      '--audio-pitch-correction=${chain.pitchCorrection ? 'yes' : 'no'}',
      '--speed=${chain.speed}',
      if (chain.filters.isNotEmpty) '--af=${chain.filters}',
      '--msg-level=all=warn',
      input.path,
    ]);
    final log = '${result.stdout}${result.stderr}'.trim();
    final broke = log.contains('filter') && log.contains('fail') ||
        log.contains('Invalid') ||
        log.contains('not found');
    if (broke || !out.existsSync()) {
      print('     mpv said: ${log.replaceAll('\n', ' | ')}');
      return null;
    }
    if (log.isNotEmpty) print('     (mpv: ${log.replaceAll('\n', ' | ')})');
    return readWav(out);
  }

  print('--- filter graphs against $mpv ---');

  // 1. Reverb: the tail must exist, and must not be there without the filter.
  final reverbChain = DspFilters.build(
    equalizer: EqualizerSettings.flat,
    tempo: TempoSettings.normal,
    reverb: reverb,
    backend: DspBackend.full,
    impulse: impulse,
  );
  print('af: ${reverbChain.filters}');
  final wet = render('wet', clickFile, reverbChain);
  check('the reverb graph configures', wet != null);
  if (wet != null) {
    final dry = readWav(clickFile);
    // 300 ms after the click, the dry file is silent and the wet one is not.
    final tail = rms(wet, 0.85, 1.0);
    check('a tail follows the click', tail > 1e-4,
        'tail rms ${tail.toStringAsExponential(2)}');
    check('the dry source has no tail of its own', rms(dry, 0.85, 1.0) < 1e-9);
    check(
      'the tail decays',
      rms(wet, 1.6, 1.8) < rms(wet, 0.85, 1.0) * 0.5,
      '${rms(wet, 0.85, 1.0).toStringAsExponential(2)} -> '
      '${rms(wet, 1.6, 1.8).toStringAsExponential(2)}',
    );
    // The dry signal must arrive when it always did: it goes around the
    // convolver, so nothing should have moved it.
    var onset = 0;
    while (onset < wet[0].length && wet[0][onset].abs() < 1e-4) {
      onset++;
    }
    final latency = onset / rate - 0.5;
    check('the dry signal is not pushed late', latency.abs() < 0.005,
        '${(latency * 1000).toStringAsFixed(1)} ms late');
  }

  // 2. Reverb with the equaliser in the same graph.
  final both = DspFilters.build(
    equalizer: EqualizerSettings.flat.applyPreset('Bass boost'),
    tempo: const TempoSettings(speed: 0.85),
    reverb: reverb,
    backend: DspBackend.full,
    impulse: impulse,
  );
  check('equaliser, rubberband and reverb configure together',
      render('all', clickFile, both) != null);

  // 3. rubberband: a 0.85x pass must come out 1/0.85 times longer, with the
  //    pitch left alone.
  final slow = DspFilters.build(
    equalizer: EqualizerSettings.flat,
    tempo: const TempoSettings(speed: 0.85),
    backend: DspBackend.full,
  );
  print('af: ${slow.filters.isEmpty ? '(none)' : slow.filters}'
      '   speed ${slow.speed}  correction ${slow.pitchCorrection}');
  final slowed = render('slow', toneFile, slow);
  check('the rubberband chain configures', slowed != null);
  if (slowed != null) {
    final seconds = slowed[0].length / rate;
    check('0.85x runs 2.35 s long', (seconds - 2 / 0.85).abs() < 0.15,
        '${seconds.toStringAsFixed(3)} s');
    check('the 440 Hz tone stays at 440 Hz',
        (_dominantHz(slowed[0]) - 440).abs() < 8,
        '${_dominantHz(slowed[0]).toStringAsFixed(1)} Hz');
  }

  // 4. Pitch shift with the tempo held.
  final shifted = DspFilters.build(
    equalizer: EqualizerSettings.flat,
    tempo: const TempoSettings(semitones: 12),
    backend: DspBackend.full,
  );
  final up = render('up', toneFile, shifted);
  check('the pitch-shift chain configures', up != null);
  if (up != null) {
    check('an octave up is 880 Hz', (_dominantHz(up[0]) - 880).abs() < 16,
        '${_dominantHz(up[0]).toStringAsFixed(1)} Hz');
    check('and the length is unchanged',
        (up[0].length / rate - 2).abs() < 0.12,
        '${(up[0].length / rate).toStringAsFixed(3)} s');
  }

  // 5. The limited backend's chain must still work on this libmpv.
  final limited = DspFilters.build(
    equalizer: EqualizerSettings.flat.applyPreset('Bass boost'),
    tempo: const TempoSettings(speed: 0.9, semitones: 2),
  );
  check('the limited-backend chain still configures',
      render('limited', toneFile, limited) != null);

  print(failures == 0 ? '\nall good' : '\n$failures failed');
  dir.deleteSync(recursive: true);
  exit(failures == 0 ? 0 : 1);
}

/// Peak-frequency estimate over the middle of the file.
///
/// Rising zero crossings with hysteresis: a plain crossing count is thrown off
/// by any low-level wobble around zero, and a stretcher leaves plenty.
double _dominantHz(Float64List samples) {
  final from = samples.length ~/ 4;
  final to = samples.length * 3 ~/ 4;
  var peak = 0.0;
  for (var i = from; i < to; i++) {
    peak = math.max(peak, samples[i].abs());
  }
  final threshold = peak * 0.4;
  var crossings = 0;
  var armed = false;
  for (var i = from; i < to; i++) {
    if (samples[i] < -threshold) armed = true;
    if (armed && samples[i] > threshold) {
      crossings++;
      armed = false;
    }
  }
  return crossings / ((to - from) / rate);
}
