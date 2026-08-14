import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../providers.dart';
import '../../sources/track_matcher.dart';

/// Opens the "pick the recording" browser for [track].
Future<void> showSourcePicker(BuildContext context, Track track) =>
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: context.colors.surfaceRaised,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: XRadius.large),
      ),
      builder: (context) => SourcePickerSheet(track: track),
    );

/// Lets the user choose which recording a track is downloaded from.
///
/// The matcher refuses rather than guesses, which is right — a wrong match is
/// a library that quietly contains the wrong music, and it is only ever caught
/// by listening. But "XPlay could not confidently find this track" was, until
/// now, the end of the conversation, and it was being shown for tracks whose
/// correct upload is sitting at the top of the results. A studio-credited game
/// soundtrack is the standard example: nothing on YouTube or SoundCloud is
/// uploaded under "Gaijin Entertainment", so no candidate can ever be
/// confirmed by name, and every one of them is refused.
///
/// A person reading the same list picks the right one in a second. This is
/// that list.
class SourcePickerSheet extends ConsumerStatefulWidget {
  const SourcePickerSheet({required this.track, super.key});

  final Track track;

  @override
  ConsumerState<SourcePickerSheet> createState() => _SourcePickerSheetState();
}

class _SourcePickerSheetState extends ConsumerState<SourcePickerSheet> {
  bool _searching = true;
  List<RankedCandidate> _results = const [];
  XPlayFailure? _failure;

  /// The ref being queued, so the row that was tapped can say so and the rest
  /// can stop being tappable.
  SourceRef? _chosen;

  @override
  void initState() {
    super.initState();
    // Straight away rather than behind a button: reaching this sheet is
    // already the request.
    unawaited(_search());
  }

  Future<void> _search() async {
    setState(() {
      _searching = true;
      _failure = null;
    });

    try {
      final results =
          await ref.read(importServiceProvider).findSourcesFor(widget.track);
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

  Future<void> _use(RankedCandidate ranked) async {
    setState(() => _chosen = ranked.candidate.ref);
    try {
      await ref.read(downloadManagerProvider).useSource(
            widget.track,
            ranked.candidate,
            quality: ref.read(settingsProvider).downloadQuality,
          );
      if (!mounted) return;
      invalidateLibraryFrom(ref);
      Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Downloading from ${ranked.sourceName}')),
      );
    } on XPlayFailure catch (failure) {
      if (!mounted) return;
      setState(() => _chosen = null);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(failure.message)));
    }
  }

  @override
  Widget build(BuildContext context) => SafeArea(
        child: SizedBox(
          height: MediaQuery.sizeOf(context).height * 0.72,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.all(XSpace.lg),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Pick a recording',
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                          Text(
                            '${widget.track.artist} - ${widget.track.title}',
                            style: Theme.of(context).textTheme.bodySmall,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                    if (!_searching)
                      IconButton(
                        icon: const Icon(Icons.refresh, size: 18),
                        tooltip: 'Search again',
                        onPressed: _search,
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

  Widget _body() {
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
      return _Hint(text: '${failure.message}\n${failure.hint ?? ''}'.trim());
    }
    if (_results.isEmpty) {
      return const _Hint(
        text: 'No source has anything under this name.\n'
            'Try renaming the track to how the upload spells it.',
      );
    }

    return ListView.separated(
      itemCount: _results.length,
      separatorBuilder: (_, _) => const Divider(height: 1),
      itemBuilder: (context, index) => _CandidateRow(
        ranked: _results[index],
        // Nothing else is tappable once one is on its way: the sheet is about
        // to close, and a second tap would queue a second recording over the
        // first.
        busy: _chosen != null,
        chosen: _chosen == _results[index].candidate.ref,
        onUse: () => _use(_results[index]),
      ),
    );
  }
}

class _CandidateRow extends StatelessWidget {
  const _CandidateRow({
    required this.ranked,
    required this.busy,
    required this.chosen,
    required this.onUse,
  });

  final RankedCandidate ranked;
  final bool busy;
  final bool chosen;
  final VoidCallback onUse;

  @override
  Widget build(BuildContext context) {
    final candidate = ranked.candidate;
    final details = [
      ranked.sourceName,
      Fmt.duration(candidate.duration),
      if (candidate.uploaderName != null) candidate.uploaderName!,
    ].join(' · ');

    return ListTile(
      dense: true,
      enabled: !busy,
      onTap: busy ? null : onUse,
      title: Text(
        candidate.title,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Text(
        '${candidate.artist} · $details',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      // The matcher's own opinion, kept visible rather than hidden behind the
      // ordering. A "best guess" tag on the top row is what makes the list
      // scannable when three uploads have near-identical names; when nothing
      // carries it, that is itself the useful information — it says the
      // refusal was not a bug, and the choice really is the user's.
      leading: ranked.isConfident
          ? Tooltip(
              message: 'XPlay would have picked this one',
              child: Icon(
                Icons.star,
                size: 17,
                color: context.colors.success,
              ),
            )
          : const SizedBox(width: 17),
      trailing: chosen
          ? const SizedBox(
              width: 17,
              height: 17,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.download, size: 17),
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
