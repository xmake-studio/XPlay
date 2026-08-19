import 'package:flutter/material.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/theme.dart';

/// The credit line under a title, with every name on it clickable on its own.
///
/// A track by three people is a track by three people: `displayArtist` joins
/// them into one string, and a single tappable string cannot say which of them
/// was meant. So each name is its own target and the separators between them
/// are not, which is the only way "go to the guest, not the act" is expressible
/// at all.
///
/// [onTap] is null on surfaces with nowhere to go, and then this is exactly the
/// plain [Text] it replaced — no gestures, no hover tracking, no extra widgets
/// per row.
class ArtistLinks extends StatelessWidget {
  const ArtistLinks({
    required this.track,
    required this.style,
    this.onTap,
    this.linkColour,
    super.key,
  });

  final Track track;

  /// How the names are drawn when not hovered.
  final TextStyle style;

  /// Called with the one name that was clicked.
  final void Function(String artist)? onTap;

  /// Colour the hovered name takes. Defaults to the primary text colour.
  final Color? linkColour;

  /// Everyone credited, in order, without the blanks and the duplicates.
  static List<String> namesOf(Track track) {
    final names = <String>[];
    for (final name in [track.artist, ...track.additionalArtists]) {
      final tidy = name.trim();
      if (tidy.isEmpty) continue;
      if (names.any((held) => held.toLowerCase() == tidy.toLowerCase())) {
        continue;
      }
      names.add(tidy);
    }
    return names;
  }

  @override
  Widget build(BuildContext context) {
    final tap = onTap;
    final names = namesOf(track);
    if (tap == null || names.isEmpty) {
      return Text(
        track.displayArtist,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: style,
      );
    }

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < names.length; i++) ...[
          if (i > 0) Text(', ', style: style),
          // Flexible rather than fixed, so four names in a narrow row ellipse
          // one at a time instead of overflowing the whole line.
          Flexible(
            child: _ArtistName(
              name: names[i],
              style: style,
              linkColour: linkColour ?? context.colors.textPrimary,
              onTap: () => tap(names[i]),
            ),
          ),
        ],
      ],
    );
  }
}

/// One name, which underlines itself when the pointer is over it.
class _ArtistName extends StatefulWidget {
  const _ArtistName({
    required this.name,
    required this.style,
    required this.linkColour,
    required this.onTap,
  });

  final String name;
  final TextStyle style;
  final Color linkColour;
  final VoidCallback onTap;

  @override
  State<_ArtistName> createState() => _ArtistNameState();
}

class _ArtistNameState extends State<_ArtistName> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovering = true),
        onExit: (_) => setState(() => _hovering = false),
        child: GestureDetector(
          // The row underneath plays the track, and a click on a name is not a
          // request to do that as well.
          behavior: HitTestBehavior.opaque,
          onTap: widget.onTap,
          child: Text(
            widget.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: _hovering
                ? widget.style.copyWith(
                    color: widget.linkColour,
                    decoration: TextDecoration.underline,
                    decorationColor: widget.linkColour,
                  )
                : widget.style,
          ),
        ),
      );
}
