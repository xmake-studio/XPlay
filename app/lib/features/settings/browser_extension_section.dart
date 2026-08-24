import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ids.dart';
import '../../core/theme.dart';
import '../../providers.dart';

/// Pairing and status for the browser extension.
///
/// The whole feature is one socket and one secret, so the screen is too: is it
/// listening, on which port, and what does the extension have to be told. The
/// token is shown rather than hidden behind a reveal — it grants the ability to
/// add tracks to this library from this machine and nothing else, and a secret
/// the user has to paste somewhere is a secret they have to be able to read.
class BrowserExtensionSection extends ConsumerStatefulWidget {
  const BrowserExtensionSection({super.key});

  @override
  ConsumerState<BrowserExtensionSection> createState() =>
      _BrowserExtensionSectionState();
}

class _BrowserExtensionSectionState
    extends ConsumerState<BrowserExtensionSection> {
  late final TextEditingController _port = TextEditingController(
    text: '${ref.read(settingsProvider).browserBridgePort}',
  );

  String? _copied;

  @override
  void dispose() {
    _port.dispose();
    super.dispose();
  }

  /// Saves the typed port and rebinds the socket.
  ///
  /// Flushed rather than debounced, like every other setting that decides
  /// whether something works at all: a save lost to a crash would look like the
  /// extension failing to connect.
  Future<void> _applyPort() async {
    final wanted = int.tryParse(_port.text.trim());
    if (wanted == null || wanted < 1024 || wanted > 65535) {
      _port.text = '${ref.read(settingsProvider).browserBridgePort}';
      return;
    }
    ref.read(settingsControllerProvider)
      ..update((current) => current.copyWith(browserBridgePort: wanted))
      ..flush();
    await ref.read(browserBridgeProvider).sync();
    if (mounted) setState(() {});
  }

  Future<void> _setEnabled({required bool enabled}) async {
    ref.read(settingsControllerProvider)
      ..update((current) => current.copyWith(browserBridgeEnabled: enabled))
      ..flush();
    await ref.read(browserBridgeProvider).sync();
    if (mounted) setState(() {});
  }

  /// Mints a new token, which unpairs every browser holding the old one.
  Future<void> _regenerate() async {
    ref.read(settingsControllerProvider)
      ..update((current) => current.copyWith(browserBridgeToken: Ids.token(32)))
      ..flush();
    if (mounted) setState(() => _copied = null);
  }

  Future<void> _copy(String value, String what) async {
    await Clipboard.setData(ClipboardData(text: value));
    if (mounted) setState(() => _copied = what);
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final bridge = ref.watch(browserBridgeProvider);
    final token = settings.browserBridgeToken ?? '';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Some videos will not download from here however patiently XPlay '
          'asks: the refusal is about this connection, not about this app. '
          'Your browser is on the same connection but is not refused, because '
          'it is signed in and holds a session YouTube issued itself. The '
          'XPlay extension adds a button next to Like that lets the browser '
          'fetch the audio and hand it straight over — the track lands in the '
          'library already downloaded, with its YouTube link recorded, so '
          'another device syncing this library fetches it the ordinary way.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: XSpace.md),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          value: settings.browserBridgeEnabled,
          onChanged: (value) => _setEnabled(enabled: value),
          title: const Text('Accept tracks from the browser'),
          subtitle: Text(
            'Listens on this machine only. Nothing on the network can reach '
            'it, and nothing without the token below can use it.',
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
        const SizedBox(height: XSpace.sm),
        _StatusLine(
          running: bridge.isRunning,
          port: bridge.port ?? settings.browserBridgePort,
          enabled: settings.browserBridgeEnabled,
          lastEvent: bridge.lastEvent,
        ),
        const SizedBox(height: XSpace.md),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 130,
              child: TextField(
                controller: _port,
                keyboardType: TextInputType.number,
                decoration: const InputDecoration(
                  isDense: true,
                  labelText: 'Port',
                  border: OutlineInputBorder(),
                ),
                onSubmitted: (_) => _applyPort(),
                onEditingComplete: _applyPort,
              ),
            ),
            const SizedBox(width: XSpace.sm),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  'Only change this if something else on the machine already '
                  'holds 47713. The extension has to be told the same number.',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ),
          ],
        ),
        const Divider(height: XSpace.xl),

        // ---- pairing ------------------------------------------------------
        Text('Pairing token', style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 2),
        Text(
          'Paste this into the extension once, on its options page. Anything '
          'that does not send it back is refused, which is what stops a web '
          'page you happen to have open from posting audio into your library.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: XSpace.sm),
        SelectableText(
          token.isEmpty ? 'Not generated yet.' : token,
          style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
        ),
        const SizedBox(height: XSpace.sm),
        Row(
          children: [
            OutlinedButton.icon(
              onPressed: token.isEmpty ? null : () => _copy(token, 'token'),
              icon: const Icon(Icons.copy_outlined, size: 16),
              label: const Text('Copy token'),
            ),
            const SizedBox(width: XSpace.sm),
            OutlinedButton(
              onPressed: () => _copy(
                'http://127.0.0.1:${settings.browserBridgePort}',
                'address',
              ),
              child: const Text('Copy address'),
            ),
            const SizedBox(width: XSpace.sm),
            TextButton(
              onPressed: _regenerate,
              child: const Text('New token'),
            ),
          ],
        ),
        if (_copied != null) ...[
          const SizedBox(height: 6),
          Text(
            'Copied the $_copied.',
            style: TextStyle(fontSize: 12, color: context.colors.textTertiary),
          ),
        ],
        const SizedBox(height: XSpace.md),
        const _InstallInstructions(),
      ],
    );
  }
}

class _StatusLine extends StatelessWidget {
  const _StatusLine({
    required this.running,
    required this.port,
    required this.enabled,
    required this.lastEvent,
  });

  final bool running;
  final int port;
  final bool enabled;
  final String? lastEvent;

  @override
  Widget build(BuildContext context) {
    final (icon, color, text) = switch ((enabled, running)) {
      (false, _) => (
          Icons.pause_circle_outline,
          context.colors.textTertiary,
          'Switched off. The extension has nowhere to hand tracks to.',
        ),
      (true, true) => (
          Icons.check_circle_outline,
          context.colors.success,
          'Listening on 127.0.0.1:$port.',
        ),
      (true, false) => (
          Icons.error_outline,
          context.colors.error,
          'Not listening. Port $port is probably taken by something else.',
        ),
    };

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(icon, size: 15, color: color),
            const SizedBox(width: 5),
            Expanded(
              child: Text(
                text,
                style: TextStyle(fontSize: 12, color: color),
              ),
            ),
          ],
        ),
        if (lastEvent != null) ...[
          const SizedBox(height: 4),
          Text(
            lastEvent!,
            style: TextStyle(
              fontSize: 12,
              color: context.colors.textTertiary,
            ),
          ),
        ],
      ],
    );
  }
}

/// How to get the extension into a browser that has never seen it.
///
/// Written out here rather than left to a README, because the person who needs
/// it is looking at this screen with a failed download behind them.
class _InstallInstructions extends StatelessWidget {
  const _InstallInstructions();

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(XSpace.md),
        decoration: BoxDecoration(
          color: context.colors.accentWash,
          borderRadius: XRadius.allMedium,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Installing the extension',
              style: Theme.of(context).textTheme.labelLarge,
            ),
            const SizedBox(height: 6),
            Text(
              '1. Open chrome://extensions and switch on Developer mode.\n'
              '2. Choose "Load unpacked" and pick the "extension" folder '
              'from the XPlay source.\n'
              '3. Open the extension\'s options and paste the token above.\n'
              '4. Reload any YouTube tab that was already open. A "Save to '
              'XPlay" button appears beside Like.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      );
}
