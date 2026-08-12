import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../../core/theme.dart';

/// One line of a context menu.
///
/// Data rather than a `PopupMenuItem`, so the same list can be described once
/// and rendered by whichever surface is showing it, and so a caller can leave
/// an entry out with a plain `if` instead of building widgets conditionally.
@immutable
class ContextMenuEntry {
  const ContextMenuEntry({
    required this.icon,
    required this.label,
    required this.onSelected,
    this.detail,
    this.destructive = false,
    this.enabled = true,
  });

  final IconData icon;
  final String label;

  /// Second line, for an entry whose consequence is worth spelling out.
  final String? detail;

  final VoidCallback onSelected;
  final bool destructive;
  final bool enabled;
}

/// Opens a context menu at [position], which is in global coordinates.
///
/// A popup anchored where the pointer is, rather than the bottom sheet these
/// menus used to be: a sheet is the right shape for a thumb and the wrong one
/// for a right-click, which everybody expects to open next to the cursor.
///
/// The callbacks run *after* the menu has closed, so an entry that opens a
/// dialog is not fighting the menu's own dismissal for the navigator.
Future<void> showContextMenu(
  BuildContext context, {
  required Offset position,
  required List<ContextMenuEntry> entries,
  Widget? header,
}) async {
  if (entries.isEmpty) return;

  final overlay =
      Overlay.of(context).context.findRenderObject()! as RenderBox;
  final rect = RelativeRect.fromRect(
    Rect.fromPoints(position, position),
    Offset.zero & overlay.size,
  );

  final chosen = await showMenu<int>(
    context: context,
    position: rect,
    color: context.colors.surfaceRaised,
    items: [
      if (header != null) ...[
        PopupMenuItem<int>(
          enabled: false,
          height: 44,
          child: header,
        ),
        const PopupMenuDivider(),
      ],
      for (var i = 0; i < entries.length; i++)
        PopupMenuItem<int>(
          value: i,
          enabled: entries[i].enabled,
          height: entries[i].detail == null ? 40 : 52,
          child: _EntryTile(entry: entries[i]),
        ),
    ],
  );

  if (chosen != null) entries[chosen].onSelected();
}

/// Opens a context menu below [key]'s widget, for a `⋯` button.
Future<void> showContextMenuFor(
  BuildContext context,
  GlobalKey key, {
  required List<ContextMenuEntry> entries,
  Widget? header,
}) {
  final box = key.currentContext?.findRenderObject() as RenderBox?;
  final anchor = box == null
      ? Offset.zero
      : box.localToGlobal(box.size.bottomLeft(Offset.zero));
  return showContextMenu(
    context,
    position: anchor,
    entries: entries,
    header: header,
  );
}

class _EntryTile extends StatelessWidget {
  const _EntryTile({required this.entry});

  final ContextMenuEntry entry;

  @override
  Widget build(BuildContext context) {
    final colour = !entry.enabled
        ? context.colors.textTertiary
        : entry.destructive
            ? context.colors.error
            : context.colors.textPrimary;

    return Row(
      children: [
        Icon(entry.icon, size: 17, color: colour),
        const SizedBox(width: XSpace.md),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                entry.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13.5, color: colour),
              ),
              if (entry.detail != null)
                Text(
                  entry.detail!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Makes its child open a context menu on right-click or long-press.
///
/// A [Listener] on the secondary button rather than a `GestureDetector`: the
/// rows this wraps are already inside an `InkWell` with its own tap and
/// long-press recognisers, and adding a competing gesture arena member means
/// the ordinary left-click has to win a contest before it does anything.
/// Listening for the raw pointer sidesteps that entirely — the secondary
/// button is a button no other recogniser here claims.
class ContextMenuRegion extends StatelessWidget {
  const ContextMenuRegion({
    required this.child,
    required this.onRequested,
    this.longPressOpens = false,
    super.key,
  });

  final Widget child;

  /// Called with the global position the menu should open at.
  final void Function(Offset position) onRequested;

  /// Whether a long press opens the menu too.
  ///
  /// False in lists that already use a long press to start a selection, which
  /// is the more useful gesture there and the one a phone user reaches for.
  final bool longPressOpens;

  @override
  Widget build(BuildContext context) {
    final listener = Listener(
      onPointerDown: (event) {
        if (event.buttons & kSecondaryButton != 0) {
          onRequested(event.position);
        }
      },
      child: child,
    );

    if (!longPressOpens) return listener;

    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onLongPressStart: (details) => onRequested(details.globalPosition),
      child: listener,
    );
  }
}
