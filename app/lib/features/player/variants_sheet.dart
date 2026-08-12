import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../providers.dart';
import '../../sources/source_models.dart';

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
class VariantsSheet extends ConsumerStatefulWidget {
  const VariantsSheet({required this.track, super.key});

  final Track track;

  @override
  ConsumerState<VariantsSheet> createState() => _VariantsSheetState();
}

class _VariantsSheetState extends ConsumerState<VariantsSheet> {
  TrackVariant? _selected;
  bool _searching = false;
  List<SourceTrack> _results = const [];
  XPlayFailure? _failure;
  final Set<String> _added = {};

  Future<void> _search(TrackVariant variant) async {
    setState(() {
      _selected = variant;
      _searching = true;
      _results = const [];
      _failure = null;
    });

    try {
      final results = await ref
          .read(importServiceProvider)
          .findVariants(widget.track, variant);
      if (!mounted) return;
      setState(() {
        _results = results;
        _searching = false;
      });
    } on XPlayFailure catch (failure) {
      if (!mounted) return;
      setState(() {
        _failure = failure;
        _searching = false;
      });
    }
  }

  Future<void> _add(SourceTrack candidate) async {
    final variant = _selected;
    if (variant == null) return;

    setState(() => _added.add(candidate.ref.id));
    try {
      await ref.read(importServiceProvider).addVariant(
            widget.track,
            candidate,
            variant,
            quality: ref.read(settingsProvider).downloadQuality,
          );
      if (!mounted) return;
      invalidateLibraryFrom(ref);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${variant.label} queued for download')),
      );
    } on XPlayFailure catch (failure) {
      if (!mounted) return;
      setState(() => _added.remove(candidate.ref.id));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(failure.message)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final existing = ref.watch(libraryProvider).variantsOf(widget.track.id);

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
                      for (final variant in TrackVariant.browsable)
                        ChoiceChip(
                          label: Text(variant.label),
                          selected: _selected == variant,
                          onSelected: (_) => _search(variant),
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
    if (_selected == null) {
      return const _Hint(
        text: 'Pick a version above and XPlay will search for it.',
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
        text: 'No ${_selected!.label.toLowerCase()} version found.',
      );
    }

    return ListView.builder(
      itemCount: _results.length,
      itemBuilder: (context, index) {
        final result = _results[index];
        final added = _added.contains(result.ref.id);
        return ListTile(
          dense: true,
          title: Text(
            result.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text(
            '${result.artist} · ${Fmt.duration(result.duration)}'
            '${result.uploaderName == null ? '' : ' · ${result.uploaderName}'}',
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
