import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../providers.dart';

/// Asks which playlist [trackIds] should go into, and puts them there.
///
/// Shared by the track menu, the library's selection toolbar and the playlist
/// screen, so "add to playlist" behaves identically wherever it is reached
/// from and one track is just the degenerate case of several.
Future<void> showAddToPlaylistSheet(
  BuildContext context,
  WidgetRef ref,
  List<String> trackIds, {
  String? excludePlaylistId,
}) async {
  if (trackIds.isEmpty) return;

  await showModalBottomSheet<void>(
    context: context,
    backgroundColor: context.colors.surfaceRaised,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: XRadius.large),
    ),
    builder: (sheetContext) => _AddToPlaylistSheet(
      trackIds: trackIds,
      excludePlaylistId: excludePlaylistId,
    ),
  );
}

class _AddToPlaylistSheet extends ConsumerWidget {
  const _AddToPlaylistSheet({
    required this.trackIds,
    this.excludePlaylistId,
  });

  final List<String> trackIds;
  final String? excludePlaylistId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final playlists = [
      for (final playlist in ref.watch(playlistsProvider))
        // Liked Songs is never a destination: the only way into it is the heart,
        // and an entry here would be a promise this sheet cannot keep.
        if (playlist.id != excludePlaylistId && !playlist.isLiked) playlist,
    ];

    return SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.all(XSpace.lg),
            child: Text(
              trackIds.length == 1
                  ? 'Add to a playlist'
                  : 'Add ${Fmt.count(trackIds.length, 'track')} to a playlist',
              style: Theme.of(context).textTheme.titleSmall,
            ),
          ),
          const Divider(height: 1),
          ListTile(
            leading: const Icon(Icons.add),
            title: const Text('New playlist'),
            onTap: () async {
              final name = await promptForPlaylistName(context);
              if (name == null || !context.mounted) return;
              final created =
                  ref.read(libraryProvider).createPlaylist(name: name);
              final added = ref
                  .read(libraryProvider)
                  .addToPlaylist(created.id, trackIds);
              invalidateLibraryFrom(ref);
              Navigator.pop(context);
              _report(context, created.name, added, trackIds.length);
            },
          ),
          if (playlists.isNotEmpty) const Divider(height: 1),
          Flexible(
            child: ListView(
              shrinkWrap: true,
              primary: false,
              children: [
                for (final playlist in playlists)
                  ListTile(
                    leading: const Icon(Icons.queue_music),
                    title: Text(playlist.name),
                    subtitle: Text(Fmt.count(playlist.length, 'track')),
                    onTap: () {
                      final added = ref
                          .read(libraryProvider)
                          .addToPlaylist(playlist.id, trackIds);
                      invalidateLibraryFrom(ref);
                      Navigator.pop(context);
                      _report(context, playlist.name, added, trackIds.length);
                    },
                  ),
              ],
            ),
          ),
          const SizedBox(height: XSpace.sm),
        ],
      ),
    );
  }

  /// Says what actually happened rather than what was asked for: a bulk add
  /// where half the tracks were already in the playlist is the normal case,
  /// not an error, but it should not be reported as a full success.
  static void _report(
    BuildContext context,
    String playlist,
    int added,
    int asked,
  ) {
    if (!context.mounted) return;
    final skipped = asked - added;
    final message = added == 0
        ? 'Already in "$playlist"'
        : skipped == 0
            ? 'Added ${Fmt.count(added, 'track')} to "$playlist"'
            : 'Added $added to "$playlist" · '
                '$skipped already there';
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));
  }
}

/// Asks for a playlist name. Returns null if the user backed out.
Future<String?> promptForPlaylistName(
  BuildContext context, {
  String initial = '',
  String title = 'New playlist',
  String action = 'Create',
}) =>
    showDialog<String>(
      context: context,
      builder: (dialogContext) => _NameDialog(
        initial: initial,
        title: title,
        action: action,
      ),
    );

/// The name prompt, as a widget so its controller has a lifetime.
///
/// Disposing the controller when the dialog's *future* completes is a turn too
/// early: the route is still on screen unwinding, and the next frame rebuilds
/// a [TextField] around a controller that has already gone.
class _NameDialog extends StatefulWidget {
  const _NameDialog({
    required this.initial,
    required this.title,
    required this.action,
  });

  final String initial;
  final String title;
  final String action;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final TextEditingController _controller =
      TextEditingController(text: widget.initial);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final value = _controller.text.trim();
    Navigator.pop(context, value.isEmpty ? null : value);
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(widget.title),
        content: TextField(
          controller: _controller,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'Name'),
          onSubmitted: (_) => _submit(),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: _submit,
            child: Text(widget.action),
          ),
        ],
      );
}
