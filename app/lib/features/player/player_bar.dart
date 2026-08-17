// Flutter ships its own RepeatMode for animations; ours is the playback one.
import 'package:flutter/material.dart' hide RepeatMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../providers.dart';
import '../../ui/playback_icons.dart';
import '../../ui/widgets/track_artwork.dart';
import '../library/collection_screen.dart';
import '../library/track_menu.dart';
import 'effects_sheet.dart';
import 'now_playing_screen.dart';
import 'variants_sheet.dart';

/// The persistent transport bar.
class PlayerBar extends ConsumerWidget {
  const PlayerBar({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // The library's row, so the heart reflects liking it from here. See
    // [currentTrackProvider].
    final track = ref.watch(currentTrackProvider).track;
    final isWide = MediaQuery.sizeOf(context).width >= XSpace.compactBreakpoint;

    return Container(
      height: XSpace.playerBarHeight,
      color: context.colors.surface,
      padding: const EdgeInsets.symmetric(horizontal: XSpace.md),
      child: track == null
          ? const _IdleBar()
          : Row(
              children: [
                Expanded(
                  flex: isWide ? 3 : 5,
                  child: _NowPlaying(track: track),
                ),
                if (isWide)
                  Expanded(
                    flex: 5,
                    child: const _TransportWithSeek(),
                  )
                else
                  const _CompactTransport(),
                if (isWide)
                  const Expanded(flex: 3, child: _RightControls()),
              ],
            ),
    );
  }
}

class _IdleBar extends StatelessWidget {
  const _IdleBar();

  @override
  Widget build(BuildContext context) => Row(
        children: [
          Icon(Icons.music_note, size: 18, color: context.colors.textTertiary),
          const SizedBox(width: XSpace.md),
          Text(
            'Nothing playing',
            style: Theme.of(context).textTheme.bodyMedium,
          ),
        ],
      );
}

class _NowPlaying extends ConsumerWidget {
  const _NowPlaying({required this.track});

  final Track track;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Row(
        children: [
          // Artwork and title open the full player, the way every other music
          // app behaves.
          Expanded(
            child: InkWell(
              onTap: () => NowPlayingScreen.open(context),
              child: Row(
                children: [
                  TrackArtwork(track: track, size: 44),
                  const SizedBox(width: XSpace.md),
                  Expanded(
                    child: Column(
                      mainAxisAlignment: MainAxisAlignment.center,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          track.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            fontWeight: FontWeight.w600,
                            color: context.colors.textPrimary,
                          ),
                        ),
                        // The artist opens their page, as it does everywhere
                        // else. Its own gesture rather than the row's, so the
                        // cover and the title still open the full player and
                        // the two do not fight over the same tap.
                        _ArtistLink(track: track),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
          IconButton(
            iconSize: 17,
            tooltip: track.favorite ? 'Unlike' : 'Like',
            icon: Icon(
              track.favorite ? Icons.favorite : Icons.favorite_border,
              color: track.favorite ? context.colors.accent : context.colors.textTertiary,
            ),
            onPressed: () {
              ref
                  .read(libraryProvider)
                  .setFavorite(track.id, favorite: !track.favorite);
              invalidateLibraryFrom(ref);
            },
          ),
          // The same menu the row in the library offers, on the track that is
          // actually playing. Everything in it — pick a source, edit the
          // details, add to a playlist — used to mean first going and finding
          // the song in a library of thousands, which is a strange thing to
          // have to do about the one track the app is already showing you.
          const _TrackMenuButton(),
        ],
      );
}

/// The artist line, which goes to their page.
class _ArtistLink extends ConsumerStatefulWidget {
  const _ArtistLink({required this.track});

  final Track track;

  @override
  ConsumerState<_ArtistLink> createState() => _ArtistLinkState();
}

class _ArtistLinkState extends ConsumerState<_ArtistLink> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovering = true),
        onExit: (_) => setState(() => _hovering = false),
        child: GestureDetector(
          onTap: () => openArtistOf(context, ref, widget.track),
          child: Text(
            widget.track.displayArtist,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11.5,
              color: _hovering
                  ? context.colors.textPrimary
                  : context.colors.textTertiary,
              decoration: _hovering ? TextDecoration.underline : null,
              decorationColor: context.colors.textPrimary,
            ),
          ),
        ),
      );
}

/// Opens the track menu for whatever is playing.
///
/// Anchored to the button rather than to the pointer, so it lands in the same
/// place however it was reached. The menu draws itself inside the available
/// space, which from a control this close to the bottom edge means upwards.
class _TrackMenuButton extends ConsumerStatefulWidget {
  const _TrackMenuButton();

  @override
  ConsumerState<_TrackMenuButton> createState() => _TrackMenuButtonState();
}

class _TrackMenuButtonState extends ConsumerState<_TrackMenuButton> {
  final GlobalKey _anchor = GlobalKey();

  @override
  Widget build(BuildContext context) => IconButton(
        key: _anchor,
        iconSize: 17,
        tooltip: 'More',
        icon: Icon(Icons.more_vert, color: context.colors.textTertiary),
        onPressed: () {
          final track = ref.read(currentTrackProvider).track;
          if (track == null) return;
          showTrackMenuFor(context, ref, track, anchor: _anchor);
        },
      );
}

class _TransportWithSeek extends ConsumerWidget {
  const _TransportWithSeek();

  /// Heights that add up to less than [XSpace.playerBarHeight].
  ///
  /// Material's default icon buttons and slider are each 48 high, so stacking
  /// them naturally comes to 98 in a 72-high bar and the bottom of the seek bar
  /// is simply cut off. Both rows are pinned instead.
  static const double _buttonsHeight = 38;
  static const double _seekHeight = 26;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Column(
        mainAxisAlignment: MainAxisAlignment.center,
        mainAxisSize: MainAxisSize.min,
        children: const [
          SizedBox(height: _buttonsHeight, child: _TransportButtons()),
          SizedBox(height: _seekHeight, child: _SeekBar()),
        ],
      );
}

class _CompactTransport extends StatelessWidget {
  const _CompactTransport();

  @override
  Widget build(BuildContext context) => const _TransportButtons();
}

class _TransportButtons extends ConsumerWidget {
  const _TransportButtons();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final player = ref.watch(playerProvider);

    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        IconButton(
          iconSize: 19,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 34, height: 34),
          tooltip: 'Previous',
          icon: const Icon(Icons.skip_previous),
          onPressed: player.previous,
        ),
        const SizedBox(width: XSpace.xs),
        // A plain container rather than a FloatingActionButton: no elevation
        // animation, no splash, no rebuild cost.
        Material(
          color: context.colors.accent,
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            // The theme's hover colour is a grey meant for a surface, and laid
            // over the accent it turned the one bright control on screen
            // muddy-dark on approach. Hovering should brighten it.
            hoverColor: context.colors.accentBright.withValues(alpha: 0.45),
            onTap: player.togglePlayPause,
            child: Padding(
              padding: const EdgeInsets.all(7),
              child: Icon(
                player.isPlaying ? Icons.pause : Icons.play_arrow,
                size: 21,
                color: context.colors.textOnAccent,
              ),
            ),
          ),
        ),
        const SizedBox(width: XSpace.xs),
        IconButton(
          iconSize: 19,
          padding: EdgeInsets.zero,
          constraints: const BoxConstraints.tightFor(width: 34, height: 34),
          tooltip: 'Next',
          icon: const Icon(Icons.skip_next),
          onPressed: player.next,
        ),
      ],
    );
  }
}

class _SeekBar extends ConsumerStatefulWidget {
  const _SeekBar();

  @override
  ConsumerState<_SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends ConsumerState<_SeekBar> {
  /// Position being dragged, or null when not dragging.
  ///
  /// While the user drags, the slider must follow the finger rather than the
  /// engine's reported position, or it fights the incoming position stream.
  double? _dragging;

  @override
  Widget build(BuildContext context) {
    final player = ref.watch(playerProvider);
    final total = player.duration.inMilliseconds.toDouble();
    final current = _dragging ?? player.position.inMilliseconds.toDouble();

    return Row(
      children: [
        _TimeLabel(Duration(milliseconds: current.round())),
        Expanded(
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 5),
            ),
            child: Slider(
              value: total <= 0 ? 0 : current.clamp(0, total),
              max: total <= 0 ? 1 : total,
              onChanged: total <= 0
                  ? null
                  : (value) => setState(() => _dragging = value),
              onChangeEnd: (value) {
                setState(() => _dragging = null);
                player.seek(Duration(milliseconds: value.round()));
              },
            ),
          ),
        ),
        _TimeLabel(player.duration),
      ],
    );
  }
}

class _TimeLabel extends StatelessWidget {
  const _TimeLabel(this.value);

  final Duration value;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: 40,
        child: Text(
          Fmt.duration(value),
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: 11,
            color: context.colors.textTertiary,
            fontFeatures: [FontFeature.tabularFigures()],
          ),
        ),
      );
}

class _RightControls extends ConsumerWidget {
  const _RightControls();

  /// The square each icon sits in.
  ///
  /// Material's default is 48, and four of those plus the volume control need
  /// more than the right third of the bar has on any window narrower than
  /// about 1150 — so the row overflowed on every medium-width window instead of
  /// tightening.
  static const double buttonSize = 34;

  static const double _volumeIconWidth = 17;
  static const double _iconsWidth = 4 * buttonSize + _volumeIconWidth;

  /// The slider's full width, and the width below which it is dropped.
  ///
  /// A slider a thumb-and-a-half wide is not a control anybody can aim at, and
  /// the icon beside it still says whether sound is on. The full player carries
  /// a volume slider of its own for the windows too narrow to keep this one.
  static const double _sliderWidth = 92;
  static const double _minSliderWidth = 56;

  @override
  Widget build(BuildContext context, WidgetRef ref) => LayoutBuilder(
        builder: (context, constraints) {
          final room = constraints.maxWidth - _iconsWidth;
          return _Controls(
            sliderWidth: room < _minSliderWidth
                ? null
                : (room < _sliderWidth ? room : _sliderWidth),
          );
        },
      );
}

/// A button that is the size it draws rather than a phone's touch target.
class _BarIconButton extends StatelessWidget {
  const _BarIconButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  final String tooltip;
  final Widget icon;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) => IconButton(
        iconSize: 17,
        padding: EdgeInsets.zero,
        // Without this Material wraps the button in a 48-pixel touch target
        // regardless of the constraints below, and the row is 14 pixels wider
        // per button than it measures.
        style: IconButton.styleFrom(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        constraints: const BoxConstraints.tightFor(
          width: _RightControls.buttonSize,
          height: _RightControls.buttonSize,
        ),
        tooltip: tooltip,
        onPressed: onPressed,
        icon: icon,
      );
}

class _Controls extends ConsumerWidget {
  const _Controls({required this.sliderWidth});

  /// Width for the volume slider, or null to leave it out.
  final double? sliderWidth;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final player = ref.watch(playerProvider);

    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        // The tooltip names the mode that is on, and the icon differs per
        // mode: "shuffle is on somehow" was all this could previously say.
        // Sized from the outside, because `constraints` on a PopupMenuButton
        // belongs to the menu it opens rather than to the button that opens it.
        SizedBox(
          width: _RightControls.buttonSize,
          height: _RightControls.buttonSize,
          child: PopupMenuButton<ShuffleMode>(
            tooltip: player.shuffle.label,
            initialValue: player.shuffle,
            onSelected: player.setShuffle,
            padding: EdgeInsets.zero,
            iconSize: 17,
            icon: Icon(
              player.shuffle.icon,
              size: 17,
              color:
                  player.shuffle.isOn ? context.colors.accent : context.colors.textTertiary,
            ),
            itemBuilder: (context) => [
              for (final mode in ShuffleMode.values)
                PopupMenuItem(
                  value: mode,
                  child: Row(
                    children: [
                      Icon(
                        mode.icon,
                        size: 16,
                        color: mode == player.shuffle
                            ? context.colors.accent
                            : context.colors.textTertiary,
                      ),
                      const SizedBox(width: XSpace.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(mode.label),
                            Text(
                              mode.blurb,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        _BarIconButton(
          tooltip: player.repeat.label,
          onPressed: player.cycleRepeat,
          icon: Icon(
            player.repeat == RepeatMode.one
                ? Icons.repeat_one
                : Icons.repeat,
            color: context.colors.accent,
          ),
        ),
        // Other versions used to live only behind the full player's app bar,
        // three interactions deep. It is a per-track action like the effects
        // panel beside it, and belongs where the track is.
        _BarIconButton(
          tooltip: 'Other versions',
          onPressed: player.currentTrack == null
              ? null
              : () => showVariantsSheet(context, player.currentTrack!),
          icon: Icon(
            Icons.auto_awesome_motion_outlined,
            color: context.colors.textTertiary,
          ),
        ),
        _BarIconButton(
          tooltip: 'Effects',
          onPressed: () => showEffectsSheet(context),
          icon: Icon(
            Icons.tune,
            color: player.equalizer.isActive || player.tempo.isActive
                ? context.colors.accent
                : context.colors.textTertiary,
          ),
        ),
        _VolumeControl(sliderWidth: sliderWidth),
      ],
    );
  }
}

class _VolumeControl extends ConsumerWidget {
  const _VolumeControl({required this.sliderWidth});

  /// Width for the slider, or null to show the icon on its own.
  final double? sliderWidth;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final player = ref.watch(playerProvider);
    final curve = player.volumeCurve;

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(
          player.volume <= 0
              ? Icons.volume_off
              : player.volume < 0.5
                  ? Icons.volume_down
                  : Icons.volume_up,
          size: 17,
          color: context.colors.textTertiary,
        ),
        if (sliderWidth != null)
          SizedBox(
            width: sliderWidth,
            child: Tooltip(
              // The number that actually matters is the attenuation, so show
              // it.
              message: '${curve.formatDecibels(player.volume)} '
                  '(${curve.percentFor(player.volume)}%)',
              child: SliderTheme(
                data: SliderTheme.of(context).copyWith(
                  trackHeight: 3,
                  thumbShape:
                      const RoundSliderThumbShape(enabledThumbRadius: 5),
                ),
                child: Slider(
                  value: player.volume,
                  onChanged: player.setVolume,
                ),
              ),
            ),
          ),
      ],
    );
  }
}
