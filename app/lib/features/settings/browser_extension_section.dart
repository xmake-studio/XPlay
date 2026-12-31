import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/ids.dart';
import '../../core/theme.dart';
import '../../imports/browser_extension_files.dart';
import '../../providers.dart';

/// Installing and connecting the browser extension.
///
/// The extension is how YouTube downloads keep working on a connection YouTube
/// refuses — a VPN, usually. The browser the user watches YouTube in is on the
/// same connection and is not refused, so the extension collects the audio its
/// player downloads and hands it to XPlay: for the Save button on a video, and
/// for any YouTube download the queue cannot get on its own.
///
/// Connecting needs nothing from the user: the extension asks for the token
/// and gets it. What cannot be automated is Chrome's own rule that an
/// extension from outside its store is loaded by hand, so this screen does
/// everything around that step.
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

  String? _installNote;
  bool _installing = false;

  /// Redraws "connected"/"not connected" as the extension comes and goes,
  /// which nothing else announces.
  late final Timer _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 10), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick.cancel();
    _port.dispose();
    super.dispose();
  }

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

  /// Mints a new token. The extension asks for the new one by itself.
  void _resetConnection() {
    ref.read(settingsControllerProvider)
      ..update((current) => current.copyWith(browserBridgeToken: Ids.token(32)))
      ..flush();
    setState(() => _installNote = 'Connection reset. The extension '
        'reconnects within half a minute.');
  }

  Future<void> _install() async {
    setState(() {
      _installing = true;
      _installNote = null;
    });
    try {
      final folder = await BrowserExtensionFiles.install();
      await Clipboard.setData(ClipboardData(text: folder.path));
      final browser = await BrowserExtensionFiles.openExtensionsPage();
      await BrowserExtensionFiles.reveal(folder);
      if (!mounted) return;
      setState(() => _installNote = browser == null
          ? 'Copied the folder path. Open chrome://extensions in your '
              'browser and follow the steps below.'
          : 'Opened $browser\'s extensions page and copied the folder path. '
              'Follow the steps below.');
    } on FileSystemException catch (error) {
      if (mounted) setState(() => _installNote = error.message);
    } finally {
      if (mounted) setState(() => _installing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final bridge = ref.watch(browserBridgeProvider);
    final token = settings.browserBridgeToken ?? '';
    final small = Theme.of(context).textTheme.bodySmall;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          'Keeps YouTube downloads working on connections YouTube refuses, '
          'such as a VPN. Your browser is on the same connection but is not '
          'refused, so the extension takes the audio from YouTube\'s own '
          'player there and hands it to XPlay. It adds a Save to XPlay '
          'button beside Like, and when the download queue cannot get a '
          'YouTube video itself, it fetches it in a background tab. On '
          'Spotify, Deezer, Yandex Music and Zvuk a button sends the open '
          'track, album or playlist here, to be found on open sources.',
          style: small,
        ),
        const SizedBox(height: XSpace.md),
        _Status(
          enabled: settings.browserBridgeEnabled,
          listening: bridge.isRunning,
          port: bridge.port ?? settings.browserBridgePort,
          connected: bridge.available,
          lastEvent: bridge.lastEvent,
        ),
        for (final request in bridge.pendingPairs) ...[
          const SizedBox(height: XSpace.sm),
          Container(
            padding: const EdgeInsets.all(XSpace.sm),
            decoration: BoxDecoration(
              color: context.colors.accentWash,
              borderRadius: XRadius.allMedium,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '${request.browser} wants to connect '
                    '(${request.origin.isEmpty ? 'no origin' : request.origin}).',
                    style: small,
                  ),
                ),
                TextButton(
                  onPressed: () => bridge.answerPair(request.id, allow: false),
                  child: const Text('Refuse'),
                ),
                FilledButton(
                  onPressed: () => bridge.answerPair(request.id, allow: true),
                  child: const Text('Allow'),
                ),
              ],
            ),
          ),
        ],
        const SizedBox(height: XSpace.md),

        // ---- installing ---------------------------------------------------
        Container(
          padding: const EdgeInsets.all(XSpace.md),
          decoration: BoxDecoration(
            color: context.colors.accentWash,
            borderRadius: XRadius.allMedium,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Installing it',
                style: Theme.of(context).textTheme.labelLarge,
              ),
              const SizedBox(height: XSpace.sm),
              FilledButton.icon(
                onPressed: _installing ? null : _install,
                icon: const Icon(Icons.extension_outlined, size: 18),
                label: const Text('Install in Chrome'),
              ),
              if (_installNote != null) ...[
                const SizedBox(height: 6),
                Text(_installNote!, style: small),
              ],
              const SizedBox(height: XSpace.sm),
              Text(
                '1. On the extensions page, switch on Developer mode (top '
                'right).\n'
                '2. Click "Load unpacked", paste into the folder box '
                '(Ctrl+V) and press Select Folder.\n'
                '3. That\'s it — it connects to XPlay by itself. Reload any '
                'YouTube tab that was already open.\n'
                'Works in Chrome, Edge, Brave and other Chromium browsers.',
                style: small,
              ),
            ],
          ),
        ),

        // ---- advanced -----------------------------------------------------
        Theme(
          data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
          child: ExpansionTile(
            tilePadding: EdgeInsets.zero,
            childrenPadding: EdgeInsets.zero,
            title: Text('Advanced', style: Theme.of(context).textTheme.labelLarge),
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                dense: true,
                value: settings.browserBridgeEnabled,
                onChanged: (value) => _setEnabled(enabled: value),
                title: const Text('Accept audio from the browser'),
                subtitle: Text(
                  'Listens on this computer only. Nothing on the network '
                  'can reach it.',
                  style: small,
                ),
              ),
              const SizedBox(height: XSpace.sm),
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
                        'Only change this if something else already holds '
                        '47713. Then set the same number under Advanced on '
                        'the extension\'s options page.',
                        style: small,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: XSpace.sm),
              Row(
                children: [
                  OutlinedButton(
                    onPressed: token.isEmpty ? null : _resetConnection,
                    child: const Text('Reset connection'),
                  ),
                  const SizedBox(width: XSpace.sm),
                  Expanded(
                    child: Text(
                      'Makes every connected browser ask again.',
                      style: small,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: XSpace.sm),
            ],
          ),
        ),
      ],
    );
  }
}

class _Status extends StatelessWidget {
  const _Status({
    required this.enabled,
    required this.listening,
    required this.port,
    required this.connected,
    required this.lastEvent,
  });

  final bool enabled;
  final bool listening;
  final int port;
  final bool connected;
  final String? lastEvent;

  @override
  Widget build(BuildContext context) {
    final (icon, color, text) = switch ((enabled, listening, connected)) {
      (false, _, _) => (
          Icons.pause_circle_outline,
          context.colors.textTertiary,
          'Switched off under Advanced.',
        ),
      (true, false, _) => (
          Icons.error_outline,
          context.colors.error,
          'Not listening: port $port is probably taken by something else.',
        ),
      (true, true, true) => (
          Icons.check_circle_outline,
          context.colors.success,
          'A browser is connected.',
        ),
      (true, true, false) => (
          Icons.radio_button_unchecked,
          context.colors.textTertiary,
          'No browser connected. Install the extension below, and keep '
              'the browser open.',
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
              child: Text(text, style: TextStyle(fontSize: 12, color: color)),
            ),
          ],
        ),
        if (lastEvent != null) ...[
          const SizedBox(height: 4),
          Text(
            lastEvent!,
            style: TextStyle(fontSize: 12, color: context.colors.textTertiary),
          ),
        ],
      ],
    );
  }
}
