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
          // Wider and taller than a default sheet, because what is in it is a
          // table with five columns and every one of them is worth reading.
          height: MediaQuery.sizeOf(context).height * 0.84,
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

    // How long the track is *supposed* to be, so each row can say how far off
    // it is. Zero for a Spotify export entry, which carries no length — then
    // the column simply shows the candidate's own duration and nothing to
    // compare it against.
    final wanted = widget.track.duration;

    return Column(
      children: [
        const _HeaderRow(),
        const Divider(height: 1),
        Expanded(
          child: ListView.separated(
            itemCount: _results.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, index) => _CandidateRow(
              ranked: _results[index],
              wantedDuration: wanted,
              // Nothing else is tappable once one is on its way: the sheet is
              // about to close, and a second tap would queue a second
              // recording over the first.
              busy: _chosen != null,
              chosen: _chosen == _results[index].candidate.ref,
              onUse: () => _use(_results[index]),
            ),
          ),
        ),
      ],
    );
  }
}

/// Column widths, shared by the header and every row so they line up.
///
/// The title is what is left over; everything else is fixed, because a column
/// that changes width per row is not a column. The artist and the uploader are
/// separate: on YouTube they are routinely different things — "Hoobastank" and
/// "HoobastankVEVO", or an artist name and a fan channel — and which one you
/// are looking at is most of what tells two candidates apart.
abstract final class _Columns {
  static const double mark = 28;
  static const double artist = 150;
  static const double source = 76;
  static const double length = 92;
  static const double uploader = 130;
  static const double action = 44;

  /// Below this the fixed columns leave nothing for the title, so the table
  /// collapses to two stacked lines per row.
  static const double minimumTableWidth = 620;
}

class _HeaderRow extends StatelessWidget {
  const _HeaderRow();

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.sizeOf(context).width < _Columns.minimumTableWidth) {
      return const SizedBox.shrink();
    }

    final style = TextStyle(
      fontSize: 10.5,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.4,
      color: context.colors.textTertiary,
    );

    return Padding(
      padding: const EdgeInsets.fromLTRB(
        XSpace.lg,
        XSpace.xs,
        XSpace.lg,
        XSpace.xs,
      ),
      child: Row(
        children: [
          const SizedBox(width: _Columns.mark),
          Expanded(child: Text('TITLE', style: style)),
          SizedBox(width: _Columns.artist, child: Text('ARTIST', style: style)),
          SizedBox(width: _Columns.source, child: Text('SOURCE', style: style)),
          SizedBox(width: _Columns.length, child: Text('LENGTH', style: style)),
          SizedBox(
            width: _Columns.uploader,
            child: Text('UPLOADED BY', style: style),
          ),
          const SizedBox(width: _Columns.action),
        ],
      ),
    );
  }
}

class _CandidateRow extends StatelessWidget {
  const _CandidateRow({
    required this.ranked,
    required this.wantedDuration,
    required this.busy,
    required this.chosen,
    required this.onUse,
  });

  final RankedCandidate ranked;
  final Duration wantedDuration;
  final bool busy;
  final bool chosen;
  final VoidCallback onUse;

  @override
  Widget build(BuildContext context) {
    final wide =
        MediaQuery.sizeOf(context).width >= _Columns.minimumTableWidth;

    return InkWell(
      onTap: busy ? null : onUse,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: XSpace.lg,
          vertical: XSpace.sm,
        ),
        child: wide ? _table(context) : _stacked(context),
      ),
    );
  }

  Widget _table(BuildContext context) => Row(
        children: [
          SizedBox(width: _Columns.mark, child: _mark(context)),
          Expanded(child: _cell(context, ranked.candidate.title, primary: true)),
          SizedBox(
            width: _Columns.artist,
            child: _cell(context, ranked.candidate.artist),
          ),
          SizedBox(
            width: _Columns.source,
            child: _cell(context, ranked.sourceName),
          ),
          SizedBox(width: _Columns.length, child: _length(context)),
          SizedBox(
            width: _Columns.uploader,
            child: _cell(context, ranked.candidate.uploaderName ?? '—'),
          ),
          SizedBox(width: _Columns.action, child: _action(context)),
        ],
      );

  /// The narrow fallback: the same fields, two lines, nothing dropped.
  Widget _stacked(BuildContext context) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(width: _Columns.mark, child: _mark(context)),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                _cell(context, ranked.candidate.title, primary: true),
                Row(
                  children: [
                    Flexible(child: _cell(context, ranked.candidate.artist)),
                    const SizedBox(width: XSpace.sm),
                    _length(context),
                  ],
                ),
                _cell(
                  context,
                  '${ranked.sourceName}'
                  '${ranked.candidate.uploaderName == null ? '' : ' · ${ranked.candidate.uploaderName}'}',
                ),
              ],
            ),
          ),
          SizedBox(width: _Columns.action, child: _action(context)),
        ],
      );

  /// The matcher's own opinion, kept visible rather than hidden behind the
  /// ordering. A "best guess" tag on the top row is what makes the list
  /// scannable when three uploads have near-identical names; when nothing
  /// carries it, that is itself the useful information — it says the refusal
  /// was not a bug, and the choice really is the user's.
  Widget _mark(BuildContext context) => ranked.isConfident
      ? Tooltip(
          message: 'XPlay would have picked this one',
          child: Icon(Icons.star, size: 17, color: context.colors.success),
        )
      : const SizedBox(width: 17);

  /// The candidate's length, and how far it is from the length we wanted.
  ///
  /// The single most useful number in the table and the one that was hardest
  /// to use before: "3:47" tells you nothing on its own, and "+1:12" tells you
  /// at a glance that this row is the extended edit.
  Widget _length(BuildContext context) {
    final candidate = ranked.candidate.duration;
    final text = Fmt.duration(candidate);
    if (wantedDuration <= Duration.zero || candidate <= Duration.zero) {
      return _cell(context, text);
    }

    final delta = candidate - wantedDuration;
    final off = delta.abs();
    // Under three seconds is the same recording as far as anyone can tell, and
    // decorating every row with "+0:01" would only add noise.
    if (off < const Duration(seconds: 3)) return _cell(context, text);

    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(child: _cell(context, text)),
        const SizedBox(width: XSpace.xs),
        Text(
          '${delta.isNegative ? '−' : '+'}${Fmt.duration(off)}',
          maxLines: 1,
          style: TextStyle(
            fontSize: 11,
            color: off > const Duration(seconds: 30)
                ? context.colors.error
                : context.colors.textTertiary,
          ),
        ),
      ],
    );
  }

  Widget _action(BuildContext context) => chosen
      ? const SizedBox(
          width: 17,
          height: 17,
          child: CircularProgressIndicator(strokeWidth: 2),
        )
      : Icon(
          Icons.download,
          size: 17,
          color: busy ? context.colors.textTertiary : context.colors.accent,
        );

  Widget _cell(BuildContext context, String text, {bool primary = false}) =>
      Padding(
        padding: const EdgeInsets.only(right: XSpace.sm),
        child: Text(
          text,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: primary ? 13 : 12,
            fontWeight: primary ? FontWeight.w500 : FontWeight.w400,
            color: primary
                ? context.colors.textPrimary
                : context.colors.textSecondary,
          ),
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
