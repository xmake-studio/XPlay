import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../playback/loudness_service.dart';
import '../../playback/player_controller.dart';
import '../../providers.dart';

/// Opens the realtime effects panel.
Future<void> showEffectsSheet(BuildContext context) => showModalBottomSheet<void>(
      context: context,
      backgroundColor: context.colors.surfaceRaised,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: XRadius.large),
      ),
      builder: (context) => const EffectsSheet(),
    );

/// Equaliser, speed and pitch, applied live to whatever is playing.
class EffectsSheet extends ConsumerWidget {
  const EffectsSheet({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final player = ref.watch(playerProvider);
    final eq = player.equalizer;
    final tempo = player.tempo;

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(XSpace.lg),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                Text('Effects', style: Theme.of(context).textTheme.titleMedium),
                const Spacer(),
                TextButton(
                  onPressed: () {
                    player
                      ..setEqualizer(EqualizerSettings.flat)
                      ..setTempo(TempoSettings.normal)
                      ..setReverb(ReverbSettings.off);
                  },
                  child: const Text('Reset all'),
                ),
              ],
            ),
            const SizedBox(height: XSpace.md),

            // ---- Equaliser -------------------------------------------------
            Row(
              children: [
                Text('Equaliser',
                    style: Theme.of(context).textTheme.titleSmall),
                const Spacer(),
                Switch(
                  value: eq.enabled,
                  onChanged: (value) =>
                      player.setEqualizer(eq.withEnabled(value)),
                ),
              ],
            ),
            const SizedBox(height: XSpace.sm),
            SizedBox(
              height: 34,
              child: ListView(
                scrollDirection: Axis.horizontal,
                children: [
                  for (final preset in EqualizerSettings.presets.keys)
                    Padding(
                      padding: const EdgeInsets.only(right: XSpace.xs),
                      child: ActionChip(
                        label: Text(preset),
                        onPressed: () =>
                            player.setEqualizer(eq.applyPreset(preset)),
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: XSpace.md),
            Opacity(
              opacity: eq.enabled ? 1 : 0.45,
              child: IgnorePointer(
                ignoring: !eq.enabled,
                child: SizedBox(
                  height: 190,
                  child: Row(
                    children: [
                      for (var i = 0; i < eq.bands.length; i++)
                        Expanded(
                          child: _BandSlider(
                            band: eq.bands[i],
                            onChanged: (gain) =>
                                player.setEqualizer(eq.withBandGain(i, gain)),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),

            const Divider(height: XSpace.xl),

            // ---- Speed and pitch -------------------------------------------
            Text('Speed and pitch',
                style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: XSpace.sm),
            _ValueSlider(
              label: 'Speed',
              value: tempo.speed,
              min: TempoSettings.minSpeed,
              max: TempoSettings.maxSpeed,
              display: tempo.speedLabel,
              onChanged: (value) => player.setTempo(tempo.withSpeed(value)),
              onReset: () => player.setTempo(tempo.withSpeed(1)),
            ),
            _ValueSlider(
              label: 'Pitch',
              value: tempo.semitones,
              min: -TempoSettings.maxSemitones,
              max: TempoSettings.maxSemitones,
              display: tempo.pitchLabel,
              divisions: 48,
              onChanged: (value) => player.setTempo(tempo.withSemitones(value)),
              onReset: () => player.setTempo(tempo.withSemitones(0)),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: tempo.preservePitch,
              onChanged: (value) =>
                  player.setTempo(tempo.withPreservePitch(value)),
              title: const Text('Keep pitch when changing speed'),
              subtitle: Text(
                tempo.preservePitch
                    ? 'Slowing down keeps the original key.'
                    : 'Slowing down also lowers the pitch, like tape.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),

            const Divider(height: XSpace.xl),

            // ---- Loudness ---------------------------------------------------
            // Not under the equaliser, where it would read as another tone
            // control: it is a level thing, and the only setting here that is
            // about the *library* rather than about the track being played.
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              value: player.normalizeLoudness && player.supportsLoudnessMatch,
              onChanged: player.supportsLoudnessMatch
                  ? (value) => player.setNormalizeLoudness(enabled: value)
                  : null,
              title: const Text('Even out track loudness'),
              subtitle: Text(
                player.supportsLoudnessMatch
                    ? 'Brings quiet uploads up to meet the loud ones, without '
                        'flattening the track itself. A measured track is '
                        'moved by exactly the amount it is out by; the rest '
                        'are evened out as they play.'
                    : 'This backend has no filter that can do it. See '
                        'Settings → Diagnostics.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            const _LoudnessScanRow(),

            const Divider(height: XSpace.xl),

            // ---- Reverb -----------------------------------------------------
            _ReverbSection(player: player),
            const SizedBox(height: XSpace.sm),
          ],
        ),
      ),
    );
  }
}

/// Reverb controls, or an explanation of why there are none.
class _ReverbSection extends StatelessWidget {
  const _ReverbSection({required this.player});

  final PlayerController player;

  @override
  Widget build(BuildContext context) {
    final reverb = player.reverb;
    final supported = player.supportsReverb;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Text('Reverb', style: Theme.of(context).textTheme.titleSmall),
            const Spacer(),
            Switch(
              value: reverb.enabled && supported,
              onChanged: supported
                  ? (value) =>
                      player.setReverb(reverb.copyWith(enabled: value))
                  : null,
            ),
          ],
        ),
        if (!supported)
          Padding(
            padding: const EdgeInsets.only(top: XSpace.xs),
            child: Text(
              'This build of the audio backend cannot run a reverb. '
              'Windows can; Android cannot yet.',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: context.colors.textTertiary,
                  ),
            ),
          ),
        if (supported) ...[
          const SizedBox(height: XSpace.sm),
          SizedBox(
            height: 34,
            child: ListView(
              scrollDirection: Axis.horizontal,
              children: [
                for (final preset in ReverbSettings.presets.entries)
                  Padding(
                    padding: const EdgeInsets.only(right: XSpace.xs),
                    child: ActionChip(
                      label: Text(preset.key),
                      onPressed: () => player.setReverb(preset.value),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: XSpace.sm),
          Opacity(
            opacity: reverb.enabled ? 1 : 0.45,
            child: IgnorePointer(
              ignoring: !reverb.enabled,
              child: Column(
                children: [
                  // Mix first: it is the one people move, and the only one the
                  // engine can change without rebuilding the filter chain.
                  _ValueSlider(
                    label: 'Mix',
                    value: reverb.mix,
                    min: 0,
                    max: 1,
                    display: reverb.mixLabel,
                    onChanged: (value) =>
                        player.setReverb(reverb.copyWith(mix: value)),
                    onReset: () =>
                        player.setReverb(reverb.copyWith(mix: 0.28)),
                  ),
                  _ValueSlider(
                    label: 'Decay',
                    value: reverb.decaySeconds,
                    min: ReverbSettings.minDecaySeconds,
                    max: ReverbSettings.maxDecaySeconds,
                    display: reverb.decayLabel,
                    onChanged: (value) => player
                        .setReverb(reverb.copyWith(decaySeconds: value)),
                    onReset: () =>
                        player.setReverb(reverb.copyWith(decaySeconds: 2.2)),
                  ),
                  _ValueSlider(
                    label: 'Size',
                    value: reverb.size,
                    min: 0,
                    max: 1,
                    display: '${(reverb.size * 100).round()} %',
                    onChanged: (value) =>
                        player.setReverb(reverb.copyWith(size: value)),
                    onReset: () =>
                        player.setReverb(reverb.copyWith(size: 0.6)),
                  ),
                  _ValueSlider(
                    label: 'Damping',
                    value: reverb.damping,
                    min: 0,
                    max: 1,
                    display: '${(reverb.damping * 100).round()} %',
                    onChanged: (value) =>
                        player.setReverb(reverb.copyWith(damping: value)),
                    onReset: () =>
                        player.setReverb(reverb.copyWith(damping: 0.5)),
                  ),
                  _ValueSlider(
                    label: 'Pre-delay',
                    value: reverb.preDelayMs,
                    min: 0,
                    max: ReverbSettings.maxPreDelayMs,
                    display: reverb.preDelayLabel,
                    onChanged: (value) =>
                        player.setReverb(reverb.copyWith(preDelayMs: value)),
                    onReset: () =>
                        player.setReverb(reverb.copyWith(preDelayMs: 24)),
                  ),
                  _ValueSlider(
                    label: 'Width',
                    value: reverb.width,
                    min: 0,
                    max: 1,
                    display: '${(reverb.width * 100).round()} %',
                    onChanged: (value) =>
                        player.setReverb(reverb.copyWith(width: value)),
                    onReset: () =>
                        player.setReverb(reverb.copyWith(width: 1)),
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _BandSlider extends StatelessWidget {
  const _BandSlider({required this.band, required this.onChanged});

  final EqBand band;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) => Column(
        children: [
          SizedBox(
            width: 30,
            child: Text(
              band.gainDb == 0 ? '0' : band.gainDb.toStringAsFixed(0),
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: band.gainDb == 0
                    ? context.colors.textTertiary
                    : context.colors.accent,
              ),
            ),
          ),
          Expanded(
            child: RotatedBox(
              quarterTurns: 3,
              child: Slider(
                value: band.gainDb,
                min: -EqualizerSettings.maxGainDb,
                max: EqualizerSettings.maxGainDb,
                onChanged: onChanged,
              ),
            ),
          ),
          Text(
            band.label.replaceAll(' Hz', '').replaceAll(' kHz', 'k'),
            style: TextStyle(fontSize: 9.5, color: context.colors.textTertiary),
          ),
        ],
      );
}

class _ValueSlider extends StatelessWidget {
  const _ValueSlider({
    required this.label,
    required this.value,
    required this.min,
    required this.max,
    required this.display,
    required this.onChanged,
    required this.onReset,
    this.divisions,
  });

  final String label;
  final double value;
  final double min;
  final double max;
  final String display;
  final int? divisions;
  final ValueChanged<double> onChanged;
  final VoidCallback onReset;

  /// Room for the longest label the reverb has — "Pre-delay" — at the largest
  /// text scale the app allows. At 52 it wrapped onto a second line inside a
  /// row sized for one, which is what made the reverb controls look broken.
  static const double _labelWidth = 76;

  /// Same for the readout: "1000 ms" and "-12 st" both have to fit on one line.
  static const double _valueWidth = 66;

  @override
  Widget build(BuildContext context) => Row(
        children: [
          SizedBox(
            width: _labelWidth,
            child: Text(
              label,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ),
          Expanded(
            child: Slider(
              value: value.clamp(min, max),
              min: min,
              max: max,
              divisions: divisions,
              onChanged: onChanged,
            ),
          ),
          SizedBox(
            width: _valueWidth,
            child: Text(
              display,
              textAlign: TextAlign.right,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                color: context.colors.textSecondary,
              ),
            ),
          ),
          IconButton(
            iconSize: 15,
            tooltip: 'Reset',
            icon: const Icon(Icons.refresh),
            onPressed: onReset,
          ),
        ],
      );
}

/// The measuring half of the loudness match: how much of the library has a
/// number yet, and the button that goes and gets the rest.
///
/// Separate from the switch above it because they are two different things.
/// The switch says what to do with a measurement; this says whether there is
/// one. Measuring means decoding every file, which is minutes of work on a
/// large library and is not something to start behind somebody's back — so it
/// is offered, with a count, and it can be stopped.
class _LoudnessScanRow extends ConsumerStatefulWidget {
  const _LoudnessScanRow();

  @override
  ConsumerState<_LoudnessScanRow> createState() => _LoudnessScanRowState();
}

class _LoudnessScanRowState extends ConsumerState<_LoudnessScanRow> {
  /// Null until the backend has been asked whether it can measure at all.
  bool? _supported;

  /// How many are still unmeasured, read once per open rather than per frame:
  /// it is a COUNT over the whole library.
  int _pending = 0;

  @override
  void initState() {
    super.initState();
    final service = ref.read(loudnessProvider);
    _pending = service.pendingCount;
    unawaited(
      service.isSupported.then((supported) {
        if (mounted) setState(() => _supported = supported);
      }),
    );
  }

  Future<void> _scan(LoudnessService service) async {
    await service.scanAll();
    if (mounted) setState(() => _pending = service.pendingCount);
  }

  @override
  Widget build(BuildContext context) {
    // Nothing at all where it cannot be done, rather than a disabled control:
    // the switch above already explains that backend, and saying it twice is
    // not saying it better.
    if (_supported != true) return const SizedBox.shrink();

    final service = ref.watch(loudnessProvider);

    return ValueListenableBuilder<LoudnessProgress>(
      valueListenable: service.progress,
      builder: (context, progress, _) {
        if (progress.running) {
          return Padding(
            padding: const EdgeInsets.only(top: XSpace.sm),
            child: Row(
              children: [
                SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    value: progress.total > 0 ? progress.fraction : null,
                  ),
                ),
                const SizedBox(width: XSpace.md),
                Expanded(
                  child: Text(
                    'Measuring ${progress.done} of ${progress.total}',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
                TextButton(
                  onPressed: service.stop,
                  child: const Text('Stop'),
                ),
              ],
            ),
          );
        }

        if (_pending == 0) {
          return Padding(
            padding: const EdgeInsets.only(top: XSpace.sm),
            child: Text(
              'Every downloaded track has been measured.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          );
        }

        return Padding(
          padding: const EdgeInsets.only(top: XSpace.sm),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '${Fmt.count(_pending, 'track')} not measured yet.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              TextButton(
                onPressed: () => unawaited(_scan(service)),
                child: const Text('Measure now'),
              ),
            ],
          ),
        );
      },
    );
  }
}
