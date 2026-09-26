import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../imports/import_service.dart';
import '../../providers.dart';
import '../../sources/source_models.dart';
import '../../ui/navigation.dart';
import 'local_file_import.dart';
import 'spotify_export_import.dart';
import 'spotify_liked_import.dart';

/// State of the import screen.
sealed class _ImportState {
  const _ImportState();
}

class _Idle extends _ImportState {
  const _Idle();
}

class _Working extends _ImportState {
  const _Working(this.message);

  final String message;
}

class _Ready extends _ImportState {
  const _Ready(this.preview);

  final ImportPreview preview;
}

class _Failed extends _ImportState {
  const _Failed(this.failure);

  final XPlayFailure failure;
}

/// Find and import music: paste a link, or search.
class SearchScreen extends ConsumerStatefulWidget {
  const SearchScreen({super.key});

  @override
  ConsumerState<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends ConsumerState<SearchScreen> {
  final TextEditingController _input = TextEditingController();

  _ImportState _state = const _Idle();
  ChapterMode _chapterMode = ChapterMode.wholeVideo;
  bool _createPlaylist = true;
  AudioQuality? _quality;

  /// Source ids the user has ticked.
  ///
  /// Everything is ticked when a preview arrives, so the default is still
  /// "import the lot" and choosing a subset is a matter of unticking. The set
  /// is keyed on the source id, which is what survives the list underneath it
  /// being swapped when the chapter mode changes.
  final Set<String> _selected = {};

  /// Source ids the user has hearted, to be starred by the import.
  ///
  /// Empty by default, unlike [_selected]: importing everything shown is the
  /// obvious intent, liking everything shown is not.
  final Set<String> _liked = {};

  @override
  void initState() {
    super.initState();
    // The shell keeps every section alive, so this screen is usually already
    // mounted when the library hands something over; [build]'s listener covers
    // that case and this one covers a first visit.
    final pending = ref.read(pendingImportQueryProvider);
    if (pending != null) {
      WidgetsBinding.instance
          .addPostFrameCallback((_) => _acceptHandOff(pending));
    }
  }

  /// Takes the text the library's search box could not match and looks it up.
  ///
  /// The input is filled in as well as searched so the user can see what was
  /// carried across and correct it, rather than watching a search run on text
  /// they can no longer read.
  void _acceptHandOff(String text) {
    if (!mounted) return;
    ref.read(pendingImportQueryProvider.notifier).state = null;
    _input.text = text;
    _lookUp();
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  AudioQuality get _effectiveQuality =>
      _quality ?? ref.read(settingsProvider).downloadQuality;

  Future<void> _lookUp() async {
    final text = _input.text.trim();
    if (text.isEmpty) return;

    setState(() {
      _state = const _Working('Looking that up');
      _selected.clear();
      _liked.clear();
    });

    try {
      final preview = await ref.read(importServiceProvider).preview(text);
      if (!mounted) return;
      setState(() {
        _state = _Ready(preview);
        // Splitting is the point of importing a long video, so default to it.
        _chapterMode = preview.canSplitChapters
            ? ChapterMode.splitInPlace
            : ChapterMode.wholeVideo;
        _selectAll(preview);
      });
    } on XPlayFailure catch (failure) {
      if (!mounted) return;
      setState(() => _state = _Failed(failure));
    }
  }

  /// Ticks everything the current mode would import.
  void _selectAll(ImportPreview preview) {
    _selected
      ..clear()
      ..addAll(preview.tracksFor(_chapterMode).map((track) => track.ref.id));
  }

  void _setChapterMode(ImportPreview preview, ChapterMode mode) {
    setState(() {
      _chapterMode = mode;
      // Each mode has its own set of source ids, so a selection made against
      // one means nothing against another. Start from everything again.
      _selectAll(preview);
    });
  }

  Future<void> _import(ImportPreview preview) async {
    final chosen = [
      for (final track in preview.tracksFor(_chapterMode))
        if (_selected.contains(track.ref.id)) track,
    ];
    if (chosen.isEmpty) return;

    setState(() => _state = const _Working('Adding to your library'));

    try {
      final result = await ref.read(importServiceProvider).commit(
            preview,
            quality: _effectiveQuality,
            mode: _chapterMode,
            createPlaylist: _createPlaylist,
            only: chosen,
            starSourceIds: {..._liked},
          );

      if (!mounted) return;
      invalidateLibraryFrom(ref);
      setState(() {
        _state = const _Idle();
        _input.clear();
        _liked.clear();
      });

      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(result.summary)),
      );
    } on XPlayFailure catch (failure) {
      if (!mounted) return;
      setState(() => _state = _Failed(failure));
    }
  }

  @override
  Widget build(BuildContext context) {
    // Fires when the library hands something over while this screen is already
    // built, which is the usual way round.
    ref.listen<String?>(pendingImportQueryProvider, (_, next) {
      if (next != null) _acceptHandOff(next);
    });

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(
            XSpace.lg,
            XSpace.lg,
            XSpace.lg,
            XSpace.md,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('Find music', style: Theme.of(context).textTheme.titleLarge),
              const SizedBox(height: XSpace.md),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      controller: _input,
                      onSubmitted: (_) => _lookUp(),
                      decoration: const InputDecoration(
                        hintText: 'Paste a link from YouTube, Spotify, '
                            'SoundCloud, Bandcamp, Deezer and more, or '
                            'search by name',
                        prefixIcon: Icon(Icons.link, size: 18),
                      ),
                    ),
                  ),
                  const SizedBox(width: XSpace.sm),
                  FilledButton(
                    onPressed: _state is _Working ? null : _lookUp,
                    child: const Text('Look up'),
                  ),
                ],
              ),
              const SizedBox(height: XSpace.sm),
              // The other ways in, on their own line and wrapping: they are a
              // set that grows, and a window narrow enough to run out of room
              // should reflow them rather than clip the last one.
              Wrap(
                spacing: XSpace.sm,
                runSpacing: XSpace.sm,
                children: [
                  OutlinedButton.icon(
                    onPressed: () => showLocalFileImport(context, ref),
                    icon: const Icon(Icons.folder_open, size: 17),
                    label: const Text('Add files'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => showSpotifyExportImport(context, ref),
                    icon: const Icon(Icons.folder_zip_outlined, size: 17),
                    label: const Text('Spotify export'),
                  ),
                  // The export cannot say when anything was liked. This can,
                  // which is the only way Liked Songs comes back in order.
                  OutlinedButton.icon(
                    onPressed: () => showSpotifyLikedImport(context, ref),
                    icon: const Icon(Icons.favorite_outline, size: 17),
                    label: const Text('Liked Songs'),
                  ),
                ],
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: switch (_state) {
            _Idle() => const _SupportedSources(),
            _Working(:final message) => _Busy(message: message),
            _Failed(:final failure) => _FailurePanel(
                failure: failure,
                onRetry: _lookUp,
              ),
            _Ready(:final preview) => _PreviewPanel(
                preview: preview,
                quality: _effectiveQuality,
                chapterMode: _chapterMode,
                createPlaylist: _createPlaylist,
                selected: _selected,
                onQuality: (value) => setState(() => _quality = value),
                onChapterMode: (value) => _setChapterMode(preview, value),
                onCreatePlaylist: (value) =>
                    setState(() => _createPlaylist = value),
                onToggleSelected: (id) => setState(() {
                  if (!_selected.remove(id)) _selected.add(id);
                }),
                onSelectAll: () => setState(() {
                  final all = preview.tracksFor(_chapterMode);
                  if (_selected.length >= all.length) {
                    _selected.clear();
                  } else {
                    _selectAll(preview);
                  }
                }),
                onImport: () => _import(preview),
                liked: _liked,
                onToggleLiked: (id) => setState(() {
                  if (!_liked.remove(id)) _liked.add(id);
                }),
                onLikeAll: () => setState(() {
                  final all = preview.tracksFor(_chapterMode);
                  if (_liked.length >= all.length) {
                    _liked.clear();
                  } else {
                    _liked
                      ..clear()
                      ..addAll(all.map((track) => track.ref.id));
                  }
                }),
              ),
          },
        ),
      ],
    );
  }
}

class _Busy extends StatelessWidget {
  const _Busy({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) => Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(height: XSpace.lg),
            Text(message, style: Theme.of(context).textTheme.bodyMedium),
          ],
        ),
      );
}

class _FailurePanel extends StatelessWidget {
  const _FailurePanel({required this.failure, required this.onRetry});

  final XPlayFailure failure;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Padding(
            padding: const EdgeInsets.all(XSpace.xl),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      failure.isUserFault
                          ? Icons.info_outline
                          : Icons.error_outline,
                      color:
                          failure.isUserFault ? context.colors.warning : context.colors.error,
                      size: 20,
                    ),
                    const SizedBox(width: XSpace.sm),
                    Expanded(
                      child: Text(
                        failure.message,
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ),
                  ],
                ),
                if (failure.hint != null) ...[
                  const SizedBox(height: XSpace.sm),
                  Text(
                    failure.hint!,
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                ],
                if (failure.isRetryable) ...[
                  const SizedBox(height: XSpace.lg),
                  OutlinedButton(
                    onPressed: onRetry,
                    child: const Text('Try again'),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
}

class _PreviewPanel extends ConsumerWidget {
  const _PreviewPanel({
    required this.preview,
    required this.quality,
    required this.chapterMode,
    required this.createPlaylist,
    required this.selected,
    required this.onQuality,
    required this.onChapterMode,
    required this.onCreatePlaylist,
    required this.onToggleSelected,
    required this.onSelectAll,
    required this.onImport,
    required this.liked,
    required this.onToggleLiked,
    required this.onLikeAll,
  });

  final ImportPreview preview;
  final AudioQuality quality;
  final ChapterMode chapterMode;
  final bool createPlaylist;
  final Set<String> selected;
  final ValueChanged<AudioQuality> onQuality;
  final ValueChanged<ChapterMode> onChapterMode;
  final ValueChanged<bool> onCreatePlaylist;
  final ValueChanged<String> onToggleSelected;
  final VoidCallback onSelectAll;
  final VoidCallback onImport;

  /// Source ids that will be starred by the import.
  final Set<String> liked;
  final ValueChanged<String> onToggleLiked;
  final VoidCallback onLikeAll;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final library = ref.watch(libraryProvider);
    final tracks = preview.tracksFor(chapterMode);
    final estimate = preview.estimateFor(quality, mode: chapterMode);
    final count = selected.length;
    final allSelected = count >= tracks.length && tracks.isNotEmpty;

    // Counted against what this mode would actually import rather than
    // against the preview's headline list: splitting a video the library
    // already has does not mean it already has the thirty songs inside it.
    final existingIds = {
      for (final track in tracks)
        if (library.trackBySource(track.ref) != null) track.ref.id,
    };

    // Which service each row came from, once there is more than one of them
    // to tell apart — a search asks every enabled source, and choosing
    // between two uploads of the same song is partly choosing between the
    // places they live.
    final registry = ref.watch(sourceRegistryProvider);
    final mixed = tracks.map((track) => track.ref.provider).toSet().length > 1;

    // One scroll view over the whole panel rather than a fixed header above a
    // small scrolling list. The header is tall — a size summary, a quality
    // picker, the chapter modes and a switch — and on a laptop it left the
    // track list a few rows high, which is the part you actually need to read
    // before importing.
    return CustomScrollView(
      primary: false,
      slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.all(XSpace.lg),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
              Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          preview.title,
                          style: Theme.of(context).textTheme.titleMedium,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          '${preview.kind.label}'
                          '${preview.author == null ? '' : ' · ${preview.author}'}',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  FilledButton.icon(
                    onPressed: count == 0 ? null : onImport,
                    icon: const Icon(Icons.download, size: 17),
                    label: Text(
                      count == 1 ? 'Import' : 'Import $count',
                    ),
                  ),
                ],
              ),
              const SizedBox(height: XSpace.md),

              // The size readout the user asked for, before committing.
              _SizeSummary(
                trackCount: tracks.length,
                estimate: estimate,
                alreadyHave: existingIds.length,
                isChapterSplit: chapterMode == ChapterMode.splitInPlace,
              ),

              const SizedBox(height: XSpace.md),
              _QualityPicker(selected: quality, onChanged: onQuality),

              if (preview.canSplitChapters) ...[
                const SizedBox(height: XSpace.md),
                _ChapterModePicker(
                  chapterCount: preview.chapters.length,
                  selected: chapterMode,
                  onChanged: onChapterMode,
                ),
              ],

              if (tracks.length > 1)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: createPlaylist,
                  onChanged: onCreatePlaylist,
                  title: Text(
                    'Create a playlist',
                    style: Theme.of(context).textTheme.labelLarge,
                  ),
                  subtitle: Text(
                    'Find it under Playlists once the import finishes.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ),
        ),
        const SliverToBoxAdapter(child: Divider(height: 1)),
        if (tracks.length > 1)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                XSpace.lg,
                XSpace.sm,
                XSpace.sm,
                XSpace.sm,
              ),
              child: Row(
                children: [
                  Text(
                    '$count of ${tracks.length} selected',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                  const Spacer(),
                  TextButton.icon(
                    onPressed: onLikeAll,
                    icon: Icon(
                      liked.length >= tracks.length && tracks.isNotEmpty
                          ? Icons.favorite
                          : Icons.favorite_border,
                      size: 16,
                    ),
                    label: const Text('Like all'),
                  ),
                  TextButton(
                    onPressed: onSelectAll,
                    child: Text(allSelected ? 'Select none' : 'Select all'),
                  ),
                ],
              ),
            ),
          ),
        SliverList.builder(
          itemCount: tracks.length,
          itemBuilder: (context, index) {
            final track = tracks[index];
            return _ResultRow(
              track: track,
              index: index + 1,
              // Everything is pickable now. Choosing which songs to take out
              // of a playlist or a compilation is the common case; it used
              // to be offered for search results only, so importing a
              // hundred-video playlist was all or nothing.
              selectable: tracks.length > 1,
              selected: selected.contains(track.ref.id),
              alreadyInLibrary: existingIds.contains(track.ref.id),
              onToggle: () => onToggleSelected(track.ref.id),
              liked: liked.contains(track.ref.id),
              onToggleLiked: () => onToggleLiked(track.ref.id),
              sourceName:
                  mixed ? registry.displayNameFor(track.ref.provider) : null,
            );
          },
        ),
      ],
    );
  }
}

/// How to treat a long video that has a track list in its description.
class _ChapterModePicker extends StatelessWidget {
  const _ChapterModePicker({
    required this.chapterCount,
    required this.selected,
    required this.onChanged,
  });

  final int chapterCount;
  final ChapterMode selected;
  final ValueChanged<ChapterMode> onChanged;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'A track list of $chapterCount songs was found in the description',
            style: Theme.of(context).textTheme.labelLarge,
          ),
          const SizedBox(height: XSpace.xs),
          RadioGroup<ChapterMode>(
            groupValue: selected,
            onChanged: (value) {
              if (value != null) onChanged(value);
            },
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final mode in ChapterMode.values)
                  RadioListTile<ChapterMode>(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    value: mode,
                    title: Text(
                      mode.label,
                      style: Theme.of(context).textTheme.labelLarge,
                    ),
                    subtitle: Text(
                      mode.blurb,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
              ],
            ),
          ),
        ],
      );
}

class _SizeSummary extends StatelessWidget {
  const _SizeSummary({
    required this.trackCount,
    required this.estimate,
    required this.alreadyHave,
    required this.isChapterSplit,
  });

  final int trackCount;
  final DownloadEstimate estimate;
  final int alreadyHave;
  final bool isChapterSplit;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(XSpace.md),
        decoration: BoxDecoration(
          color: context.colors.surface,
          borderRadius: XRadius.allMedium,
          border: Border.all(color: context.colors.divider),
        ),
        child: Row(
          children: [
            _Stat(label: 'Tracks', value: '$trackCount'),
            _Stat(
              label: 'Length',
              value: Fmt.durationLong(estimate.totalDuration),
            ),
            _Stat(
              label: 'Download size',
              value: estimate.formattedSize,
              emphasised: true,
            ),
            if (alreadyHave > 0)
              _Stat(label: 'Already have', value: '$alreadyHave'),
          ],
        ),
      );
}

class _Stat extends StatelessWidget {
  const _Stat({
    required this.label,
    required this.value,
    this.emphasised = false,
  });

  final String label;
  final String value;
  final bool emphasised;

  @override
  Widget build(BuildContext context) => Expanded(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(label, style: Theme.of(context).textTheme.labelSmall),
            Text(
              value,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w700,
                color: emphasised ? context.colors.accent : context.colors.textPrimary,
              ),
            ),
          ],
        ),
      );
}

class _QualityPicker extends StatelessWidget {
  const _QualityPicker({required this.selected, required this.onChanged});

  final AudioQuality selected;
  final ValueChanged<AudioQuality> onChanged;

  @override
  Widget build(BuildContext context) => Wrap(
        spacing: XSpace.xs,
        runSpacing: XSpace.xs,
        children: [
          for (final quality in AudioQuality.values)
            Tooltip(
              message: quality.blurb,
              child: ChoiceChip(
                label: Text('${quality.label} · ${quality.nominalKbps}k'),
                selected: quality == selected,
                onSelected: (_) => onChanged(quality),
              ),
            ),
        ],
      );
}

class _ResultRow extends StatelessWidget {
  const _ResultRow({
    required this.track,
    required this.index,
    required this.selectable,
    required this.selected,
    required this.alreadyInLibrary,
    required this.onToggle,
    required this.liked,
    required this.onToggleLiked,
    this.sourceName,
  });

  final SourceTrack track;

  /// The service this row came from, when the list mixes several.
  final String? sourceName;
  final int index;
  final bool selectable;
  final bool selected;
  final bool alreadyInLibrary;
  final VoidCallback onToggle;

  /// Whether this one will be starred when the import runs.
  final bool liked;
  final VoidCallback onToggleLiked;

  @override
  Widget build(BuildContext context) => InkWell(
        onTap: selectable ? onToggle : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: XSpace.lg,
            vertical: XSpace.sm,
          ),
          child: Row(
            children: [
              if (selectable)
                Checkbox(value: selected, onChanged: (_) => onToggle())
              else
                SizedBox(
                  width: 28,
                  child: Text(
                    '$index',
                    style: Theme.of(context).textTheme.labelSmall,
                  ),
                ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      track.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.labelLarge,
                    ),
                    Text(
                      sourceName == null
                          ? track.artist
                          : '${track.artist} · $sourceName',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ],
                ),
              ),
              if (alreadyInLibrary)
                Padding(
                  padding: EdgeInsets.only(right: XSpace.sm),
                  child: Tooltip(
                    message: 'Already in your library',
                    child: Icon(
                      Icons.check_circle_outline,
                      size: 15,
                      color: context.colors.success,
                    ),
                  ),
                ),
              Text(
                Fmt.duration(track.duration),
                style: Theme.of(context).textTheme.bodySmall,
              ),
              // Liking at the moment of adding, rather than importing first
              // and then going to find the song in the library to like it
              // there. Applied by the import itself, so a song the library
              // already had is starred too.
              IconButton(
                iconSize: 16,
                visualDensity: VisualDensity.compact,
                tooltip: liked ? 'Do not like' : 'Like when imported',
                onPressed: onToggleLiked,
                icon: Icon(
                  liked ? Icons.favorite : Icons.favorite_border,
                  color: liked
                      ? context.colors.accent
                      : context.colors.textTertiary,
                ),
              ),
            ],
          ),
        ),
      );
}

class _SupportedSources extends StatelessWidget {
  const _SupportedSources();

  static const List<({IconData icon, String title, String detail})> _sources = [
    (
      icon: Icons.link,
      title: 'YouTube video or playlist',
      detail: 'Copies the Opus audio stream directly. No re-encoding, so a '
          'track keeps its full quality at roughly half the size of MP3 320.',
    ),
    (
      icon: Icons.format_list_numbered,
      title: 'One long video with a track list',
      detail: 'Chapters or timestamps in the description become separate '
          'tracks, and the video is only downloaded once.',
    ),
    (
      icon: Icons.graphic_eq,
      title: 'SoundCloud, Bandcamp or Audius',
      detail: 'A track, a set or album, or everything on a profile — its '
          'uploads, or on SoundCloud its likes — in one link.',
    ),
    (
      icon: Icons.account_balance_outlined,
      title: 'Internet Archive',
      detail: 'Any item with audio in it: a live concert, an album, an old '
          'record. Often in FLAC, which Best available keeps.',
    ),
    (
      icon: Icons.playlist_add_check,
      title: 'Spotify playlist, album or track',
      detail: 'Reads the track list, then finds each song to download. Needs '
          'your own Spotify app credentials in Settings.',
    ),
    (
      icon: Icons.queue_music,
      title: 'Deezer playlist, album or artist',
      detail: 'The same as Spotify, with nothing to set up: public playlists '
          'are read straight from the link.',
    ),
    (
      icon: Icons.audio_file_outlined,
      title: 'Your own audio files',
      detail: 'mp3, m4a, flac, opus and more, with a title and artist you '
          'choose.',
    ),
    (
      icon: Icons.search,
      title: 'Anything else',
      detail: 'Searches YouTube and every source switched on in Settings at '
          'once, so you can pick the right upload of a song.',
    ),
  ];

  @override
  Widget build(BuildContext context) => ListView(
        primary: false,
        padding: const EdgeInsets.all(XSpace.lg),
        children: [
          Text(
            'What you can import',
            style: Theme.of(context).textTheme.labelMedium,
          ),
          const SizedBox(height: XSpace.md),
          for (final source in _sources)
            Padding(
              padding: const EdgeInsets.only(bottom: XSpace.lg),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(source.icon, size: 18, color: context.colors.accent),
                  const SizedBox(width: XSpace.md),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          source.title,
                          style: Theme.of(context).textTheme.labelLarge,
                        ),
                        const SizedBox(height: 2),
                        Text(
                          source.detail,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
        ],
      );
}
