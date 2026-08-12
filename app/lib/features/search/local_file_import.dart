import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:xplay_core/xplay_core.dart';

import '../../core/theme.dart';
import '../../providers.dart';
import '../../sources/title_parser.dart';
import '../../ui/widgets/x_scrollbar.dart';

/// Picks audio files and imports them, letting the user correct the name and
/// artist first.
///
/// Filenames are guessed with the same parser used for video titles, so
/// `01 - Artist - Song.mp3` arrives filled in correctly and the dialog is
/// usually just a confirmation.
Future<void> showLocalFileImport(BuildContext context, WidgetRef ref) async {
  // file_picker is pinned to v10: v11 applies its own Kotlin Gradle Plugin,
  // which AGP 9 refuses to load. v10 uses this instance-based API.
  final picked = await FilePicker.platform.pickFiles(
    allowMultiple: true,
    type: FileType.custom,
    allowedExtensions: const [
      'mp3',
      'm4a',
      'aac',
      'opus',
      'ogg',
      'oga',
      'flac',
      'wav',
      'webm',
    ],
    dialogTitle: 'Choose audio files',
  );

  if (picked == null || picked.files.isEmpty) return;
  if (!context.mounted) return;

  final paths = [
    for (final file in picked.files)
      if (file.path != null) file.path!,
  ];
  if (paths.isEmpty) return;

  await showDialog<void>(
    context: context,
    builder: (context) => _LocalImportDialog(paths: paths),
  );
}

class _LocalImportDialog extends ConsumerStatefulWidget {
  const _LocalImportDialog({required this.paths});

  final List<String> paths;

  @override
  ConsumerState<_LocalImportDialog> createState() => _LocalImportDialogState();
}

class _LocalImportDialogState extends ConsumerState<_LocalImportDialog> {
  late final List<_Entry> _entries;
  bool _importing = false;
  int _done = 0;
  final List<String> _problems = [];

  @override
  void initState() {
    super.initState();
    _entries = [
      for (final path in widget.paths)
        () {
          final parsed =
              TitleParser.parse(p.basenameWithoutExtension(path));
          return _Entry(
            path: path,
            title: TextEditingController(text: parsed.title),
            artist: TextEditingController(
              text: parsed.artist == 'Unknown artist' ? '' : parsed.artist,
            ),
          );
        }(),
    ];
  }

  @override
  void dispose() {
    for (final entry in _entries) {
      entry.title.dispose();
      entry.artist.dispose();
    }
    super.dispose();
  }

  Future<void> _import() async {
    setState(() {
      _importing = true;
      _done = 0;
      _problems.clear();
    });

    final service = ref.read(importServiceProvider);

    for (final entry in _entries) {
      try {
        await service.importLocalFile(
          entry.path,
          title: entry.title.text,
          artist: entry.artist.text,
        );
      } on XPlayFailure catch (failure) {
        _problems.add('${p.basename(entry.path)}: ${failure.message}');
      }
      if (!mounted) return;
      setState(() => _done++);
    }

    if (!mounted) return;
    invalidateLibraryFrom(ref);

    if (_problems.isEmpty) {
      Navigator.pop(context);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '${_entries.length} file${_entries.length == 1 ? '' : 's'} imported',
          ),
        ),
      );
    } else {
      setState(() => _importing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(
        _entries.length == 1
            ? 'Import file'
            : 'Import ${_entries.length} files',
      ),
      content: SizedBox(
        width: 560,
        height: 420,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_importing) ...[
              LinearProgressIndicator(
                value: _entries.isEmpty ? null : _done / _entries.length,
              ),
              const SizedBox(height: XSpace.sm),
              Text(
                'Importing $_done of ${_entries.length}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: XSpace.md),
            ],
            if (_problems.isNotEmpty) ...[
              Container(
                padding: const EdgeInsets.all(XSpace.sm),
                decoration: BoxDecoration(
                  color: context.colors.surfaceRaised,
                  borderRadius: XRadius.allSmall,
                  border: Border.all(color: context.colors.error),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (final problem in _problems)
                      Text(
                        problem,
                        style: TextStyle(
                          fontSize: 12,
                          color: context.colors.error,
                        ),
                      ),
                  ],
                ),
              ),
              const SizedBox(height: XSpace.md),
            ],
            Expanded(
              child: XScrollbar(
                builder: (context, controller) => ListView.separated(
                  controller: controller,
                  primary: false,
                  itemCount: _entries.length,
                  separatorBuilder: (_, _) =>
                      const SizedBox(height: XSpace.md),
                  itemBuilder: (context, index) {
                    final entry = _entries[index];
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          p.basename(entry.path),
                          style: Theme.of(context).textTheme.labelSmall,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        const SizedBox(height: XSpace.xs),
                        Row(
                          children: [
                            Expanded(
                              child: TextField(
                                controller: entry.title,
                                enabled: !_importing,
                                decoration: const InputDecoration(
                                  labelText: 'Title',
                                ),
                              ),
                            ),
                            const SizedBox(width: XSpace.sm),
                            Expanded(
                              child: TextField(
                                controller: entry.artist,
                                enabled: !_importing,
                                decoration: const InputDecoration(
                                  labelText: 'Artist',
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _importing ? null : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _importing ? null : _import,
          child: const Text('Import'),
        ),
      ],
    );
  }
}

class _Entry {
  _Entry({required this.path, required this.title, required this.artist});

  final String path;
  final TextEditingController title;
  final TextEditingController artist;
}
