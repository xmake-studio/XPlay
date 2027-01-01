import 'package:flutter/material.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import 'artist_links.dart';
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
    this.onArtworkTap,
    this.onArtistTap,
    this.showAdded = false,
    this.addedAt,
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

  /// Tapping the cover of the row that is *already* playing.
  ///
  /// Only wired while [isCurrent]: on any other row the cover is part of the
  /// row, and tapping it plays the track like the rest of it does. On the
  /// playing row there is nothing to start, and the cover is the same handle
  /// that opens the full player from the player bar.
  final VoidCallback? onArtworkTap;

  /// Tapping one of the names on the credit line.
  ///
  /// Given the name that was clicked rather than the track, because a track
  /// with a guest on it has more than one artist and the row is the only place
  /// that knows which of them the pointer was over.
  final void Function(String artist)? onArtistTap;

  /// Draws the "Date added" column, holding [addedAt] or nothing when the date
  /// is not known. The width is [addedWidth] either way, so rows line up.
  final bool showAdded;
  final DateTime? addedAt;

  static const double addedWidth = 104;

  /// Replaces the duration column, for screens that need something else there.
  final Widget? trailing;

  /// Drawn before the artwork: a drag handle or a position number.
  final Widget? leading;

  /// True while the list is in selection mode, which turns a tap into a
  /// selection rather than a play.
  ///
  /// The tick box is only drawn in selection mode: a permanent box on every row
  /// is clutter, and the mode is still reachable by a long press or the
  /// toolbar's button. When it does appear it sits beside the artwork rather
  /// than in its place, so a ticked row still shows the cover that identifies
  /// it.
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
                if (selectable && onToggleSelected != null)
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
                  // Not while selecting: there a tap anywhere on the row,
                  // cover included, ticks it.
                  onTap: selectable ? null : onArtworkTap,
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
                      ArtistLinks(
                        track: track,
                        // Not while selecting: there every part of the row
                        // ticks it, and a link that navigated away instead
                        // would lose the selection being built.
                        onTap: selectable ? null : onArtistTap,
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
                if (showAdded)
                  SizedBox(
                    width: addedWidth,
                    child: switch (addedAt) {
                      null => null,
                      final date => Tooltip(
                          message: 'Added ${Fmt.date(date)}',
                          waitDuration: const Duration(milliseconds: 600),
                          child: Text(
                            Fmt.relativeDate(date),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: context.colors.textTertiary,
                            ),
                          ),
                        ),
                    },
                  ),
                if (onToggleFavorite != null)
                  _IconAction(
                    icon: track.favorite ? Icons.favorite : Icons.favorite_border,
                    colour: track.favorite
                        ? context.colors.accent
                        : context.colors.textTertiary,
                    tooltip: track.favorite ? 'Unlike' : 'Like',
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

/// Whether there is room for the "Date added" column.
bool showsAddedColumn(BuildContext context) =>
    MediaQuery.sizeOf(context).width >= XSpace.compactBreakpoint;

/// Names the columns whose contents do not explain themselves.
///
/// Laid out like the end of a [TrackRow], so the title stands over its dates.
class TrackColumnTitles extends StatelessWidget {
  const TrackColumnTitles({super.key});

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: XSpace.md,
          vertical: XSpace.xs,
        ),
        child: Row(
          children: [
            const Spacer(),
            SizedBox(
              width: TrackRow.addedWidth,
              child: Text(
                'Date added',
                style: Theme.of(context).textTheme.labelSmall,
              ),
            ),
            // The heart, the length and the menu.
            const SizedBox(width: 28 + 48 + 28),
          ],
        ),
      );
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
    this.onTap,
  });

  final Track track;
  final bool isCurrent;
  final bool isPlaying;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final artwork = TrackArtwork(track: track, size: 36);
    if (!isCurrent) return artwork;

    final tap = onTap;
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
          if (tap != null)
            Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: tap,
                borderRadius: XRadius.allSmall,
                // The row beneath would otherwise restart the track as well.
                child: Tooltip(
                  message: 'Open now playing',
                  waitDuration: const Duration(milliseconds: 600),
                  child: const SizedBox.expand(),
                ),
              ),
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
