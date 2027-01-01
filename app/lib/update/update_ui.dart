import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/formatting.dart';
import '../core/theme.dart';
import '../providers.dart';
import 'app_updater.dart';

/// Installs the update that is waiting, closing XPlay to do it.
Future<void> restartToUpdate(WidgetRef ref) async {
  // Settings are saved a moment after they change, and there is no such moment.
  ref.read(settingsControllerProvider).flush();
  if (await ref.read(appUpdaterProvider).install()) exit(0);
}

/// A line at the foot of the sidebar while an update is waiting. Nothing else
/// about updating interrupts anyone: it installs itself at the next start.
class UpdateNotice extends ConsumerWidget {
  const UpdateNotice({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final updater = ref.watch(appUpdaterProvider);
    if (updater.stage != UpdateStage.ready) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.all(XSpace.sm),
      child: Material(
        color: context.colors.accentWash,
        borderRadius: XRadius.allMedium,
        child: Padding(
          padding: const EdgeInsets.all(XSpace.sm),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'XPlay ${updater.newVersion} is ready',
                style: Theme.of(context).textTheme.labelLarge,
              ),
              Text(
                'Installs the next time you open XPlay.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: XSpace.xs),
              OutlinedButton(
                onPressed: () => unawaited(restartToUpdate(ref)),
                child: const Text('Restart now'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Updates in the settings: the version, what the updater is doing, and the
/// switch for doing it unasked.
class UpdatesSection extends ConsumerWidget {
  const UpdatesSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final updater = ref.watch(appUpdaterProvider);
    final automatic = ref.watch(settingsProvider.select((s) => s.autoUpdate));
    final small = Theme.of(context).textTheme.bodySmall;
    final version = updater.currentVersion;
    final available = updater.stage != UpdateStage.unavailable;
    final busy = updater.stage == UpdateStage.checking ||
        updater.stage == UpdateStage.downloading;
    final checked = updater.checkedAt;

    final status = switch (updater.stage) {
      UpdateStage.unavailable => 'This copy does not update itself. New '
          'versions are at ${AppUpdater.releasesPage}',
      UpdateStage.checking => 'Checking…',
      UpdateStage.downloading => 'Downloading XPlay ${updater.newVersion} · '
          '${Fmt.percent(updater.progress)}',
      UpdateStage.ready => 'XPlay ${updater.newVersion} is ready. It installs '
          'the next time you open XPlay, or now.',
      UpdateStage.failed => '${updater.error} New versions are at '
          '${AppUpdater.releasesPage}',
      UpdateStage.idle => checked == null
          ? 'Not checked yet.'
          : 'Up to date · checked ${Fmt.relativeDate(checked)}',
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          version.isEmpty ? 'XPlay' : 'XPlay $version',
          style: Theme.of(context).textTheme.labelLarge,
        ),
        const SizedBox(height: 2),
        SelectableText(
          status,
          style: updater.stage == UpdateStage.failed
              ? small?.copyWith(color: context.colors.error)
              : small,
        ),
        if (updater.stage == UpdateStage.downloading) ...[
          const SizedBox(height: XSpace.sm),
          LinearProgressIndicator(value: updater.progress),
        ],
        if (available) ...[
          const SizedBox(height: XSpace.md),
          Align(
            alignment: Alignment.centerLeft,
            child: updater.stage == UpdateStage.ready
                ? FilledButton(
                    onPressed: () => unawaited(restartToUpdate(ref)),
                    child: const Text('Restart and update'),
                  )
                : OutlinedButton(
                    onPressed: busy ? null : () => unawaited(updater.check()),
                    child: const Text('Check for updates'),
                  ),
          ),
          const Divider(height: XSpace.xl),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: automatic,
            onChanged: (value) {
              ref.read(settingsControllerProvider).update(
                    (current) => current.copyWith(autoUpdate: value),
                  );
              if (value) {
                updater.schedule(first: const Duration(seconds: 1));
              } else {
                updater.unschedule();
              }
            },
            title: const Text('Update automatically'),
            subtitle: Text(
              'Asks GitHub for a new version every few hours and downloads it. '
              'Nothing about you or your library is sent. The browser '
              'extension is updated along with XPlay.',
              style: small,
            ),
          ),
        ],
      ],
    );
  }
}
