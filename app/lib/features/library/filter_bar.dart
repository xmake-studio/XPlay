import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/theme.dart';
import '../../providers.dart';
import '../../ui/navigation.dart';

/// Search box plus genre, mood and artist filters.
///
/// Facet rows only appear when the collection actually has values for them, so
/// a fresh install is not covered in empty controls.
///
/// With [playlistId] set the bar filters that playlist instead of the library:
/// same controls, same query object, but written to that playlist's own filter
/// and offered only the facets its own tracks carry — a genre no track in the
/// playlist has is a chip that can only ever empty the list.
class FilterBar extends ConsumerStatefulWidget {
  const FilterBar({this.playlistId, super.key});

  final String? playlistId;

  @override
  ConsumerState<FilterBar> createState() => _FilterBarState();
}

class _FilterBarState extends ConsumerState<FilterBar> {
  final TextEditingController _search = TextEditingController();
  bool _expanded = false;

  StateProvider<LibraryQuery> get _query {
    final playlistId = widget.playlistId;
    return playlistId == null
        ? libraryQueryProvider
        : playlistQueryProvider(playlistId);
  }

  @override
  void initState() {
    super.initState();
    // The filter outlives the widget — a playlist keeps its own, and the
    // library screen is rebuilt out of the IndexedStack — so the box has to
    // start out saying what is actually being filtered on.
    _search.text = ref.read(_query).text;
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _update(LibraryQuery Function(LibraryQuery current) change) {
    final notifier = ref.read(_query.notifier);
    notifier.state = change(notifier.state);
  }

  /// Enter in the search box.
  ///
  /// Filtering already happened as the text was typed, so pressing Enter is
  /// the user confirming they meant it and found nothing. When the library has
  /// no match — always the case for a pasted link — the text is handed to
  /// *Find music* rather than discarded, which is the difference between
  /// "there is nothing here" and "let me go and get it".
  ///
  /// A match that does exist is left alone: the user is looking at it. Inside a
  /// playlist nothing is handed off at all: "not in this playlist" says nothing
  /// about whether the library has it, and going to fetch a copy of a track
  /// already owned is the wrong answer to an empty playlist search.
  void _submit(String value) {
    final text = value.trim();
    if (text.isEmpty) return;
    if (widget.playlistId != null) return;
    if (ref.read(libraryTracksProvider).isNotEmpty) return;
    lookUpInFindMusic(ref, text);
  }

  @override
  Widget build(BuildContext context) {
    final playlistId = widget.playlistId;
    final query = ref.watch(_query);

    // The query can be cleared from outside the bar — "Clear all filters" here,
    // the same button in an empty result — and the box has to follow, or it
    // goes on displaying a search that is no longer being applied. Through a
    // listener rather than straight from `build`: writing to the controller
    // mid-build notifies the field that is being built.
    ref.listen(_query, (previous, next) {
      if (_search.text == next.text) return;
      _search.value = TextEditingValue(
        text: next.text,
        selection: TextSelection.collapsed(offset: next.text.length),
      );
    });

    final List<FacetCount> genres;
    final List<FacetCount> moods;
    final List<FacetCount> artists;
    if (playlistId == null) {
      genres = ref.watch(genreFacetsProvider);
      moods = ref.watch(moodFacetsProvider);
      artists = ref.watch(artistFacetsProvider);
    } else {
      // Counted over the playlist itself. Cheap: a playlist is tens or hundreds
      // of tracks, and this only reruns when its contents change.
      final tracks = ref.watch(playlistTracksProvider(playlistId));
      genres = _facets(tracks, (track) => track.genres);
      moods = _facets(tracks, (track) => track.moods);
      artists = _facets(
        tracks,
        (track) => {track.artist, ...track.additionalArtists},
      );
    }

    final hasFacets =
        genres.isNotEmpty || moods.isNotEmpty || artists.isNotEmpty;

    return Padding(
      padding: const EdgeInsets.fromLTRB(XSpace.lg, 0, XSpace.lg, XSpace.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _search,
                  onChanged: (value) => _update((q) => q.copyWith(text: value)),
                  textInputAction: TextInputAction.search,
                  onSubmitted: _submit,
                  decoration: InputDecoration(
                    hintText: 'Search titles, artists, albums',
                    prefixIcon: const Icon(Icons.search, size: 18),
                    prefixIconConstraints: const BoxConstraints(
                      minWidth: 38,
                      minHeight: 38,
                    ),
                    suffixIcon: query.text.isEmpty
                        ? null
                        : IconButton(
                            icon: const Icon(Icons.close, size: 16),
                            onPressed: () {
                              _search.clear();
                              _update((q) => q.copyWith(text: ''));
                            },
                          ),
                  ),
                ),
              ),
              const SizedBox(width: XSpace.sm),
              _Toggle(
                icon: Icons.download_done,
                tooltip: 'Downloaded only',
                selected: query.downloadedOnly,
                onTap: () => _update(
                  (q) => q.copyWith(downloadedOnly: !q.downloadedOnly),
                ),
              ),
              const SizedBox(width: XSpace.xs),
              _Toggle(
                icon: Icons.favorite,
                tooltip: 'Liked only',
                selected: query.favouritesOnly,
                onTap: () => _update(
                  (q) => q.copyWith(favouritesOnly: !q.favouritesOnly),
                ),
              ),
              if (hasFacets) ...[
                const SizedBox(width: XSpace.xs),
                _Toggle(
                  icon: Icons.filter_alt_outlined,
                  tooltip: 'Filters',
                  selected: _expanded || query.activeFilterCount > 0,
                  badge: query.activeFilterCount,
                  onTap: () => setState(() => _expanded = !_expanded),
                ),
              ],
            ],
          ),
          if (_expanded && hasFacets) ...[
            const SizedBox(height: XSpace.md),
            _FacetRow(
              label: 'Genre',
              facets: genres,
              selected: query.genres,
              onToggle: (value) => _update((q) => q.toggleGenre(value)),
            ),
            _FacetRow(
              label: 'Mood',
              facets: moods,
              selected: query.moods,
              onToggle: (value) => _update((q) => q.toggleMood(value)),
            ),
            _FacetRow(
              label: 'Artist',
              facets: artists.take(24).toList(),
              selected: query.artists,
              onToggle: (value) => _update((q) => q.toggleArtist(value)),
            ),
            if (query.activeFilterCount > 0)
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  onPressed: () => _update((q) => q.cleared()),
                  child: const Text('Clear all filters'),
                ),
              ),
          ],
        ],
      ),
    );
  }
}

/// Counts one facet across [tracks], most common first.
///
/// Case is folded for counting but the first spelling seen is the one shown, so
/// "Lo-fi" and "lo-fi" are one chip rather than two that each hide half the
/// playlist.
List<FacetCount> _facets(
  List<Track> tracks,
  Iterable<String> Function(Track track) valuesOf,
) {
  final counts = <String, int>{};
  final labels = <String, String>{};
  for (final track in tracks) {
    for (final raw in valuesOf(track)) {
      final value = raw.trim();
      if (value.isEmpty) continue;
      final key = value.toLowerCase();
      counts[key] = (counts[key] ?? 0) + 1;
      labels.putIfAbsent(key, () => value);
    }
  }

  final keys = counts.keys.toList()
    ..sort((a, b) {
      final byCount = counts[b]!.compareTo(counts[a]!);
      return byCount != 0 ? byCount : a.compareTo(b);
    });

  return [
    for (final key in keys)
      FacetCount(value: labels[key]!, count: counts[key]!),
  ];
}

class _FacetRow extends StatelessWidget {
  const _FacetRow({
    required this.label,
    required this.facets,
    required this.selected,
    required this.onToggle,
  });

  final String label;
  final List<FacetCount> facets;
  final Set<String> selected;
  final ValueChanged<String> onToggle;

  @override
  Widget build(BuildContext context) {
    if (facets.isEmpty) return const SizedBox.shrink();

    return Padding(
      padding: const EdgeInsets.only(bottom: XSpace.sm),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 52,
            child: Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(label, style: Theme.of(context).textTheme.labelSmall),
            ),
          ),
          Expanded(
            child: Wrap(
              spacing: XSpace.xs,
              runSpacing: XSpace.xs,
              children: [
                for (final facet in facets)
                  FilterChip(
                    label: Text('${facet.value} ${facet.count}'),
                    selected: selected.contains(facet.value),
                    onSelected: (_) => onToggle(facet.value),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Toggle extends StatelessWidget {
  const _Toggle({
    required this.icon,
    required this.tooltip,
    required this.selected,
    required this.onTap,
    this.badge = 0,
  });

  final IconData icon;
  final String tooltip;
  final bool selected;
  final VoidCallback onTap;
  final int badge;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: tooltip,
    child: Material(
      color: selected
          ? context.colors.accentWash
          : context.colors.surfaceRaised,
      borderRadius: XRadius.allMedium,
      child: InkWell(
        onTap: onTap,
        borderRadius: XRadius.allMedium,
        child: Container(
          height: 38,
          padding: const EdgeInsets.symmetric(horizontal: XSpace.md),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: XRadius.allMedium,
            border: Border.all(
              color: selected ? context.colors.accent : context.colors.divider,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 16,
                color: selected
                    ? context.colors.accent
                    : context.colors.textSecondary,
              ),
              if (badge > 0) ...[
                const SizedBox(width: 5),
                Text(
                  '$badge',
                  style: TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w700,
                    color: context.colors.accent,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    ),
  );
}
