import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/formatting.dart';
import '../../core/theme.dart';
import '../../providers.dart';
import '../../sync/lan_sync.dart';
import '../../ui/widgets/lan_transfers.dart';
import '../../ui/widgets/pairing_dialogs.dart';

/// LAN sync: lists the devices on the same network, pairs with the ones the
/// user picks, and keeps their libraries in step without a server in between.
class LanSyncSection extends ConsumerStatefulWidget {
  const LanSyncSection({super.key});

  @override
  ConsumerState<LanSyncSection> createState() => _LanSyncSectionState();
}

class _LanSyncSectionState extends ConsumerState<LanSyncSection> {
  late final TextEditingController _name = TextEditingController(
    text: ref.read(settingsProvider).deviceName,
  );
  final FocusNode _nameFocus = FocusNode();
  bool _busy = false;
  String? _note;

  @override
  void initState() {
    super.initState();
    _nameFocus.addListener(() {
      if (!_nameFocus.hasFocus) _rename();
    });
  }

  @override
  void dispose() {
    _nameFocus.dispose();
    _name.dispose();
    super.dispose();
  }

  void _rename() {
    final wanted = _name.text.trim();
    final current = ref.read(settingsProvider).deviceName;
    if (wanted.isEmpty) {
      _name.text = current;
    } else if (wanted != current) {
      ref
          .read(settingsControllerProvider)
          .update((settings) => settings.copyWith(deviceName: wanted));
    }
  }

  Future<void> _unpair(LanPeerView peer) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text('Unpair ${_nameOf(peer)}?'),
        content: const Text(
          'The two libraries stop syncing. Everything already on either '
          'device stays there.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('Unpair'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await ref.read(lanSyncProvider).unpair(peer.deviceId);
  }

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
            ? 'None of your paired devices are on this network right now.'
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
    final paired = status.peers.where((peer) => peer.paired).toList();
    final nearby = status.peers.where((peer) => !peer.paired).toList();
    // The name found at startup arrives after the field was built.
    if (!_nameFocus.hasFocus && _name.text != settings.deviceName) {
      _name.text = settings.deviceName;
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Pair two devices once, and from then on they sync by themselves '
          'whenever they are on the same network: tracks, stars, playlists and '
          'the audio files. Devices you have not paired get nothing.',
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
            'Makes this device visible to other XPlay devices on the network. '
            'On Windows the first run may ask to allow XPlay through the '
            'firewall.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),

        if (settings.lanSyncEnabled) ...[
          const SizedBox(height: XSpace.xs),
          TextField(
            controller: _name,
            focusNode: _nameFocus,
            maxLength: 64,
            decoration: const InputDecoration(
              labelText: 'This device is shown as',
              counterText: '',
            ),
            onSubmitted: (_) => _rename(),
          ),
          const SizedBox(height: XSpace.md),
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
          if (paired.isNotEmpty) ...[
            const SizedBox(height: XSpace.md),
            Text('Paired devices', style: Theme.of(context).textTheme.labelLarge),
            for (final peer in paired)
              _PairedRow(
                key: ValueKey('lan-paired-${peer.deviceId}'),
                peer: peer,
                onUnpair: () => _unpair(peer),
              ),
          ],

          const SizedBox(height: XSpace.md),
          Text('Nearby devices', style: Theme.of(context).textTheme.labelLarge),
          if (nearby.isEmpty)
            Padding(
              padding: const EdgeInsets.only(top: XSpace.xs),
              child: Text(
                paired.isEmpty
                    ? 'None yet. Open XPlay on another device on the same '
                        'network and it appears here.'
                    : 'No others in sight.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            )
          else
            for (final peer in nearby)
              ListTile(
                key: ValueKey('lan-nearby-${peer.deviceId}'),
                contentPadding: EdgeInsets.zero,
                dense: true,
                leading: const Icon(Icons.devices_other, size: 20),
                title: Text(_nameOf(peer), overflow: TextOverflow.ellipsis),
                subtitle: Text(
                  'Not paired · tap to connect',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                trailing: const Icon(Icons.add_link, size: 18),
                onTap: () => showPairingDialog(
                  context,
                  deviceId: peer.deviceId,
                  deviceName: _nameOf(peer),
                ),
              ),

          const SizedBox(height: XSpace.md),
          Wrap(
            spacing: XSpace.sm,
            runSpacing: XSpace.sm,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton.icon(
                onPressed: !status.running || _busy || paired.isEmpty
                    ? null
                    : _syncNow,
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

/// A paired device: around or not, its last sync or last error, and a way out.
class _PairedRow extends StatelessWidget {
  const _PairedRow({required this.peer, required this.onUnpair, super.key});

  final LanPeerView peer;
  final VoidCallback onUnpair;

  @override
  Widget build(BuildContext context) {
    final failed = peer.online && peer.lastError.isNotEmpty;
    final synced = peer.lastSyncedAt == null
        ? 'not synced yet'
        : 'synced ${Fmt.relativeDate(peer.lastSyncedAt!)}';
    return ListTile(
      contentPadding: EdgeInsets.zero,
      dense: true,
      leading: Icon(
        failed ? Icons.error_outline : Icons.devices,
        size: 20,
        color: failed
            ? Theme.of(context).colorScheme.error
            : peer.online
                ? context.colors.success
                : context.colors.textSecondary,
      ),
      title: Text(_nameOf(peer), overflow: TextOverflow.ellipsis),
      subtitle: Text(
        failed
            ? peer.lastError
            : '${peer.online ? 'Connected' : 'Not on this network'} · $synced',
        style: Theme.of(context).textTheme.bodySmall,
      ),
      trailing: IconButton(
        tooltip: 'Unpair',
        icon: const Icon(Icons.link_off, size: 18),
        onPressed: onUnpair,
      ),
    );
  }
}

String _nameOf(LanPeerView peer) =>
    peer.deviceName.isEmpty ? peer.deviceId : peer.deviceName;
