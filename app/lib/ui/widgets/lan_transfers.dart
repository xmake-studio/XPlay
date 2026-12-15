import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../providers.dart';

class LanTransfers extends ConsumerWidget {
  const LanTransfers({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(lanSyncProvider).status;
    if (status.transfers.isEmpty) return const SizedBox.shrink();
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 160),
      child: ListView(
        primary: false,
        shrinkWrap: true,
        children: [
          for (final transfer in status.transfers) ...[
            const SizedBox(height: XSpace.sm),
            Text(
              '${transfer.sending ? "LAN ↑ Sending" : "LAN ↓ Receiving"} · ${transfer.title}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            LinearProgressIndicator(value: transfer.bytes / transfer.total),
            Text(
              '${transfer.bytes * 100 ~/ transfer.total}% · '
              '${Fmt.bytes(transfer.speed)}/s · '
              'ETA ${transfer.speed == 0 ? "—" : Fmt.duration(Duration(seconds: ((transfer.total - transfer.bytes) / transfer.speed).ceil()))}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ],
      ),
    );
  }
}
