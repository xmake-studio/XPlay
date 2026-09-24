import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../imports/import_service.dart';
import '../../providers.dart';

/// Opens the "other versions" browser for [track].
Future<void> showVariantsSheet(BuildContext context, Track track) =>
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: context.colors.surfaceRaised,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: XRadius.large),
      ),
      builder: (context) => VariantsSheet(track: track),
    );

/// Finds and downloads other versions of a track: instrumental, slowed,
/// remix, cover and so on.
///
/// Each variant is added as its own library entry linked back to the original,
/// so the two can sit side by side and be filtered apart.
///
/// *All* is the tab that runs every search at once. The per-variant tabs answer
/// "is there a slowed edit of this", which is a question worth asking one at a
/// time; the usual question is "what versions of this exist at all", and
/// answering that by clicking through eight tabs — six of which come back
/// empty — is eight waits for one answer.
class VariantsSheet extends ConsumerStatefulWidget {
  const VariantsSheet({required this.track, super.key});

  final Track track;

  @override
  ConsumerState<VariantsSheet> createState() => _VariantsSheetState();
}

/// Which tab is open: one variant, or all of them.
///
/// A nullable [TrackVariant] cannot express this — null already means "nothing
/// picked yet", which is the sheet's opening state and shows a hint rather than
/// a list.
sealed class _Tab {
  const _Tab();
}

class _AllTab extends _Tab {
  const _AllTab();
}

class _OneTab extends _Tab {
  const _OneTab(this.variant);

  final TrackVariant variant;
}

class _VariantsSheetState extends ConsumerState<VariantsSheet> {
  _Tab? _selected;
  bool _searching = false;
  List<VariantCandidate> _results = const [];
  XPlayFailure? _failure;
  final Set<String> _added = {};

  /// Runs whichever search [tab] describes.
  ///
  /// The generation counter is what stops a slow "All" sweep — eight searches
  /// wide — from landing after the user has moved on to a single tab and
  /// replacing its results with its own.
  int _generation = 0;

  Future<void> _search(_Tab tab) async {
    final generation = ++_generation;
    setState(() {
      _selected = tab;
      _searching = true;
      _results = const [];
      _failure = null;
    });

    final imports = ref.read(importServiceProvider);
    try {
      final results = switch (tab) {
        _AllTab() => await imports.findAllVariants(widget.track),
        _OneTab(variant: final variant) => [
            for (final candidate
                in await imports.findVariants(widget.track, variant))
              VariantCandidate(variant: variant, candidate: candidate),
          ],
      };
      if (!mounted || generation != _generation) return;
      setState(() {
        _results = results;
        _searching = false;
      });
    } on XPlayFailure catch (failure) {
      if (!mounted || generation != _generation) return;
      setState(() {
        _failure = failure;
        _searching = false;
      });
    }
  }

  Future<void> _add(VariantCandidate result) async {
    setState(() => _added.add(result.candidate.ref.id));
    try {
      await ref.read(importServiceProvider).addVariant(
            widget.track,
            result.candidate,
            result.variant,
            quality: ref.read(settingsProvider).downloadQuality,
          );
      if (!mounted) return;
      invalidateLibraryFrom(ref);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${result.variant.label} queued for download')),
      );
    } on XPlayFailure catch (failure) {
      if (!mounted) return;
      setState(() => _added.remove(result.candidate.ref.id));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(failure.message)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final existing = ref.watch(libraryProvider).variantsOf(widget.track.id);
    final selected = _selected;

    return SafeArea(
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.72,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.all(XSpace.lg),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Other versions',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  Text(
                    '${widget.track.artist} - ${widget.track.title}',
                    style: Theme.of(context).textTheme.bodySmall,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: XSpace.md),
                  Wrap(
                    spacing: XSpace.xs,
                    runSpacing: XSpace.xs,
                    children: [
                      ChoiceChip(
                        label: const Text('All'),
                        selected: selected is _AllTab,
                        onSelected: (_) => _search(const _AllTab()),
                      ),
                      for (final variant in TrackVariant.browsable)
                        ChoiceChip(
                          label: Text(variant.label),
                          selected:
                              selected is _OneTab && selected.variant == variant,
                          onSelected: (_) => _search(_OneTab(variant)),
                          avatar: existing.any((t) => t.variant == variant)
                              ? Icon(
                                  Icons.check,
                                  size: 13,
                                  color: context.colors.success,
                                )
                              : null,
                        ),
                    ],
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(child: _body()),
          ],
        ),
      ),
    );
  }

  Widget _body() {
    final selected = _selected;
    if (selected == null) {
      return const _Hint(
        text: 'Pick a version above, or All, and XPlay will search for it.',
      );
    }
    if (_searching) {
      return const Center(
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    final failure = _failure;
    if (failure != null) {
      return _Hint(text: '${failure.message}\n${failure.hint ?? ''}');
    }
    if (_results.isEmpty) {
      return _Hint(
        text: switch (selected) {
          _AllTab() => 'No other versions of this track were found.',
          _OneTab(variant: final variant) =>
            'No ${variant.label.toLowerCase()} version found.',
        },
      );
    }

    final sources = ref.read(sourceRegistryProvider);
    return ListView.builder(
      itemCount: _results.length,
      itemBuilder: (context, index) {
        final result = _results[index];
        final candidate = result.candidate;
        final added = _added.contains(candidate.ref.id);
        final sourceName = sources.displayNameFor(candidate.ref.provider);
        return ListTile(
          dense: true,
          // Which kind of version this is, on the tab that mixes them. On a
          // single-variant tab every row would carry the same label, which is
          // the tab's own name.
          leading: selected is _AllTab
              ? _VariantTag(variant: result.variant)
              : null,
          title: Text(
            candidate.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            '${candidate.artist} · ${Fmt.duration(candidate.duration)}'
            '${candidate.uploaderName == null ? '' : ' · ${candidate.uploaderName}'}'
            // Versions come from every enabled source now, and where one lives
            // is part of choosing it.
            '${sourceName == null ? '' : ' · $sourceName'}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: added
              ? Icon(Icons.check, size: 17, color: context.colors.success)
              : IconButton(
                  icon: const Icon(Icons.download, size: 17),
                  tooltip: 'Add to library',
                  onPressed: () => _add(result),
                ),
        );
      },
    );
  }
}

class _VariantTag extends StatelessWidget {
  const _VariantTag({required this.variant});

  final TrackVariant variant;

  @override
  Widget build(BuildContext context) => Container(
        width: 76,
        padding: const EdgeInsets.symmetric(
          horizontal: XSpace.xs,
          vertical: 2,
        ),
        decoration: BoxDecoration(
          color: context.colors.accentWash,
          borderRadius: XRadius.allSmall,
        ),
        child: Text(
          variant.label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 10.5, color: context.colors.accent),
        ),
      );
}

class _Hint extends StatelessWidget {
  const _Hint({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(XSpace.xl),
          child: Text(
            text,
            textAlign: TextAlign.center,
            style: Theme.of(context).textTheme.bodyMedium,
          ),
        ),
      );
}
