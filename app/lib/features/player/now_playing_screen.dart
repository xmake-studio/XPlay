import 'package:flutter/material.dart' hide RepeatMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../providers.dart';
import '../../ui/playback_icons.dart';
import '../../ui/widgets/track_artwork.dart';
import '../library/bulk_actions.dart';
import 'lyrics_view.dart';
import 'variants_sheet.dart';

/// Full-screen view of the current track: artwork, lyrics and queue.
class NowPlayingScreen extends ConsumerWidget {
  const NowPlayingScreen({super.key});

  static Future<void> open(BuildContext context) => Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const NowPlayingScreen()),
      );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final player = ref.watch(playerProvider);
    final track = player.currentTrack;
    final isWide = MediaQuery.sizeOf(context).width >= XSpace.compactBreakpoint;

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.keyboard_arrow_down),
          tooltip: 'Close',
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: const Text('Now playing'),
        actions: [
          if (track != null)
            IconButton(
              icon: const Icon(Icons.auto_awesome_motion_outlined),
              tooltip: 'Other versions',
              onPressed: () => showVariantsSheet(context, track),
            ),
        ],
      ),
      body: track == null
          ? const Center(child: Text('Nothing playing'))
          : isWide
              ? Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: _TrackPanel(track: track)),
                    const VerticalDivider(width: 1),
                    const Expanded(child: LyricsView()),
                  ],
                )
              : Column(
                  children: [
                    _TrackPanel(track: track, compact: true),
                    const Divider(height: 1),
                    const Expanded(child: LyricsView()),
                  ],
                ),
    );
  }
}

class _TrackPanel extends ConsumerWidget {
  const _TrackPanel({required this.track, this.compact = false});

  final Track track;
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final player = ref.watch(playerProvider);

    return Padding(
      padding: const EdgeInsets.all(XSpace.xl),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          TrackArtwork(
            track: track,
            size: compact ? 132 : 260,
            radius: XRadius.allLarge,
          ),
          const SizedBox(height: XSpace.xl),
          Text(
            track.title,
            textAlign: TextAlign.center,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.titleLarge,
          ),
          const SizedBox(height: XSpace.xs),
          Text(
            track.displayArtist,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyMedium,
          ),
          if (track.album != null) ...[
            const SizedBox(height: 2),
            Text(
              track.album!,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          const SizedBox(height: XSpace.lg),
          if (track.audio != null)
            Wrap(
              spacing: XSpace.xs,
              alignment: WrapAlignment.center,
              children: [
                _Pill(text: Fmt.audioSummary(track.audio!)),
                if (track.audio!.isClip)
                  const _Pill(text: 'Part of a longer recording'),
                if (!track.variant.isOriginal)
                  _Pill(text: track.variant.label),
              ],
            ),
          const SizedBox(height: XSpace.md),
          _ListeningStats(track: track),
          if (track.artworkPath == null) ...[
            const SizedBox(height: XSpace.md),
            // The lyrics panel beside this one has always offered to search
            // again; the cover, which is the larger thing on the screen and the
            // one more often wrong, offered nothing.
            _FindArtworkButton(track: track),
          ],
          const SizedBox(height: XSpace.xl),
          _Scrubber(),
          const SizedBox(height: XSpace.md),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              IconButton(
                iconSize: 22,
                tooltip: player.shuffle.label,
                onPressed: player.toggleShuffle,
                icon: Icon(
                  player.shuffle.icon,
                  color: player.shuffle.isOn
                      ? context.colors.accent
                      : context.colors.textTertiary,
                ),
              ),
              const SizedBox(width: XSpace.md),
              IconButton(
                iconSize: 30,
                onPressed: player.previous,
                icon: const Icon(Icons.skip_previous),
              ),
              const SizedBox(width: XSpace.sm),
              Material(
                color: context.colors.accent,
                shape: const CircleBorder(),
                child: InkWell(
                  customBorder: const CircleBorder(),
                  // See the player bar: the theme's surface hover colour over
                  // the accent reads as the button going dead.
                  hoverColor:
                      context.colors.accentBright.withValues(alpha: 0.45),
                  onTap: player.togglePlayPause,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Icon(
                      player.isPlaying ? Icons.pause : Icons.play_arrow,
                      size: 30,
                      color: context.colors.textOnAccent,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: XSpace.sm),
              IconButton(
                iconSize: 30,
                onPressed: player.next,
                icon: const Icon(Icons.skip_next),
              ),
              const SizedBox(width: XSpace.md),
              IconButton(
                iconSize: 22,
                tooltip: player.repeat.label,
                onPressed: player.cycleRepeat,
                icon: Icon(
                  player.repeat == RepeatMode.one
                      ? Icons.repeat_one
                      : Icons.repeat,
                  color: player.repeat == RepeatMode.off
                      ? context.colors.textTertiary
                      : context.colors.accent,
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// What the library has recorded about listening to this track.
///
/// The count has been kept since the first version — half the track or thirty
/// seconds counts as a play, the scrobbler rule — and until now nothing ever
/// showed it. The total is that count times the track's length, which is what
/// the count means; it is presented as "about" because a play is a threshold,
/// not a stopwatch.
class _ListeningStats extends StatelessWidget {
  const _ListeningStats({required this.track});

  final Track track;

  @override
  Widget build(BuildContext context) {
    if (track.playCount == 0) {
      return Text(
        'Not played yet',
        style: Theme.of(context).textTheme.bodySmall,
      );
    }

    final listened = track.duration * track.playCount;
    final lastPlayed = track.lastPlayedAt;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(
          '${Fmt.count(track.playCount, 'play')} · '
          'about ${Fmt.durationLong(listened)} listened',
          textAlign: TextAlign.center,
          style: Theme.of(context).textTheme.bodyMedium,
        ),
        if (lastPlayed != null)
          Text(
            'Last played ${Fmt.relativeDate(lastPlayed)}',
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodySmall,
          ),
      ],
    );
  }
}

/// Offers a fresh artwork and lyrics lookup for a track that has no cover.
class _FindArtworkButton extends ConsumerStatefulWidget {
  const _FindArtworkButton({required this.track});

  final Track track;

  @override
  ConsumerState<_FindArtworkButton> createState() => _FindArtworkButtonState();
}

class _FindArtworkButtonState extends ConsumerState<_FindArtworkButton> {
  bool _searching = false;

  Future<void> _search() async {
    setState(() => _searching = true);
    try {
      await BulkActions.refetchArtworkAndLyrics(
        context,
        ref,
        [widget.track],
      );
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  @override
  Widget build(BuildContext context) => OutlinedButton.icon(
        onPressed: _searching ? null : _search,
        icon: const Icon(Icons.image_search, size: 16),
        label: Text(_searching ? 'Searching' : 'Try to find artwork'),
      );
}

class _Scrubber extends ConsumerStatefulWidget {
  @override
  ConsumerState<_Scrubber> createState() => _ScrubberState();
}

class _ScrubberState extends ConsumerState<_Scrubber> {
  double? _dragging;

  @override
  Widget build(BuildContext context) {
    final player = ref.watch(playerProvider);
    final total = player.duration.inMilliseconds.toDouble();
    final current = _dragging ?? player.position.inMilliseconds.toDouble();

    return Column(
      children: [
        Slider(
          value: total <= 0 ? 0 : current.clamp(0, total),
          max: total <= 0 ? 1 : total,
          onChanged:
              total <= 0 ? null : (value) => setState(() => _dragging = value),
          onChangeEnd: (value) {
            setState(() => _dragging = null);
            player.seek(Duration(milliseconds: value.round()));
          },
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: XSpace.sm),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                Fmt.duration(Duration(milliseconds: current.round())),
                style: Theme.of(context).textTheme.bodySmall,
              ),
              Text(
                Fmt.duration(player.duration),
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _Pill extends StatelessWidget {
  const _Pill({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: XSpace.sm, vertical: 3),
        decoration: BoxDecoration(
          border: Border.all(color: context.colors.divider),
          borderRadius: XRadius.allSmall,
        ),
        child: Text(
          text,
          style: TextStyle(fontSize: 11, color: context.colors.textTertiary),
        ),
      );
}
