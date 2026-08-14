import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/theme.dart';
import '../../providers.dart';
import '../../ui/navigation.dart';

/// Search box plus genre, mood and artist filters.
///
/// Facet rows only appear when the library actually has values for them, so a
/// fresh install is not covered in empty controls.
class FilterBar extends ConsumerStatefulWidget {
  const FilterBar({super.key});

  @override
  ConsumerState<FilterBar> createState() => _FilterBarState();
}

class _FilterBarState extends ConsumerState<FilterBar> {
  final TextEditingController _search = TextEditingController();
  bool _expanded = false;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _update(LibraryQuery Function(LibraryQuery current) change) {
    final notifier = ref.read(libraryQueryProvider.notifier);
    notifier.state = change(notifier.state);
  }

  /// Enter in the library's search box.
  ///
  /// Filtering already happened as the text was typed, so pressing Enter is
  /// the user confirming they meant it and found nothing. When the library has
  /// no match — always the case for a pasted link — the text is handed to
  /// *Find music* rather than discarded, which is the difference between
  /// "there is nothing here" and "let me go and get it".
  ///
  /// A match that does exist is left alone: the user is looking at it.
  void _submit(String value) {
    final text = value.trim();
    if (text.isEmpty) return;
    if (ref.read(libraryTracksProvider).isNotEmpty) return;
    lookUpInFindMusic(ref, text);
  }

  @override
  Widget build(BuildContext context) {
    final query = ref.watch(libraryQueryProvider);
    final genres = ref.watch(genreFacetsProvider);
    final moods = ref.watch(moodFacetsProvider);
    final artists = ref.watch(artistFacetsProvider);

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
              child: Text(
                label,
                style: Theme.of(context).textTheme.labelSmall,
              ),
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
                    materialTapTargetSize:
                        MaterialTapTargetSize.shrinkWrap,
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
          color: selected ? context.colors.accentWash : context.colors.surfaceRaised,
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
                    color: selected ? context.colors.accent : context.colors.textSecondary,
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
