import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme.dart';
import '../../providers.dart';
import '../../sources/ytdlp_source.dart';

/// Which catalogues XPlay looks in, and how to add the one that is not built
/// in.
///
/// Worth a section of its own rather than a line under YouTube, because the
/// list is the answer to the question people actually arrive with: a track did
/// not download, and nothing anywhere said where XPlay even looked. The
/// section names every source in the order they are asked, so "not found"
/// stops being a verdict from nowhere.
class SourcesSection extends ConsumerStatefulWidget {
  const SourcesSection({super.key});

  @override
  ConsumerState<SourcesSection> createState() => _SourcesSectionState();
}

class _SourcesSectionState extends ConsumerState<SourcesSection> {
  /// True while a newly chosen yt-dlp is being run to see whether it works.
  bool _busy = false;

  Future<void> _choose() async {
    final picked = await FilePicker.platform.pickFiles(
      dialogTitle: 'Choose the yt-dlp executable',
      type: FileType.any,
    );
    final files = picked?.files ?? const [];
    final path = files.isEmpty ? null : files.first.path;
    if (path == null) return;
    await _apply(path);
  }

  Future<void> _apply(String? path) async {
    ref.read(settingsControllerProvider)
      ..update((current) => current.copyWith(ytDlpPath: path))
      // Flushed rather than debounced, like the cookies path: this decides
      // whether a whole source exists, and a save lost to a crash would look
      // like the source itself failing.
      ..flush();

    setState(() => _busy = true);
    // Into the live registry, so the next download uses it rather than the
    // next launch.
    // The path is handed over rather than read back out of the registry: this
    // object was built with whatever the setting said at startup, and it is
    // not rebuilt when that setting changes.
    await ref.read(sourceRegistryProvider).discoverYtDlp(
          path: path,
          force: true,
        );
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final sources = ref.watch(sourceRegistryProvider);
    final registered = sources.audioSources;
    final hasYtDlp = registered.any((source) => source is YtDlpSource);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Where XPlay looks for audio',
          style: Theme.of(context).textTheme.labelLarge,
        ),
        const SizedBox(height: 2),
        Text(
          'Asked in this order, and all at once — the first one good enough '
          'wins, so a source that is refusing costs the others nothing. When '
          'a track cannot be downloaded, the queue records what each of them '
          'said and shows it on the failed row.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: XSpace.md),
        for (final (index, source) in registered.indexed)
          Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: Row(
              children: [
                Text(
                  '${index + 1}.',
                  style: TextStyle(
                    fontSize: 12,
                    color: context.colors.textTertiary,
                  ),
                ),
                const SizedBox(width: XSpace.sm),
                Text(
                  source.displayName,
                  style: Theme.of(context).textTheme.bodyMedium,
                ),
              ],
            ),
          ),

        const Divider(height: XSpace.xl),

        // ---- yt-dlp ---------------------------------------------------------
        Text('yt-dlp', style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 2),
        Text(
          'A separate program that reads about eighteen hundred sites, kept '
          'up to date by its own project rather than by XPlay. Install it and '
          'a second route to YouTube joins the end of the list above, so an '
          'extractor breaking is fixed by updating yt-dlp instead of by '
          'waiting for a release of XPlay.\n\n'
          'It does not get past a blocked connection. When YouTube has '
          'decided about your address, yt-dlp reads the page and the format '
          'list perfectly well and is then refused the audio itself — the '
          'same wall, measured. A proxy under Settings > YouTube is what '
          'moves that one.\n\n'
          'Not bundled on purpose: its whole value is being newer than '
          'whatever shipped, and a copy frozen inside a release would be the '
          'one thing it must never be.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: XSpace.md),

        if (!YtDlpBinary.supported)
          _Note(
            icon: Icons.phone_android,
            text: 'Not available on this platform — yt-dlp is a desktop '
                'program. The other sources work as they always did.',
          )
        else ...[
          Row(
            children: [
              Icon(
                hasYtDlp ? Icons.check_circle_outline : Icons.help_outline,
                size: 16,
                color: hasYtDlp
                    ? context.colors.success
                    : context.colors.textTertiary,
              ),
              const SizedBox(width: XSpace.sm),
              Expanded(
                child: Text(
                  hasYtDlp
                      ? 'Found and in use'
                      : 'Not found — put yt-dlp on your PATH, beside XPlay, '
                          'or point at it here.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
              if (_busy)
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else ...[
                TextButton(
                  onPressed: _choose,
                  child: const Text('Choose...'),
                ),
                // Re-runs the search without a configured path, which is also
                // how somebody who has just installed it picks it up without
                // restarting.
                TextButton(
                  onPressed: () => _apply(null),
                  child: const Text('Look again'),
                ),
              ],
            ],
          ),
          if (settings.ytDlpPath != null) ...[
            const SizedBox(height: 4),
            Text(
              settings.ytDlpPath!,
              style: TextStyle(
                fontSize: 11.5,
                color: context.colors.textTertiary,
              ),
            ),
          ],
        ],
      ],
    );
  }
}

/// A quiet line of explanation with an icon.
class _Note extends StatelessWidget {
  const _Note({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) => Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 15, color: context.colors.textTertiary),
          const SizedBox(width: XSpace.sm),
          Expanded(
            child: Text(text, style: Theme.of(context).textTheme.bodySmall),
          ),
        ],
      );
}
