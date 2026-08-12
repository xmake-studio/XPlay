import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/theme.dart';
import '../../providers.dart';

/// Scrolling lyrics for the current track.
///
/// Synced lyrics highlight the current line and keep it centred. Scrolling is
/// the one kind of motion the app allows, so the follow is smooth rather than
/// a jump — but it only runs when the active line actually changes, not on
/// every position tick.
class LyricsView extends ConsumerStatefulWidget {
  const LyricsView({super.key});

  @override
  ConsumerState<LyricsView> createState() => _LyricsViewState();
}

class _LyricsViewState extends ConsumerState<LyricsView> {
  final ScrollController _scroll = ScrollController();

  int? _activeLine;
  String? _trackId;
  bool _userScrolled = false;

  /// The track a lookup has already been started for.
  ///
  /// The panel used to say "Looking for lyrics" while nothing was looking:
  /// the only lookup ever made was the one the download queue ran once, when
  /// the audio landed. Anything imported before the lookups worked, or while
  /// the service was down, sat there being not-looked-for forever, with a
  /// button the user had to know to press.
  String? _lookedUpFor;

  bool _searching = false;

  /// Height of one lyric line, used to compute the scroll offset.
  static const double _lineHeight = 34;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onUserScroll);
  }

  void _onUserScroll() {
    // Once the user takes over, stop fighting them for control.
    if (_scroll.position.userScrollDirection != ScrollDirection.idle) {
      _userScrolled = true;
    }
  }

  @override
  void dispose() {
    _scroll.removeListener(_onUserScroll);
    _scroll.dispose();
    super.dispose();
  }

  void _followActiveLine(int index, int total) {
    if (_userScrolled || !_scroll.hasClients) return;

    final viewport = _scroll.position.viewportDimension;
    final target = (index * _lineHeight) - (viewport / 2) + (_lineHeight / 2);
    final clamped = target.clamp(0.0, _scroll.position.maxScrollExtent);

    _scroll.animateTo(
      clamped,
      duration: const Duration(milliseconds: 220),
      curve: Curves.easeOut,
    );
  }

  /// Asks the lyrics provider about [track] and stores whatever comes back.
  ///
  /// A miss is recorded too, so the next play does not repeat the lookup —
  /// which is what the "Search again" button is for once something changes.
  Future<void> _fetch(Track track) async {
    if (_searching || !mounted) return;
    setState(() => _searching = true);

    final library = ref.read(libraryProvider);
    final sources = ref.read(sourceRegistryProvider);

    try {
      final lyrics = await sources.lyrics.find(
        trackId: track.id,
        title: track.title,
        artist: track.artist,
        album: track.album,
        duration: track.duration,
      );
      if (lyrics == null) {
        library.markLyricsNotFound(track.id);
      } else {
        library.saveLyrics(lyrics);
      }
      if (mounted) invalidateLibraryFrom(ref);
    } on XPlayFailure catch (failure) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(failure.message)),
      );
    } finally {
      if (mounted) setState(() => _searching = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final player = ref.watch(playerProvider);
    final lyrics = ref.watch(currentLyricsProvider);
    final track = player.currentTrack;

    if (track == null) return const SizedBox.shrink();

    // Reset the follow state when the track changes.
    if (_trackId != track.id) {
      _trackId = track.id;
      _userScrolled = false;
      _activeLine = null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_scroll.hasClients) _scroll.jumpTo(0);
      });
    }

    // Nothing has ever been looked up for this track. Do it now rather than
    // describing a search that is not happening.
    if (lyrics == null && _lookedUpFor != track.id) {
      _lookedUpFor = track.id;
      WidgetsBinding.instance.addPostFrameCallback((_) => _fetch(track));
    }

    if (lyrics == null) {
      return _Message(
        icon: Icons.lyrics_outlined,
        title: 'Looking for lyrics',
        detail: 'Searching LRCLIB for this track.',
      );
    }

    if (lyrics.isEmpty) {
      return _Message(
        icon: Icons.lyrics_outlined,
        title: 'No lyrics found',
        detail: 'Nothing was found for this track. If the title or artist is '
            'off, correcting it and searching again usually finds them.',
        action: _FetchButton(
          label: _searching ? 'Searching' : 'Search again',
          onPressed: _searching ? null : () => _fetch(track),
        ),
      );
    }

    if (!lyrics.isSynced) {
      return Scrollbar(
        controller: _scroll,
        child: SingleChildScrollView(
          controller: _scroll,
          padding: const EdgeInsets.all(XSpace.xl),
          child: Text(
            lyrics.plainText ?? '',
            style: TextStyle(
              fontSize: 15,
              height: 1.7,
              color: context.colors.textSecondary,
            ),
          ),
        ),
      );
    }

    final active = lyrics.indexAt(player.position);
    if (active != null && active != _activeLine) {
      _activeLine = active;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _followActiveLine(active, lyrics.lines.length),
      );
    }

    return Stack(
      children: [
        ListView.builder(
          controller: _scroll,
          padding: const EdgeInsets.symmetric(
            horizontal: XSpace.xl,
            vertical: XSpace.xxl,
          ),
          itemCount: lyrics.lines.length,
          itemExtent: _lineHeight,
          itemBuilder: (context, index) {
            final line = lyrics.lines[index];
            final isActive = index == active;
            return InkWell(
              onTap: () => player.seek(line.at),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  line.isBlank ? '·' : line.text,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: isActive ? 17 : 15,
                    fontWeight: isActive ? FontWeight.w700 : FontWeight.w400,
                    color: isActive
                        ? context.colors.accent
                        : (index < (active ?? -1)
                            ? context.colors.textTertiary
                            : context.colors.textSecondary),
                  ),
                ),
              ),
            );
          },
        ),
        if (_userScrolled)
          Positioned(
            right: XSpace.md,
            bottom: XSpace.md,
            child: FilledButton.icon(
              onPressed: () {
                setState(() => _userScrolled = false);
                if (active != null) {
                  _followActiveLine(active, lyrics.lines.length);
                }
              },
              icon: const Icon(Icons.my_location, size: 15),
              label: const Text('Follow'),
            ),
          ),
      ],
    );
  }
}

class _FetchButton extends StatelessWidget {
  const _FetchButton({required this.label, required this.onPressed});

  final String label;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) =>
      OutlinedButton(onPressed: onPressed, child: Text(label));
}

class _Message extends StatelessWidget {
  const _Message({
    required this.icon,
    required this.title,
    required this.detail,
    this.action,
  });

  final IconData icon;
  final String title;
  final String detail;
  final Widget? action;

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(XSpace.xl),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 28, color: context.colors.textTertiary),
              const SizedBox(height: XSpace.md),
              Text(title, style: Theme.of(context).textTheme.titleSmall),
              const SizedBox(height: XSpace.xs),
              Text(
                detail,
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (action != null) ...[
                const SizedBox(height: XSpace.lg),
                action!,
              ],
            ],
          ),
        ),
      );
}
