import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../providers.dart';

/// Space plays and pauses, wherever you are in the app.
///
/// Mounted above the navigator rather than inside the shell, so it works on the
/// full player and over a sheet too — key events travel up the focus tree from
/// whatever is focused, and everything the app puts on screen is below this.
///
/// A [Focus] rather than a [Shortcuts]: what decides whether the key belongs to
/// the player is what currently holds focus, and a space typed into the search
/// box is a space, not a request to pause. Flutter offers the key to the
/// focused node first either way, so a button reached with Tab still activates
/// on space rather than having it swallowed here.
class PlaybackKeys extends ConsumerWidget {
  const PlaybackKeys({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Focus(
        // Something has to hold focus for a key event to arrive at all, and
        // until now nothing in the app ever asked for it: the whole tree is
        // taps and hovers, so a key press went to the root scope and no
        // further, and space did nothing at all.
        autofocus: true,
        // Held, but not a stop on the way round with Tab.
        skipTraversal: true,
        onKeyEvent: (node, event) {
          if (event is! KeyDownEvent ||
              event.logicalKey != LogicalKeyboardKey.space ||
              _isTyping()) {
            return KeyEventResult.ignored;
          }
          ref.read(playerProvider).togglePlayPause();
          return KeyEventResult.handled;
        },
        child: child,
      );

  /// Whether the space belongs to a text field rather than to the player.
  ///
  /// The node a text field owns is the one inside [EditableText] rather than
  /// the field itself, so the check has to look up the tree from it.
  static bool _isTyping() {
    final context = FocusManager.instance.primaryFocus?.context;
    if (context == null) return false;
    return context.widget is EditableText ||
        context.findAncestorWidgetOfExactType<EditableText>() != null;
  }
}
