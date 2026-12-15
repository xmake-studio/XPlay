import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../providers.dart';
import '../../sync/lan_sync.dart';

class LanTransfers extends ConsumerWidget {
  const LanTransfers({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(lanSyncProvider).status;
    if (status.batches.isEmpty) return const SizedBox.shrink();
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 160),
      child: ListView(
        primary: false,
        shrinkWrap: true,
        children: [
          for (final entry in status.batches.entries)
            _BatchRow(batch: entry.value, sending: entry.key != 'Receiving'),
        ],
      ),
    );
  }
}

class _BatchRow extends StatelessWidget {
  const _BatchRow({required this.batch, required this.sending});

  final LanBatch batch;
  final bool sending;

  @override
  Widget build(BuildContext context) {
    final progress = (batch.done + batch.fraction) / batch.count;
    final speed = batch.bytes * 1000 ~/ (batch.elapsedMs + 1);
    final eta = progress == 0 || batch.elapsedMs == 0
        ? '—'
        : Fmt.duration(
            Duration(
              seconds: (batch.elapsedMs * (1 - progress) / progress / 1000)
                  .ceil(),
            ),
          );
    return Padding(
      padding: const EdgeInsets.only(top: XSpace.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'LAN ${sending ? "↑ Sending" : "↓ Receiving"} · '
            '${batch.done} / ${batch.count} files'
            '${batch.failed == 0 ? "" : " · ${batch.failed} unavailable"}',
          ),
          LinearProgressIndicator(value: progress),
          Text(
            '${(100 * progress).floor()}% · ${Fmt.bytes(batch.bytes)} · '
            '${Fmt.bytes(speed)}/s · ETA $eta',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}
