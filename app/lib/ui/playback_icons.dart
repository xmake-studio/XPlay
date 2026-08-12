import 'package:flutter/material.dart';
import 'package:xplay_core/xplay_core.dart';

/// Icons for the playback modes.
///
/// Kept here rather than on the enums themselves: [ShuffleMode] lives in the
/// pure-Dart core, which is shared with the server and has no Flutter in it.
extension ShuffleModeIcon on ShuffleMode {
  /// A distinct icon per mode.
  ///
  /// All four used to share `Icons.shuffle`, tinted on or off — so the only
  /// thing the button could tell you was that *some* shuffle was on, and
  /// finding out which one meant opening the menu. Four modes, four glyphs.
  IconData get icon => switch (this) {
        ShuffleMode.off => Icons.format_list_numbered,
        ShuffleMode.random => Icons.shuffle,
        ShuffleMode.spread => Icons.shuffle_on_outlined,
        ShuffleMode.leastPlayed => Icons.restore,
      };
}
