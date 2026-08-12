import 'package:flutter/material.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';

/// One thing that can be done to a selection.
///
/// Data rather than a widget, because whether it is drawn as an icon or as an
/// icon and a label is the toolbar's decision: it is the only thing that knows
/// how much room is left after the count and the select-all control, and four
/// labelled actions do not fit beside them on a narrow window.
@immutable
class SelectionAction {
  const SelectionAction({
    required this.icon,
    required this.label,
    required this.onPressed,
    this.destructive = false,
  });

  final IconData icon;

  /// Shown as the button's text when there is room, and always as its tooltip
  /// — so the same label finds the control either way.
  final String label;

  /// Null disables the action, which is what an empty selection means.
  final VoidCallback? onPressed;

  /// Tinted with the error colour: deleting is worth looking different.
  final bool destructive;
}

/// The bar that replaces a screen's header while tracks are selected.
///
/// Shared by the library and the playlist screen so a selection behaves the
/// same in both: the same count, the same way out, the same place to look for
/// the actions.
class SelectionToolbar extends StatelessWidget {
  const SelectionToolbar({
    required this.count,
    required this.total,
    required this.onSelectAll,
    required this.onClear,
    required this.actions,
    super.key,
  });

  final int count;
  final int total;

  /// Selects everything visible, or clears when everything already is.
  final VoidCallback onSelectAll;

  /// Leaves selection mode.
  final VoidCallback onClear;

  final List<SelectionAction> actions;

  bool get _allSelected => total > 0 && count >= total;

  /// Width the close button, the count and the select-all control need before
  /// the count starts being cut short.
  static const double _headingWidth = 260;

  /// Width a labelled action needs: the icon, the button's padding, and the
  /// label itself.
  ///
  /// Estimated from the label rather than assumed, because "Find artwork and
  /// lyrics" is nearly three times "Remove" and a flat guess is wrong for one
  /// of them whichever number is picked. The constants are fitted to what the
  /// app's own button theme actually lays out, plus a little slack — an
  /// overestimate costs a set of labels, an underestimate costs an overflow.
  static double _labelledWidth(SelectionAction action) =>
      62 + action.label.length * 14.5;

  @override
  Widget build(BuildContext context) => Container(
        color: context.colors.accentWash,
        padding: const EdgeInsets.symmetric(
          horizontal: XSpace.sm,
          vertical: XSpace.sm,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final labelled = actions.fold<double>(
              0,
              (sum, action) => sum + _labelledWidth(action),
            );
            final showLabels =
                constraints.maxWidth >= _headingWidth + labelled;

            // One flexible child only. The count takes whatever slack is left
            // and ellipsises when there is none, which is what pushes the
            // actions to the right — a `Spacer` beside a second flexible child
            // divides the row twice and lays the two groups over each other.
            return Row(
              children: [
                IconButton(
                  iconSize: 20,
                  tooltip: 'Done selecting',
                  icon: const Icon(Icons.close),
                  onPressed: onClear,
                ),
                const SizedBox(width: XSpace.xs),
                Expanded(
                  child: Text(
                    '${Fmt.count(count, 'track')} selected',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                const SizedBox(width: XSpace.sm),
                TextButton(
                  onPressed: onSelectAll,
                  child: Text(_allSelected ? 'Select none' : 'Select all'),
                ),
                for (final action in actions)
                  _ActionButton(action: action, showLabel: showLabels),
              ],
            );
          },
        ),
      );
}

class _ActionButton extends StatelessWidget {
  const _ActionButton({required this.action, required this.showLabel});

  final SelectionAction action;
  final bool showLabel;

  @override
  Widget build(BuildContext context) {
    final colour = action.destructive
        ? context.colors.error
        : context.colors.textSecondary;

    if (!showLabel) {
      return IconButton(
        iconSize: 19,
        tooltip: action.label,
        icon: Icon(action.icon, color: colour),
        onPressed: action.onPressed,
      );
    }

    return Padding(
      padding: const EdgeInsets.only(left: XSpace.xs),
      child: Tooltip(
        message: action.label,
        child: TextButton.icon(
          onPressed: action.onPressed,
          icon: Icon(action.icon, size: 17, color: colour),
          label: Text(action.label, style: TextStyle(color: colour)),
        ),
      ),
    );
  }
}
