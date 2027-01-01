import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../core/formatting.dart';
import '../core/theme.dart';
import '../features/downloads/downloads_screen.dart';
import '../features/library/library_screen.dart';
import '../features/player/player_bar.dart';
import '../features/playlists/playlist_actions.dart';
import '../features/playlists/playlists_screen.dart';
import '../features/search/search_screen.dart';
import '../features/settings/settings_screen.dart';
import '../providers.dart';
import 'navigation.dart';
import 'widgets/context_menu.dart';
import 'widgets/failure_listener.dart';
import 'widgets/pairing_dialogs.dart';
import 'widgets/playing_bars.dart';
import '../update/update_ui.dart';
import 'widgets/playlist_artwork.dart';
import 'widgets/x_scrollbar.dart';

export 'navigation.dart';

/// The app frame: navigation on one side, the player bar along the bottom.
///
/// Screens live in an [IndexedStack] so switching sections keeps each screen's
/// scroll position and state. With animations disabled the switch is a single
/// instant repaint, which is the intent.
class AppShell extends ConsumerWidget {
  const AppShell({super.key});

  /// Key for a destination's control, in whichever navigation is on screen.
  ///
  /// Every screen also has its own name as a heading, so "the widget that says
  /// Settings" is ambiguous — and all five screens stay mounted in the
  /// `IndexedStack`, so the ambiguity is permanent rather than transient.
  static Key navKeyFor(AppSection section) => ValueKey('nav-${section.name}');

  /// Key for one playlist's row in the sidebar.
  static Key playlistNavKey(String playlistId) =>
      ValueKey('nav-playlist-$playlistId');

  /// The draggable boundary between the rail and the tracks.
  ///
  /// Only present on the wide layout — a phone has no rail to resize — which
  /// is what makes it the thing to look for when asking which layout is up.
  static const Key railHandleKey = ValueKey('rail-handle');

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final section = ref.watch(selectedSectionProvider);
    final isWide = MediaQuery.sizeOf(context).width >= XSpace.compactBreakpoint;

    const screens = IndexedStackScreens();

    return PairingListener(
      child: FailureListener(
      child: Scaffold(
        // The transport is the Scaffold's bottom bar rather than the last row
        // of the body, because that is what makes Material float a snack bar
        // *above* it. As a plain column child it was simply the thing nearest
        // the bottom edge, so every "Downloading from…" message landed square
        // on top of play, next and the scrubber for four seconds.
        bottomNavigationBar: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Divider(height: 1),
            const PlayerBar(),
            if (!isWide) _BottomNav(section: section),
          ],
        ),
        body: SafeArea(
          bottom: false,
          child: isWide
              ? const Row(
                  children: [
                    _Sidebar(),
                    _RailHandle(key: AppShell.railHandleKey),
                    Expanded(child: screens),
                  ],
                )
              : screens,
        ),
      ),
      ),
    );
  }
}

/// Kept separate and const so changing sections never rebuilds the screens.
class IndexedStackScreens extends ConsumerWidget {
  const IndexedStackScreens({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) => IndexedStack(
    index: ref.watch(selectedSectionProvider).index,
    children: const [
      LibraryScreen(),
      PlaylistsScreen(),
      SearchScreen(),
      DownloadsScreen(),
      SettingsScreen(),
    ],
  );
}

/// The desktop sidebar: the library, then every playlist.
///
/// Settings, downloads and search are not places in a music library, they are
/// tools, so they sit as icons beside the wordmark and leave the list below to
/// hold nothing but music.
class _Sidebar extends ConsumerWidget {
  const _Sidebar();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final section = ref.watch(selectedSectionProvider);
    final playlists = ref.watch(playlistsProvider);

    return SizedBox(
      width: ref.watch(railWidthProvider),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _SidebarTop(),
          _RailItem(
            key: AppShell.navKeyFor(AppSection.library),
            section: AppSection.library,
            selected: section == AppSection.library,
            onTap: () => showSection(ref, AppSection.library),
          ),
          const SizedBox(height: XSpace.md),
          const _PlaylistsHeading(),
          Expanded(
            child: playlists.isEmpty
                ? const _NoPlaylistsYet()
                : XScrollbar(
                    builder: (context, controller) => ListView.builder(
                      controller: controller,
                      primary: false,
                      padding: const EdgeInsets.only(bottom: XSpace.sm),
                      itemCount: playlists.length,
                      itemExtent: _PlaylistNavRow.height,
                      itemBuilder: (context, index) {
                        final playlist = playlists[index];
                        return _PlaylistNavRow(
                          playlist: playlist,
                          key: AppShell.playlistNavKey(playlist.id),
                        );
                      },
                    ),
                  ),
          ),
          const UpdateNotice(),
        ],
      ),
    );
  }
}

/// The boundary between the playlists and the tracks, which can be dragged.
///
/// A one-pixel divider is not something anybody can grab, so the handle is a
/// nine-pixel strip with the divider painted down the middle of it — the
/// standard trick, and the reason the line looks exactly as it did while being
/// four times easier to hit. Double-clicking puts it back where it started.
///
/// The width is written to settings, which debounce their own saves, so a drag
/// costs one write when it ends rather than one per frame.
class _RailHandle extends ConsumerStatefulWidget {
  const _RailHandle({super.key});

  static const double _hitWidth = 9;

  @override
  ConsumerState<_RailHandle> createState() => _RailHandleState();
}

class _RailHandleState extends ConsumerState<_RailHandle> {
  bool _hovering = false;
  bool _dragging = false;

  void _setWidth(double width) => ref.read(settingsControllerProvider).update(
        (current) => current.copyWith(
          railWidth: width.clamp(XSpace.minRailWidth, XSpace.maxRailWidth),
        ),
      );

  @override
  Widget build(BuildContext context) {
    final active = _hovering || _dragging;

    return MouseRegion(
      cursor: SystemMouseCursors.resizeLeftRight,
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onHorizontalDragStart: (_) => setState(() => _dragging = true),
        onHorizontalDragEnd: (_) => setState(() => _dragging = false),
        onHorizontalDragCancel: () => setState(() => _dragging = false),
        // The delta rather than the pointer's position: the handle sits at the
        // rail's right edge by definition, so moving it *by* how far the finger
        // moved keeps the grab point under the finger however the rail is
        // padded.
        onHorizontalDragUpdate: (details) =>
            _setWidth(ref.read(railWidthProvider) + details.delta.dx),
        onDoubleTap: () => _setWidth(XSpace.railWidth),
        child: SizedBox(
          width: _RailHandle._hitWidth,
          child: Center(
            child: Container(
              width: active ? 2 : 1,
              color: active ? context.colors.accent : context.colors.divider,
            ),
          ),
        ),
      ),
    );
  }
}

class _SidebarTop extends ConsumerWidget {
  const _SidebarTop();

  /// The sections that are tools rather than places.
  static const List<AppSection> tools = [
    AppSection.search,
    AppSection.downloads,
    AppSection.settings,
  ];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final section = ref.watch(selectedSectionProvider);

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        XSpace.md,
        XSpace.lg,
        XSpace.sm,
        XSpace.md,
      ),
      child: Row(
        children: [
          // Flexible, so a large system font size shortens the wordmark rather
          // than pushing the tools off the end of a fixed-width rail.
          const Expanded(child: _Wordmark()),
          for (final tool in tools)
            _ToolButton(section: tool, selected: section == tool),
        ],
      ),
    );
  }
}

/// A button that is the size it looks.
///
/// Material pads every icon button out to a 48-pixel touch target, which is
/// right on a phone and wrong in a 216-wide rail: three of them and the
/// wordmark do not fit, and the row overflows rather than shrinking.
final ButtonStyle _compactIconButton = IconButton.styleFrom(
  padding: EdgeInsets.zero,
  minimumSize: Size.zero,
  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
);

/// One of the icon-only destinations beside the wordmark.
class _ToolButton extends ConsumerWidget {
  const _ToolButton({required this.section, required this.selected});

  final AppSection section;
  final bool selected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colour = selected
        ? context.colors.accent
        : context.colors.textSecondary;

    return SizedBox(
      width: 32,
      height: 32,
      child: IconButton(
        key: AppShell.navKeyFor(section),
        tooltip: section.label,
        iconSize: 18,
        style: _compactIconButton,
        onPressed: () => showSection(ref, section),
        icon: section == AppSection.downloads
            ? _DownloadsIcon(colour: colour, selected: selected)
            : Icon(
                selected ? section.selectedIcon : section.icon,
                color: colour,
              ),
      ),
    );
  }
}

/// The downloads icon, with a dot while there is a queue.
///
/// Losing the label lost the only thing that told you a transfer was running
/// without going and looking, and downloads are the one section that does
/// something while you are somewhere else.
class _DownloadsIcon extends ConsumerWidget {
  const _DownloadsIcon({required this.colour, required this.selected});

  final Color colour;
  final bool selected;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final busy = ref.watch(downloadManagerProvider).summary.remaining > 0;

    return Stack(
      clipBehavior: Clip.none,
      children: [
        Icon(
          selected
              ? AppSection.downloads.selectedIcon
              : AppSection.downloads.icon,
          color: colour,
        ),
        if (busy)
          Positioned(
            right: -1,
            top: -1,
            child: Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                color: context.colors.accent,
                shape: BoxShape.circle,
              ),
            ),
          ),
      ],
    );
  }
}

class _PlaylistsHeading extends ConsumerWidget {
  const _PlaylistsHeading();

  @override
  Widget build(BuildContext context, WidgetRef ref) => Padding(
    padding: const EdgeInsets.fromLTRB(XSpace.lg, 0, XSpace.sm, XSpace.xs),
    child: Row(
      children: [
        Expanded(
          child: Text(
            'PLAYLISTS',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.labelSmall,
          ),
        ),
        SizedBox(
          width: 28,
          height: 28,
          child: IconButton(
            tooltip: 'New playlist',
            iconSize: 18,
            style: _compactIconButton,
            icon: const Icon(Icons.add),
            onPressed: () => createPlaylistAndOpen(context, ref),
          ),
        ),
      ],
    ),
  );
}

class _NoPlaylistsYet extends StatelessWidget {
  const _NoPlaylistsYet();

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(XSpace.lg, XSpace.sm, XSpace.lg, 0),
    child: Text(
      'No playlists yet. Make one with +, or import a YouTube or Spotify '
      'playlist with "Create a playlist" left on.',
      style: Theme.of(context).textTheme.bodySmall,
    ),
  );
}

/// One playlist in the sidebar.
///
/// Hovering swaps the cover for a play button, so a playlist can be started
/// without opening it, and reveals the row menu — the two things Spotify puts
/// there and the reason its sidebar stays quiet until you reach for it.
class _PlaylistNavRow extends ConsumerStatefulWidget {
  const _PlaylistNavRow({required this.playlist, super.key});

  final Playlist playlist;

  static const double height = 46;

  @override
  ConsumerState<_PlaylistNavRow> createState() => _PlaylistNavRowState();
}

class _PlaylistNavRowState extends ConsumerState<_PlaylistNavRow> {
  bool _hovering = false;

  @override
  Widget build(BuildContext context) {
    final playlist = widget.playlist;
    final selected =
        ref.watch(selectedSectionProvider) == AppSection.playlists &&
        ref.watch(openPlaylistProvider) == playlist.id;

    final playing = ref.watch(playingPlaylistIdProvider) == playlist.id;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovering = true),
      onExit: (_) => setState(() => _hovering = false),
      child: ContextMenuRegion(
        onRequested: (position) =>
            showPlaylistMenu(context, ref, playlist, position: position),
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: XSpace.sm,
            vertical: 1,
          ),
          child: Material(
            color: selected ? context.colors.accentWash : Colors.transparent,
            borderRadius: XRadius.allMedium,
            child: InkWell(
              onTap: () => openPlaylist(ref, playlist.id),
              borderRadius: XRadius.allMedium,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: XSpace.sm),
                child: Row(
                  children: [
                    _NavCover(playlist: playlist, hovering: _hovering),
                    const SizedBox(width: XSpace.sm),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              Flexible(
                                child: Text(
                                  playlist.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: selected
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                    color: selected
                                        ? context.colors.accent
                                        : context.colors.textPrimary,
                                  ),
                                ),
                              ),
                              // The same marker the playing track wears, on the
                              // playlist the queue was started from — so the one
                              // you are listening to is findable in a sidebar of
                              // forty without pressing play to find out.
                              if (playing) ...[
                                const SizedBox(width: XSpace.xs),
                                PlayingBars(
                                  animate: ref.watch(isPlayingProvider),
                                  size: 11,
                                ),
                              ],
                            ],
                          ),
                          Text(
                            Fmt.count(playlist.length, 'track'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11,
                              color: context.colors.textTertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    // Reserved whether or not the button is drawn: appearing on
                    // hover must not shove the name sideways.
                    SizedBox(
                      width: 26,
                      height: 26,
                      child: _hovering
                          ? PlaylistMenuButton(
                              playlist: playlist,
                              ref: ref,
                              iconSize: 17,
                              style: _compactIconButton,
                            )
                          : null,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The cover, or a play button while the row is hovered.
class _NavCover extends ConsumerWidget {
  const _NavCover({required this.playlist, required this.hovering});

  final Playlist playlist;
  final bool hovering;

  static const double _size = 32;

  @override
  Widget build(BuildContext context, WidgetRef ref) => SizedBox(
    width: _size,
    height: _size,
    child: Stack(
      fit: StackFit.expand,
      children: [
        PlaylistArtwork(playlist: playlist, size: _size),
        if (hovering)
          Tooltip(
            message: 'Play',
            child: Material(
              color: context.colors.scrim,
              borderRadius: XRadius.allSmall,
              child: InkWell(
                borderRadius: XRadius.allSmall,
                onTap: () => playPlaylist(ref, playlist.id),
                child: Icon(
                  Icons.play_arrow,
                  size: 20,
                  color: context.colors.accent,
                ),
              ),
            ),
          ),
      ],
    ),
  );
}

class _Wordmark extends StatelessWidget {
  const _Wordmark();

  @override
  Widget build(BuildContext context) => Row(
    children: [
      Container(
        width: 22,
        height: 22,
        decoration: BoxDecoration(
          color: context.colors.accent,
          borderRadius: XRadius.allSmall,
        ),
        child: Icon(
          Icons.graphic_eq,
          size: 15,
          color: context.colors.textOnAccent,
        ),
      ),
      const SizedBox(width: XSpace.sm),
      Flexible(
        child: Text(
          'XPlay',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(
            context,
          ).textTheme.titleMedium?.copyWith(letterSpacing: -0.2),
        ),
      ),
    ],
  );
}

class _RailItem extends StatelessWidget {
  const _RailItem({
    required this.section,
    required this.selected,
    required this.onTap,
    super.key,
  });

  final AppSection section;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: XSpace.sm, vertical: 1),
    child: Material(
      color: selected ? context.colors.accentWash : Colors.transparent,
      borderRadius: XRadius.allMedium,
      child: InkWell(
        onTap: onTap,
        borderRadius: XRadius.allMedium,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: XSpace.md,
            vertical: 9,
          ),
          child: Row(
            children: [
              Icon(
                selected ? section.selectedIcon : section.icon,
                size: 19,
                color: selected
                    ? context.colors.accent
                    : context.colors.textSecondary,
              ),
              const SizedBox(width: XSpace.md),
              // The rail is a fixed width, so at a large system font size
              // a label has to give rather than run off the edge.
              Expanded(
                child: Text(
                  section.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13.5,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected
                        ? context.colors.accent
                        : context.colors.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    ),
  );
}

class _BottomNav extends ConsumerWidget {
  const _BottomNav({required this.section});

  final AppSection section;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Container(
    decoration: BoxDecoration(
      color: context.colors.surface,
      border: Border(top: BorderSide(color: context.colors.divider)),
    ),
    child: SafeArea(
      top: false,
      child: Row(
        children: [
          for (final item in AppSection.values)
            Expanded(
              child: InkWell(
                key: AppShell.navKeyFor(item),
                onTap: () {
                  // Tapping Playlists while already inside one goes back
                  // out to the list, which is where that tab points.
                  if (item == AppSection.playlists &&
                      section == AppSection.playlists) {
                    closePlaylist(ref);
                  }
                  showSection(ref, item);
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: XSpace.sm),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        item == section ? item.selectedIcon : item.icon,
                        size: 21,
                        color: item == section
                            ? context.colors.accent
                            : context.colors.textTertiary,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        item.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 10.5,
                          fontWeight: FontWeight.w500,
                          color: item == section
                              ? context.colors.accent
                              : context.colors.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    ),
  );
}
