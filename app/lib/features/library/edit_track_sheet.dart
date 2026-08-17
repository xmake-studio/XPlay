import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/theme.dart';
import '../../providers.dart';

/// Opens the editor for a track's own details.
///
/// The one thing the library could not do to a track it holds: correct it. A
/// title carried over from a video upload — `Never Gonna Give You Up [4K
/// Remaster]`, an artist that is really a channel name — was permanent, and it
/// is not a cosmetic problem: the title and the artist are what the cover-art
/// lookup, the lyrics lookup and the source matcher all search on, so a wrong
/// one keeps being wrong in four places at once.
Future<void> showEditTrackSheet(
  BuildContext context,
  WidgetRef ref,
  Track track,
) =>
    showDialog<void>(
      context: context,
      builder: (context) => EditTrackDialog(track: track),
    );

class EditTrackDialog extends ConsumerStatefulWidget {
  const EditTrackDialog({required this.track, super.key});

  final Track track;

  @override
  ConsumerState<EditTrackDialog> createState() => _EditTrackDialogState();
}

class _EditTrackDialogState extends ConsumerState<EditTrackDialog> {
  late final TextEditingController _title =
      TextEditingController(text: widget.track.title);
  late final TextEditingController _artist =
      TextEditingController(text: widget.track.artist);
  late final TextEditingController _featuring = TextEditingController(
    text: widget.track.additionalArtists.join(', '),
  );
  late final TextEditingController _album =
      TextEditingController(text: widget.track.album ?? '');

  /// Whether saving should also throw away the cover and lyrics found under
  /// the old name, so they are looked up again under the new one.
  bool _refetch = false;

  @override
  void dispose() {
    _title.dispose();
    _artist.dispose();
    _featuring.dispose();
    _album.dispose();
    super.dispose();
  }

  bool get _nameChanged =>
      _title.text.trim() != widget.track.title ||
      _artist.text.trim() != widget.track.artist;

  Future<void> _save() async {
    final title = _title.text.trim();
    final artist = _artist.text.trim();
    if (title.isEmpty || artist.isEmpty) return;

    final album = _album.text.trim();
    final library = ref.read(libraryProvider);
    final wasRenamed = _nameChanged;

    library.save(
      widget.track.copyWith(
        title: title,
        artist: artist,
        additionalArtists: [
          for (final name in _featuring.text.split(','))
            if (name.trim().isNotEmpty) name.trim(),
        ],
        album: album.isEmpty ? null : album,
      ),
    );

    // Deliberately after the save, so the fresh lookup that follows searches on
    // the corrected name rather than the one being replaced.
    if (wasRenamed && _refetch) {
      await library.clearArtworkAndLyrics(widget.track.id);
      final updated = library.track(widget.track.id);
      if (updated != null) {
        unawaitedEnrich(ref, updated);
      }
    }

    if (!mounted) return;
    invalidateLibraryFrom(ref);
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        backgroundColor: context.colors.surfaceRaised,
        title: const Text('Edit details'),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _Field(
                  controller: _title,
                  label: 'Title',
                  autofocus: true,
                  onChanged: (_) => setState(() {}),
                ),
                const SizedBox(height: XSpace.md),
                _Field(
                  controller: _artist,
                  label: 'Artist',
                  onChanged: (_) => setState(() {}),
                ),
                const SizedBox(height: XSpace.md),
                _Field(
                  controller: _featuring,
                  label: 'Featuring',
                  hint: 'Separated by commas',
                ),
                const SizedBox(height: XSpace.md),
                _Field(controller: _album, label: 'Album'),
                if (_nameChanged) ...[
                  const SizedBox(height: XSpace.sm),
                  CheckboxListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    value: _refetch,
                    onChanged: (value) =>
                        setState(() => _refetch = value ?? false),
                    title: const Text('Look up artwork and lyrics again'),
                    subtitle: Text(
                      'The ones it has were found under the old name.',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: _title.text.trim().isEmpty || _artist.text.trim().isEmpty
                ? null
                : _save,
            child: const Text('Save'),
          ),
        ],
      );
}

/// Kicks off a fresh artwork and lyrics lookup without waiting for it.
void unawaitedEnrich(WidgetRef ref, Track track) {
  ref.read(downloadManagerProvider).enrich(track, force: true).then(
        (_) => null,
        onError: (Object _) => null,
      );
}

class _Field extends StatelessWidget {
  const _Field({
    required this.controller,
    required this.label,
    this.hint,
    this.autofocus = false,
    this.onChanged,
  });

  final TextEditingController controller;
  final String label;
  final String? hint;
  final bool autofocus;
  final ValueChanged<String>? onChanged;

  @override
  Widget build(BuildContext context) => TextField(
        controller: controller,
        autofocus: autofocus,
        onChanged: onChanged,
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          isDense: true,
          border: const OutlineInputBorder(),
        ),
      );
}
