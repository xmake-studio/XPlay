import 'package:flutter/material.dart' hide RepeatMode;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../providers.dart';
import '../../ui/navigation.dart';
import '../../ui/playback_icons.dart';
import '../../ui/widgets/artist_links.dart';
import '../../ui/widgets/track_artwork.dart';
import '../library/collection_screen.dart';
import '../library/track_menu.dart';
import 'effects_sheet.dart';
import 'lyrics_view.dart';
import 'variants_sheet.dart';

/// Full-screen view of the current track: artwork, lyrics and queue.
class NowPlayingScreen extends ConsumerWidget {
  const NowPlayingScreen({super.key});

  static Future<void> open(BuildContext context) => Navigator.of(
    context,
  ).push(MaterialPageRoute<void>(builder: (_) => const NowPlayingScreen()));

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // The library's copy, not the queue's: see [currentTrackProvider]. The heart
    // and the missing-cover prompt below both depend on the row being current.
    final track = ref.watch(currentTrackProvider).track;
    final isWide = MediaQuery.sizeOf(context).width >= XSpace.compactBreakpoint;

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.keyboard_arrow_down),
          tooltip: 'Close',
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: const Text('Now playing'),
        // Nothing here: the per-track actions used to sit in the corner
        // furthest from the track they act on. They are with the transport now.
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
                // Both halves share the height rather than the panel taking
                // what it likes: it is the half whose controls must stay on
                // screen, so it can no longer size itself to its content.
                Expanded(
                  flex: 3,
                  child: _TrackPanel(track: track, compact: true),
                ),
                const Divider(height: 1),
                const Expanded(flex: 2, child: LyricsView()),
              ],
            ),
    );
  }
}

/// The track half of the full player: what is playing above, how to control it
/// below.
///
/// The two are separated on purpose. Everything the panel knows about the track
/// — the cover, the names, the format, the counts, the playlists — used to sit
/// in one centred column with the transport, so a short window pushed the
/// controls off the bottom and nothing could be reached. The identity scrolls
/// now; the controls are pinned, and shrink rather than leave.
class _TrackPanel extends StatelessWidget {
  const _TrackPanel({required this.track, this.compact = false});

  final Track track;
  final bool compact;

  @override
  Widget build(BuildContext context) => Column(
    children: [
      Expanded(
        child: _TrackIdentity(track: track, compact: compact),
      ),
      _ControlDeck(track: track),
    ],
  );
}

/// Cover, names and everything the library knows.
///
/// The cover is sized from what the words below it actually took, not from a
/// guess at it. Guessing was the bug: the estimate was a flat 200 pixels, and a
/// track with two lines of title, a format pill and four playlist chips needs
/// rather more than that — so the cover came out a hair too big, the column
/// overflowed by a few pixels, and a scrollbar appeared beside a panel that was
/// one nudge away from fitting. [CustomMultiChildLayout] can measure the text
/// first and hand the cover exactly what is left, so the common case fits
/// exactly and never scrolls.
class _TrackIdentity extends StatelessWidget {
  const _TrackIdentity({required this.track, required this.compact});

  final Track track;
  final bool compact;

  static const String _artId = 'art';
  static const String _detailsId = 'details';

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(
      horizontal: XSpace.xl,
      vertical: XSpace.lg,
    ),
    child: CustomMultiChildLayout(
      delegate: _IdentityLayout(maxArt: compact ? 160 : 280, gap: XSpace.lg),
      children: [
        LayoutId(
          id: _artId,
          // Built inside a LayoutBuilder so the decode size is the size drawn:
          // the delegate only decides that during layout.
          child: LayoutBuilder(
            builder: (context, constraints) {
              final size = constraints.maxHeight;
              if (size < 1) return const SizedBox.shrink();
              return TrackArtwork(
                track: track,
                size: size,
                radius: XRadius.allLarge,
              );
            },
          ),
        ),
        LayoutId(
          id: _detailsId,
          // Scrollable only as a last resort: the delegate gives this its
          // natural height whenever the panel has room, and a
          // SingleChildScrollView that is not overflowing shows nothing.
          child: SingleChildScrollView(
            child: Column(
              children: [
                Text(
                  track.title,
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
                const SizedBox(height: XSpace.xs),
                _Credits(track: track),
                const SizedBox(height: XSpace.lg),
                _TrackFacts(track: track),
                _PlaylistMemberships(track: track),
                if (track.artworkPath == null) ...[
                  const SizedBox(height: XSpace.md),
                  // The lyrics panel beside this one has always offered to
                  // search again; the cover, which is the larger thing on the
                  // screen and the one more often wrong, offered nothing.
                  // Keyed on the track: without it the next track to play
                  // inherits this one's "searching" state along with its
                  // button.
                  _FindArtworkButton(key: ValueKey(track.id), track: track),
                ],
              ],
            ),
          ),
        ),
      ],
    ),
  );
}

/// The artist and album under the title, each of which goes to its page.
///
/// A `Wrap` of buttons rather than one line of text, because the two are two
/// destinations and a single tappable string cannot say which half was meant.
class _Credits extends ConsumerWidget {
  const _Credits({required this.track});

  final Track track;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final album = track.album;

    // One link per name, not one link saying every name. A track with a guest
    // on it has two destinations behind that line, and a single button can
    // only ever have meant one of them — which is why it had to stop and ask.
    final artists = ArtistLinks.namesOf(track);

    return Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (var i = 0; i < artists.length; i++) ...[
          if (i > 0)
            Text(',', style: Theme.of(context).textTheme.bodyMedium),
          _CreditLink(
            label: artists[i],
            onTap: () =>
                openCollection(context, ArtistCollection(artists[i])),
          ),
        ],
        if (album != null && album.trim().isNotEmpty) ...[
          Text(' — ', style: Theme.of(context).textTheme.bodyMedium),
          _CreditLink(
            label: album,
            onTap: () => openCollection(
              context,
              AlbumCollection(album, artist: track.artist),
            ),
          ),
        ],
      ],
    );
  }
}

class _CreditLink extends StatelessWidget {
  const _CreditLink({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => TextButton(
        onPressed: onTap,
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: XSpace.xs),
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
          foregroundColor: context.colors.textSecondary,
          textStyle: Theme.of(context).textTheme.bodyMedium,
        ),
        child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
      );
}

/// Measures the text block, then gives the cover whatever is left over.
///
/// Both children are centred as one group, so a tall panel puts the pair in the
/// middle rather than pinning the cover to the top.
class _IdentityLayout extends MultiChildLayoutDelegate {
  _IdentityLayout({required this.maxArt, required this.gap});

  /// The most the cover is allowed to grow to, however much room there is.
  final double maxArt;

  /// Space between the cover and the text, dropped when there is no cover.
  final double gap;

  @override
  void performLayout(Size size) {
    final details = layoutChild(
      _TrackIdentity._detailsId,
      BoxConstraints(maxWidth: size.width, maxHeight: size.height),
    );

    // Square, so its side is limited by the narrower of the two axes. Below a
    // thumbnail's worth of room there is no cover at all: a 20-pixel square is
    // not a picture of anything, and the words are what is left worth reading.
    final free = size.height - details.height - gap;
    var art = free < size.width ? free : size.width;
    if (art > maxArt) art = maxArt;
    if (art < 56) art = 0;

    layoutChild(_TrackIdentity._artId, BoxConstraints.tight(Size(art, art)));

    final used = art > 0 ? art + gap + details.height : details.height;
    final top = ((size.height - used) / 2).clamp(0.0, double.infinity);

    positionChild(_TrackIdentity._artId, Offset((size.width - art) / 2, top));
    positionChild(
      _TrackIdentity._detailsId,
      Offset((size.width - details.width) / 2, art > 0 ? top + art + gap : top),
    );
  }

  @override
  bool shouldRelayout(_IdentityLayout oldDelegate) =>
      oldDelegate.maxArt != maxArt || oldDelegate.gap != gap;
}

/// The format pills and the listening history, as one quiet block.
///
/// They were separate stacks of centred text before, each with its own spacing,
/// which read as three unrelated announcements about the same song.
class _TrackFacts extends StatelessWidget {
  const _TrackFacts({required this.track});

  final Track track;

  @override
  Widget build(BuildContext context) {
    final audio = track.audio;

    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (audio != null)
          Wrap(
            spacing: XSpace.xs,
            runSpacing: XSpace.xs,
            alignment: WrapAlignment.center,
            children: [
              _Pill(text: Fmt.audioSummary(audio)),
              if (audio.isClip) const _Pill(text: 'Part of a longer recording'),
              if (!track.variant.isOriginal) _Pill(text: track.variant.label),
            ],
          ),
        const SizedBox(height: XSpace.sm),
        _ListeningStats(track: track),
      ],
    );
  }
}

/// The pinned bottom of the panel: position, transport, per-track actions.
class _ControlDeck extends ConsumerWidget {
  const _ControlDeck({required this.track});

  final Track track;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final player = ref.watch(playerProvider);

    return Container(
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: context.colors.divider)),
      ),
      padding: const EdgeInsets.fromLTRB(
        XSpace.lg,
        XSpace.sm,
        XSpace.lg,
        XSpace.md,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          _Scrubber(),
          const SizedBox(height: XSpace.xs),
          // Scaled down rather than clipped: the transport is the one row that
          // must survive any width the window is dragged to.
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Row(
              mainAxisSize: MainAxisSize.min,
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
                const SizedBox(width: XSpace.sm),
                IconButton(
                  iconSize: 28,
                  onPressed: player.previous,
                  icon: const Icon(Icons.skip_previous),
                ),
                const SizedBox(width: XSpace.xs),
                Material(
                  color: context.colors.accent,
                  shape: const CircleBorder(),
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    // See the player bar: the theme's surface hover colour over
                    // the accent reads as the button going dead.
                    hoverColor: context.colors.accentBright.withValues(
                      alpha: 0.45,
                    ),
                    onTap: player.togglePlayPause,
                    child: Padding(
                      padding: const EdgeInsets.all(10),
                      child: Icon(
                        player.isPlaying ? Icons.pause : Icons.play_arrow,
                        size: 28,
                        color: context.colors.textOnAccent,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: XSpace.xs),
                IconButton(
                  iconSize: 28,
                  onPressed: player.next,
                  icon: const Icon(Icons.skip_next),
                ),
                const SizedBox(width: XSpace.sm),
                IconButton(
                  iconSize: 22,
                  tooltip: player.repeat.label,
                  onPressed: player.cycleRepeat,
                  icon: Icon(
                    player.repeat == RepeatMode.one
                        ? Icons.repeat_one
                        : Icons.repeat,
                    color: context.colors.accent,
                  ),
                ),
              ],
            ),
          ),
          // Everything the player bar offers, which the full player — the
          // larger, more deliberate view of the same track — did not: the like,
          // the effects panel, the other versions, the volume.
          _SecondaryControls(track: track),
        ],
      ),
    );
  }
}

/// The row under the transport: per-track actions and volume.
class _SecondaryControls extends ConsumerStatefulWidget {
  const _SecondaryControls({required this.track});

  final Track track;

  @override
  ConsumerState<_SecondaryControls> createState() => _SecondaryControlsState();
}

class _SecondaryControlsState extends ConsumerState<_SecondaryControls> {
  /// Anchors the track menu, so it opens against the button rather than in the
  /// middle of the window.
  final GlobalKey _menuAnchor = GlobalKey();

  /// Below this there is no room for a slider beside five buttons, and the
  /// icon falls back to opening one.
  static const double _sliderNeeds = 400;

  @override
  Widget build(BuildContext context) {
    final track = widget.track;
    final player = ref.watch(playerProvider);
    // The deck's own width, not the window's: on a wide window this panel is
    // the half of it that is not lyrics.
    return LayoutBuilder(
      builder: (context, constraints) => Wrap(
        alignment: WrapAlignment.center,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          IconButton(
            iconSize: 20,
            tooltip: track.favorite ? 'Unlike' : 'Like',
            icon: Icon(
              track.favorite ? Icons.favorite : Icons.favorite_border,
              color: track.favorite
                  ? context.colors.accent
                  : context.colors.textTertiary,
            ),
            onPressed: () {
              ref
                  .read(libraryProvider)
                  .setFavorite(track.id, favorite: !track.favorite);
              invalidateLibraryFrom(ref);
            },
          ),
          IconButton(
            iconSize: 20,
            tooltip: 'Other versions',
            onPressed: () => showVariantsSheet(context, track),
            icon: Icon(
              Icons.auto_awesome_motion_outlined,
              color: context.colors.textTertiary,
            ),
          ),
          IconButton(
            iconSize: 20,
            tooltip: 'Effects',
            onPressed: () => showEffectsSheet(context),
            icon: Icon(
              Icons.tune,
              color: player.equalizer.isActive || player.tempo.isActive
                  ? context.colors.accent
                  : context.colors.textTertiary,
            ),
          ),
          // The same menu the row in the library and the player bar both offer.
          // The full player is the most deliberate view of a track there is, and
          // until now it was the only one from which picking a source, editing
          // the details or going to the album meant leaving it again.
          IconButton(
            key: _menuAnchor,
            iconSize: 20,
            tooltip: 'More',
            icon: Icon(Icons.more_vert, color: context.colors.textTertiary),
            onPressed: () =>
                showTrackMenuFor(context, ref, track, anchor: _menuAnchor),
          ),
          // Flat where there is room for it. Behind a click it was two
          // interactions from the screen whose whole job is controlling
          // playback, and the popup it opened closed itself on the first stray
          // pointer move.
          if (constraints.maxWidth >= _sliderNeeds)
            const _VolumeSlider()
          else
            const _VolumeControl(),
        ],
      ),
    );
  }
}

/// Volume laid out flat: the icon, the slider, the number.
///
/// Sized rather than expanded, because it sits in a [Wrap] beside four
/// buttons — an unbounded child there has no width to be a fraction of.
class _VolumeSlider extends ConsumerWidget {
  const _VolumeSlider();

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
          size: 20,
          color: context.colors.textTertiary,
        ),
        SizedBox(
          width: 120,
          child: Tooltip(
            message: '${curve.formatDecibels(player.volume)} '
                '(${curve.percentFor(player.volume)}%)',
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 3,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
              ),
              child: Slider(value: player.volume, onChanged: player.setVolume),
            ),
          ),
        ),
      ],
    );
  }
}

/// Volume as an icon that opens its slider.
///
/// Laid out flat it was a second horizontal slider a few pixels under the
/// scrubber, which is the control the screen is actually about; the two were
/// easy to grab by mistake, and on a narrow window the pair of them wrapped.
class _VolumeControl extends ConsumerWidget {
  const _VolumeControl();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final player = ref.watch(playerProvider);
    final curve = player.volumeCurve;

    return PopupMenuButton<void>(
      tooltip: 'Volume · ${curve.percentFor(player.volume)}%',
      position: PopupMenuPosition.under,
      icon: Icon(
        player.volume <= 0
            ? Icons.volume_off
            : player.volume < 0.5
            ? Icons.volume_down
            : Icons.volume_up,
        size: 20,
        color: context.colors.textTertiary,
      ),
      iconSize: 20,
      itemBuilder: (context) => [
        PopupMenuItem<void>(
          // Dragging the slider must not count as picking the menu item.
          enabled: false,
          child: Consumer(
            builder: (context, ref, _) {
              final player = ref.watch(playerProvider);
              return Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox(
                    width: 160,
                    child: SliderTheme(
                      data: SliderTheme.of(context).copyWith(
                        trackHeight: 3,
                        thumbShape: const RoundSliderThumbShape(
                          enabledThumbRadius: 6,
                        ),
                      ),
                      child: Slider(
                        value: player.volume,
                        onChanged: player.setVolume,
                      ),
                    ),
                  ),
                  SizedBox(
                    width: 40,
                    child: Text(
                      '${curve.percentFor(player.volume)}%',
                      textAlign: TextAlign.end,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ],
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

    // One line rather than two stacked sentences: it is one fact about the
    // track, and the panel above it is already three centred blocks tall.
    return Text(
      [
        '${Fmt.count(track.playCount, 'play')} · '
            'about ${Fmt.durationLong(listened)} listened',
        if (lastPlayed != null) 'last played ${Fmt.relativeDate(lastPlayed)}',
      ].join(' · '),
      textAlign: TextAlign.center,
      style: Theme.of(context).textTheme.bodySmall,
    );
  }
}

/// The playlists the track belongs to, each one a way into it.
///
/// Where a song sits in a collection is part of what it is, and the full player
/// is where the rest of that — the album, the count, the format — is already
/// laid out. Until now the only way to learn a track was in a playlist was to
/// open every playlist and look.
class _PlaylistMemberships extends ConsumerWidget {
  const _PlaylistMemberships({required this.track});

  final Track track;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ids = ref.watch(playlistsContainingProvider(track.id));
    if (ids.isEmpty) return const SizedBox.shrink();

    // Taken from the full list rather than looked up one at a time so they
    // arrive in the sidebar's order, which is the order the user knows them in.
    final playlists = [
      for (final playlist in ref.watch(playlistsProvider))
        if (ids.contains(playlist.id)) playlist,
    ];
    if (playlists.isEmpty) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.only(top: XSpace.md),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            playlists.length == 1
                ? 'In 1 playlist'
                : 'In ${playlists.length} playlists',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: XSpace.xs),
          Wrap(
            spacing: XSpace.xs,
            runSpacing: XSpace.xs,
            alignment: WrapAlignment.center,
            children: [
              for (final playlist in playlists)
                _PlaylistChip(
                  playlist: playlist,
                  // The full player is a route over the shell, so the shell has
                  // to be uncovered for the playlist it was just sent to to be
                  // visible at all.
                  onTap: () {
                    openPlaylist(ref, playlist.id);
                    Navigator.of(context).pop();
                  },
                ),
            ],
          ),
        ],
      ),
    );
  }
}

class _PlaylistChip extends StatelessWidget {
  const _PlaylistChip({required this.playlist, required this.onTap});

  final Playlist playlist;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Material(
    color: Colors.transparent,
    child: InkWell(
      onTap: onTap,
      borderRadius: XRadius.allSmall,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: XSpace.sm, vertical: 3),
        decoration: BoxDecoration(
          border: Border.all(color: context.colors.divider),
          borderRadius: XRadius.allSmall,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              playlist.isLiked ? Icons.favorite : Icons.queue_music,
              size: 12,
              color: playlist.isLiked
                  ? context.colors.accent
                  : context.colors.textTertiary,
            ),
            const SizedBox(width: 4),
            Text(
              playlist.name,
              style: TextStyle(
                fontSize: 11,
                color: context.colors.textSecondary,
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

/// Offers a fresh artwork and lyrics lookup for a track that has no cover.
class _FindArtworkButton extends ConsumerStatefulWidget {
  const _FindArtworkButton({required this.track, super.key});

  final Track track;

  @override
  ConsumerState<_FindArtworkButton> createState() => _FindArtworkButtonState();
}

class _FindArtworkButtonState extends ConsumerState<_FindArtworkButton> {
  bool _searching = false;

  Future<void> _search() async {
    setState(() => _searching = true);
    try {
      // The download manager directly rather than [BulkActions]: the button
      // says what it is doing on its own face, and the two snack bars that
      // wrapper shows would be announcing it a second and third time.
      await ref.read(downloadManagerProvider).refetchArtworkAndLyrics([
        widget.track,
      ]);
      if (mounted) invalidateLibraryFrom(ref);
    } finally {
      // Unconditionally, and in a `finally`: a lookup that throws, or one whose
      // track is gone by the time it answers, must still put the button back.
      if (mounted) setState(() => _searching = false);
    }

    if (!mounted) return;
    // The label alone cannot say what happened, because the button is only on
    // screen at all while the cover is missing — a search that found one takes
    // the button away, and a search that found nothing leaves the screen
    // looking exactly as it did before it was pressed.
    if (ref.read(libraryProvider).track(widget.track.id)?.artworkPath == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('No artwork found for this track')),
      );
    }
  }

  @override
  Widget build(BuildContext context) => OutlinedButton.icon(
    onPressed: _searching ? null : _search,
    icon: _searching
        ? const SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : const Icon(Icons.image_search, size: 16),
    label: Text(_searching ? 'Searching…' : 'Try to find artwork'),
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

    final label = Theme.of(context).textTheme.bodySmall;

    // The times sit beside the track, not under it: a line of their own cost a
    // row of height that the transport needs more.
    return Row(
      children: [
        SizedBox(
          width: 44,
          child: Text(
            Fmt.duration(Duration(milliseconds: current.round())),
            style: label,
          ),
        ),
        Expanded(
          child: SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 3,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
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
        SizedBox(
          width: 44,
          child: Text(
            Fmt.duration(player.duration),
            textAlign: TextAlign.end,
            style: label,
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
