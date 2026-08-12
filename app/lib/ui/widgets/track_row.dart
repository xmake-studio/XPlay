import 'package:flutter/material.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import 'context_menu.dart';
import 'playing_bars.dart';
import 'track_artwork.dart';

/// A single row in a track list.
///
/// Fixed height and no animation: this is the widget that appears thousands of
/// times, so it stays a plain [Row] with no implicit animations, no ink ripple
/// and no per-row state.
class TrackRow extends StatelessWidget {
  const TrackRow({
    required this.track,
    required this.onTap,
    this.isCurrent = false,
    this.isPlaying = false,
    this.onToggleFavorite,
    this.onMenu,
    this.onLongPress,
    this.trailing,
    this.leading,
    this.selectable = false,
    this.selected = false,
    this.onToggleSelected,
    this.onContextMenu,
    super.key,
  });

  final Track track;
  final VoidCallback onTap;
  final bool isCurrent;
  final bool isPlaying;
  final VoidCallback? onToggleFavorite;

  /// Opens the row's menu, told where its own button is so the popup can be
  /// anchored to it rather than to the middle of the window.
  final void Function(Offset position)? onMenu;

  /// Starts a selection, the way a long press does everywhere else.
  final VoidCallback? onLongPress;

  /// Opens the row's context menu at a pointer position.
  final void Function(Offset position)? onContextMenu;

  /// Replaces the duration column, for screens that need something else there.
  final Widget? trailing;

  /// Drawn before the artwork: a drag handle or a position number.
  final Widget? leading;

  /// True while the list is in selection mode, which turns a tap into a
  /// selection rather than a play.
  ///
  /// The tick box itself is drawn either way. Hiding it until selection mode
  /// was on made the mode both invisible and hard to reach — the only ways in
  /// were a long press and a toolbar button whose icon nobody could read — and
  /// it took the artwork's place, so ticking a row meant losing sight of the
  /// cover that told you which row it was.
  final bool selectable;
  final bool selected;
  final VoidCallback? onToggleSelected;

  @override
  Widget build(BuildContext context) {
    final titleColour =
        isCurrent ? context.colors.accent : context.colors.textPrimary;

    final row = SizedBox(
      height: XSpace.rowHeight,
      child: Material(
        color: selected
            ? context.colors.accentWash
            : isCurrent
                ? context.colors.accentWash
                : Colors.transparent,
        child: InkWell(
          onTap: selectable ? (onToggleSelected ?? onTap) : onTap,
          onLongPress: onLongPress,
          hoverColor: context.colors.surfaceHover,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: XSpace.md),
            child: Row(
              children: [
                ?leading,
                if (onToggleSelected != null)
                  SizedBox(
                    width: 32,
                    child: Checkbox(
                      value: selected,
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize:
                          MaterialTapTargetSize.shrinkWrap,
                      onChanged: (_) => onToggleSelected!(),
                    ),
                  ),
                _Artwork(
                  track: track,
                  isCurrent: isCurrent,
                  isPlaying: isPlaying,
                ),
                const SizedBox(width: XSpace.md),
                Expanded(
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              track.title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w500,
                                color: titleColour,
                              ),
                            ),
                          ),
                          if (!track.variant.isOriginal) ...[
                            const SizedBox(width: XSpace.sm),
                            _VariantBadge(variant: track.variant),
                          ],
                        ],
                      ),
                      const SizedBox(height: 1),
                      Text(
                        track.displayArtist,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11.5,
                          color: context.colors.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
                if (!track.isDownloaded)
                  Padding(
                    padding: EdgeInsets.only(right: XSpace.sm),
                    child: Tooltip(
                      message: 'Not downloaded',
                      child: Icon(
                        Icons.cloud_outlined,
                        size: 15,
                        color: context.colors.textTertiary,
                      ),
                    ),
                  ),
                if (onToggleFavorite != null)
                  _IconAction(
                    icon: track.favorite ? Icons.star : Icons.star_border,
                    colour: track.favorite
                        ? context.colors.accent
                        : context.colors.textTertiary,
                    tooltip: track.favorite ? 'Remove star' : 'Star',
                    onTap: onToggleFavorite!,
                  ),
                SizedBox(
                  width: 48,
                  child: trailing ??
                      Text(
                        Fmt.duration(track.duration),
                        textAlign: TextAlign.right,
                        style: TextStyle(
                          fontSize: 12,
                          color: context.colors.textTertiary,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                ),
                if (onMenu != null) _MenuButton(onOpen: onMenu!),
              ],
            ),
          ),
        ),
      ),
    );

    final menu = onContextMenu;
    if (menu == null) return row;
    return ContextMenuRegion(onRequested: menu, child: row);
  }
}

/// The cover, with the playing indicator laid over it.
///
/// The indicator used to *replace* the artwork, which was academic while no
/// row drew any, and would now mean the one track you are looking at is the
/// one whose cover you cannot see.
class _Artwork extends StatelessWidget {
  const _Artwork({
    required this.track,
    required this.isCurrent,
    required this.isPlaying,
  });

  final Track track;
  final bool isCurrent;
  final bool isPlaying;

  @override
  Widget build(BuildContext context) {
    final artwork = TrackArtwork(track: track, size: 36);
    if (!isCurrent) return artwork;

    return SizedBox(
      width: 36,
      height: 36,
      child: Stack(
        fit: StackFit.expand,
        children: [
          artwork,
          DecoratedBox(
            decoration: BoxDecoration(
              color: context.colors.scrim,
              borderRadius: XRadius.allSmall,
            ),
            child: Center(child: PlayingBars(animate: isPlaying, size: 15)),
          ),
        ],
      ),
    );
  }
}

class _VariantBadge extends StatelessWidget {
  const _VariantBadge({required this.variant});

  final TrackVariant variant;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
        decoration: BoxDecoration(
          border: Border.all(color: context.colors.divider),
          borderRadius: XRadius.allSmall,
        ),
        child: Text(
          variant.label,
          style: TextStyle(
            fontSize: 9.5,
            fontWeight: FontWeight.w600,
            color: context.colors.textTertiary,
            letterSpacing: 0.3,
          ),
        ),
      );
}

/// The `⋯` button, which reports where it is so the menu opens beneath it.
class _MenuButton extends StatelessWidget {
  const _MenuButton({required this.onOpen});

  final void Function(Offset position) onOpen;

  @override
  Widget build(BuildContext context) => _IconAction(
        icon: Icons.more_horiz,
        colour: context.colors.textTertiary,
        tooltip: 'More',
        onTap: () {
          final box = context.findRenderObject() as RenderBox?;
          onOpen(
            box == null
                ? Offset.zero
                : box.localToGlobal(box.size.bottomLeft(Offset.zero)),
          );
        },
      );
}

class _IconAction extends StatelessWidget {
  const _IconAction({
    required this.icon,
    required this.colour,
    required this.tooltip,
    required this.onTap,
  });

  final IconData icon;
  final Color colour;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: tooltip,
        child: InkResponse(
          onTap: onTap,
          radius: 16,
          child: Padding(
            padding: const EdgeInsets.all(6),
            child: Icon(icon, size: 16, color: colour),
          ),
        ),
      );
}
