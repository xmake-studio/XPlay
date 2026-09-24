import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme.dart';
import '../../providers.dart';

/// Which providers XPlay searches when it looks for a track.
///
/// One switch per provider, because they are good at different things and a
/// library knows which of them suits it: a phonk library wants SoundCloud and
/// Audius, a jazz one wants the Archive and not much else. What a switch turns
/// off is searching — the matcher, the search box, the versions browser and the
/// source picker. A link pasted from a provider that is off still imports, and
/// a track already matched to it still downloads.
class SourcesSection extends ConsumerWidget {
  const SourcesSection({super.key});

  /// What each provider is for, in the words a person choosing would use.
  static const Map<String, String> _blurbs = {
    'soundcloud':
        'Remixes, slowed and sped-up edits, phonk, and songs that '
        'only exist as one upload. 128 kbps MP3.',
    'bandcamp':
        "The artist's or label's own release, under its real title. "
        'Strong for independent, electronic and metal. 128 kbps MP3.',
    'audius':
        'An open music service with a big catalogue of electronic and '
        'hip-hop uploads, edits and remixes. MP3, often 320 kbps.',
    'archive':
        'Live concerts, netlabels, old records and radio, often in '
        'FLAC. Slow to search and rarely has current music, so off by default.',
  };

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final settings = ref.watch(settingsProvider);
    final controller = ref.watch(settingsControllerProvider);
    final registry = ref.watch(sourceRegistryProvider);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Where to look for music',
          style: Theme.of(context).textTheme.labelLarge,
        ),
        const SizedBox(height: 2),
        Text(
          '${registry.audio.displayName} is always searched first. The '
          'sources below are asked at the same time, and used when '
          '${registry.audio.displayName} has no good match or is refusing '
          'requests. Links from any of them always import, switched on or not.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: XSpace.sm),
        for (final source in registry.fallbacks)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: !settings.disabledSources.contains(source.key),
            onChanged: (enabled) {
              registry.setSearchable(source.key, enabled: enabled);
              controller.update(
                (current) => current.copyWith(
                  disabledSources: enabled
                      ? ({...current.disabledSources}..remove(source.key))
                      : {...current.disabledSources, source.key},
                ),
              );
            },
            title: Text(source.displayName),
            subtitle: _blurbs[source.key] == null
                ? null
                : Text(
                    _blurbs[source.key]!,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
          ),
        const SizedBox(height: XSpace.xs),
        Text(
          'Deezer playlist, album and artist links import too. Like Spotify, '
          'Deezer supplies the track list and each song is found on the '
          'sources above when it downloads.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}
