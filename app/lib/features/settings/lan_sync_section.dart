import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../providers.dart';
import '../../sync/lan_sync.dart';
import '../../ui/widgets/lan_transfers.dart';

/// Automatic LAN sync: finds other XPlay instances on the same network and
/// keeps the libraries in step without a server in between.
class LanSyncSection extends ConsumerStatefulWidget {
  const LanSyncSection({super.key});

  @override
  ConsumerState<LanSyncSection> createState() => _LanSyncSectionState();
}

class _LanSyncSectionState extends ConsumerState<LanSyncSection> {
  bool _busy = false;
  String? _note;

  Future<void> _syncNow() async {
    setState(() {
      _busy = true;
      _note = null;
    });
    try {
      final results = await ref.read(lanSyncProvider).syncAllPeers();
      if (mounted) invalidateLibraryFrom(ref);
      if (!mounted) return;
      final ok = results.where((result) => result.ok).length;
      final failed = results.length - ok;
      setState(() {
        _note = results.isEmpty
            ? 'No other XPlay instances found on the network.'
            : 'Synced with $ok device${ok == 1 ? '' : 's'}'
                '${failed == 0 ? '' : ' · $failed failed'}';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final lanSync = ref.watch(lanSyncProvider);
    final status = lanSync.status;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Finds other XPlay instances on the same network and keeps the '
          'libraries in step automatically. Track details, stars and playlists '
          'are synced; audio files travel too, but only between devices that '
          'already hold them.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: XSpace.sm),

        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          value: settings.lanSyncEnabled,
          onChanged: (value) => ref
              .read(settingsControllerProvider)
              .update((current) => current.copyWith(lanSyncEnabled: value)),
          title: Text(
            'Sync over the local network',
            style: Theme.of(context).textTheme.labelLarge,
          ),
          subtitle: Text(
            'Only devices on your own network are accepted. On Windows the '
            'first run may ask to allow XPlay through the firewall.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),

        if (settings.lanSyncEnabled) ...[
          const SizedBox(height: XSpace.xs),
          Row(
            children: [
              Icon(
                status.running ? Icons.wifi : Icons.wifi_off,
                size: 17,
                color: status.running
                    ? context.colors.success
                    : Theme.of(context).colorScheme.error,
              ),
              const SizedBox(width: XSpace.sm),
              Expanded(
                child: Text(
                  status.running
                      ? status.degraded
                          ? 'Announcing on the network · port ${status.port}'
                          : 'Listening on port ${status.port}'
                      : 'Not listening',
                  style: Theme.of(context).textTheme.labelLarge,
                ),
              ),
              if (status.syncing)
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
            ],
          ),

          const LanTransfers(),
          if (status.peers.isNotEmpty) ...[
            const SizedBox(height: XSpace.sm),
            for (final peer in status.peers) _PeerRow(peer: peer),
          ] else ...[
            const SizedBox(height: XSpace.xs),
            Text(
              'No other instances seen yet. They appear here once an XPlay '
              'window is open on another device.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],

          const SizedBox(height: XSpace.md),
          Row(
            children: [
              FilledButton.icon(
                onPressed: !status.running || _busy ? null : _syncNow,
                icon: const Icon(Icons.sync, size: 17),
                label: const Text('Sync now'),
              ),
            ],
          ),
        ],

        if (_note != null) ...[
          const SizedBox(height: XSpace.sm),
          Text(_note!, style: Theme.of(context).textTheme.bodySmall),
        ],
      ],
    );
  }
}

/// One discovered peer, with its last successful sync or its last error.
class _PeerRow extends StatelessWidget {
  const _PeerRow({required this.peer});

  final LanPeerView peer;

  @override
  Widget build(BuildContext context) {
    final name = peer.deviceName.isEmpty ? peer.deviceId : peer.deviceName;
    final detail = peer.lastError.isNotEmpty
        ? peer.lastError
        : peer.lastSyncedAt == null
            ? 'Seen, not synced yet'
            : 'Last synced ${Fmt.relativeDate(peer.lastSyncedAt!)}';

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          Icon(
            peer.lastError.isNotEmpty
                ? Icons.error_outline
                : Icons.devices,
            size: 15,
            color: peer.lastError.isNotEmpty
                ? Theme.of(context).colorScheme.error
                : context.colors.success,
          ),
          const SizedBox(width: XSpace.sm),
          Expanded(
            child: Text(
              '$name · $detail',
              style: Theme.of(context).textTheme.bodySmall,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}