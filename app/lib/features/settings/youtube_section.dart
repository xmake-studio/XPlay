import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/theme.dart';
import '../../data/settings/app_settings.dart';
import '../../providers.dart';
import '../../sources/proxy_client.dart';
import '../../sources/youtube_session.dart';
import '../../sources/youtube_source.dart';

/// How hard XPlay pulls on YouTube, and who it pulls as.
///
/// Both halves of the same problem, which is why they sit in one card. YouTube
/// meters an address by how much it asks for and how fast it reads; signing in
/// stops the outright refusals, and pacing stops earning them. Neither alone
/// gets a large import through, and the screen says so rather than offering
/// two unrelated-looking switches.
class YoutubeSection extends ConsumerStatefulWidget {
  const YoutubeSection({super.key});

  @override
  ConsumerState<YoutubeSection> createState() => _YoutubeSectionState();
}

class _YoutubeSectionState extends ConsumerState<YoutubeSection> {
  bool _busy = false;
  XPlayFailure? _failure;
  String? _verified;

  late final TextEditingController _proxy = TextEditingController(
    text: ref.read(settingsProvider).youtubeProxy ?? '',
  );

  @override
  void dispose() {
    _proxy.dispose();
    super.dispose();
  }

  /// Saves the typed proxy and rebuilds the sources around it.
  ///
  /// Flushed rather than debounced, for the same reason the cookies path is:
  /// this is the setting that decides whether downloads work at all, and a
  /// save lost to a crash would look like the proxy itself failing.
  void _applyProxy() {
    final text = _proxy.text.trim();
    ref.read(settingsControllerProvider)
      ..update(
        (current) => current.copyWith(youtubeProxy: text.isEmpty ? null : text),
      )
      ..flush();
    setState(() {});
  }

  Future<void> _choose() async {
    final picked = await FilePicker.platform.pickFiles(
      dialogTitle: 'Choose your exported cookies.txt',
      type: FileType.any,
    );
    final files = picked?.files ?? const [];
    final path = files.isEmpty ? null : files.first.path;
    if (path == null) return;
    _apply(path);
  }

  void _apply(String? path) {
    ref.read(settingsControllerProvider)
      ..update((current) => current.copyWith(youtubeCookiesPath: path))
      // Flushed rather than debounced: the file is read back on the next
      // launch, and a save lost to a crash would silently un-sign-in.
      ..flush();
    // Straight into the live source, so the next download uses it rather than
    // the next launch.
    ref.read(sourceRegistryProvider).youtubeSessions.load(path);
    setState(() {
      _failure = null;
      _verified = null;
    });
  }

  /// Asks YouTube, as the configured session, whether it is anybody.
  Future<void> _test() async {
    setState(() {
      _busy = true;
      _failure = null;
      _verified = null;
    });
    try {
      final audio = ref.read(sourceRegistryProvider).audio;
      if (audio is! YoutubeSource) return;
      await audio.verifySession();
      if (mounted) setState(() => _verified = 'YouTube answered this session.');
    } on XPlayFailure catch (failure) {
      if (mounted) setState(() => _failure = failure);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final settings = ref.watch(settingsProvider);
    final sessions = ref.watch(sourceRegistryProvider).youtubeSessions;
    final status = sessions.status;
    final path = settings.youtubeCookiesPath;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Download pace', style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 2),
        Text(
          'YouTube meters how much an address asks for and how fast it reads '
          'it back. A queue that pulls a thousand songs as fast as the line '
          'allows gets throttled; one that reads at something nearer playback '
          'speed finishes overnight without ever being refused. A track you '
          'click on is never paced — this only applies to imports.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: XSpace.sm),
        RadioGroup<BulkPace>(
          groupValue: settings.bulkPace,
          onChanged: (value) => ref
              .read(settingsControllerProvider)
              .update((current) => current.copyWith(bulkPace: value)),
          child: Column(
            children: [
              for (final pace in BulkPace.values)
                RadioListTile<BulkPace>(
                  contentPadding: EdgeInsets.zero,
                  dense: true,
                  value: pace,
                  title: Text(pace.label),
                  subtitle: Text(
                    pace.describe,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
            ],
          ),
        ),
        const Divider(height: XSpace.xl),

        // ---- session ------------------------------------------------------
        Text('Signed-in session', style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 2),
        Text(
          'Anonymous requests get told "sign in to confirm you\'re not a bot" '
          'on individual videos, which no amount of patience fixes. Giving '
          'XPlay a signed-in session turns those into ordinary answers. Use a '
          'throwaway account: bulk downloading is exactly what gets an account '
          'restricted, and there is nothing here worth risking your real one '
          'for.',
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: XSpace.md),
        _StatusLine(status: status, session: sessions.session),
        if (path != null) ...[
          const SizedBox(height: 2),
          SelectableText(path, style: Theme.of(context).textTheme.bodySmall),
        ],
        const SizedBox(height: XSpace.md),
        Wrap(
          spacing: XSpace.sm,
          runSpacing: XSpace.sm,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            OutlinedButton.icon(
              onPressed: _busy ? null : _choose,
              icon: const Icon(Icons.cookie_outlined, size: 16),
              label: Text(path == null ? 'Choose cookies.txt' : 'Replace file'),
            ),
            if (status.isUsable)
              FilledButton.tonal(
                onPressed: _busy ? null : _test,
                child: Text(_busy ? 'Testing…' : 'Test'),
              ),
            if (path != null) ...[
              TextButton(
                onPressed: _busy ? null : () => _apply(null),
                child: const Text('Remove'),
              ),
            ],
          ],
        ),
        if (_verified != null) ...[
          const SizedBox(height: XSpace.sm),
          Row(
            children: [
              Icon(Icons.check_circle_outline,
                  size: 15, color: context.colors.success),
              const SizedBox(width: 5),
              Text(
                _verified!,
                style: TextStyle(
                  fontSize: 12,
                  color: context.colors.textTertiary,
                ),
              ),
            ],
          ),
        ],
        if (_failure != null) ...[
          const SizedBox(height: XSpace.sm),
          _FailureNote(failure: _failure!),
        ],
        const SizedBox(height: XSpace.md),
        const _ExportInstructions(),
        const Divider(height: XSpace.xl),

        // ---- proxy --------------------------------------------------------
        Text('Connection', style: Theme.of(context).textTheme.labelLarge),
        const SizedBox(height: 2),
        Text(
          'YouTube decides about an address, not about an app. When it decides '
          'a network has not proved itself, every route into the audio closes '
          'at once — signing in does not reopen them, and neither does any '
          'setting above. If downloads fail here but the same library works '
          'from another connection, that is what has happened, and sending '
          "just YouTube's traffic somewhere else is what fixes it.",
          style: Theme.of(context).textTheme.bodySmall,
        ),
        const SizedBox(height: XSpace.md),
        TextField(
          controller: _proxy,
          decoration: const InputDecoration(
            isDense: true,
            labelText: 'HTTP proxy for YouTube',
            hintText: '127.0.0.1:8080',
            border: OutlineInputBorder(),
          ),
          onSubmitted: (_) => _applyProxy(),
          onEditingComplete: _applyProxy,
        ),
        const SizedBox(height: 6),
        _ProxyStatus(raw: settings.youtubeProxy),
      ],
    );
  }
}

/// Says whether the typed proxy was understood, and what it resolved to.
///
/// Worth its own line because the field accepts several shapes and silently
/// ignores one it cannot read. Without this, a typo looks exactly like a proxy
/// that is not helping.
class _ProxyStatus extends StatelessWidget {
  const _ProxyStatus({required this.raw});

  final String? raw;

  @override
  Widget build(BuildContext context) {
    final typed = raw?.trim() ?? '';
    if (typed.isEmpty) {
      return Text(
        'Not set — YouTube is reached directly.',
        style: TextStyle(fontSize: 12, color: context.colors.textTertiary),
      );
    }

    final parsed = ProxyConfig.parse(typed);
    final ok = parsed != null;
    return Row(
      children: [
        Icon(
          ok ? Icons.check_circle_outline : Icons.error_outline,
          size: 15,
          color: ok ? context.colors.success : context.colors.error,
        ),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            ok
                ? 'YouTube traffic goes through ${parsed.describe()}.'
                : 'Not understood — use host:port, or '
                    'http://user:pass@host:port.',
            style: TextStyle(fontSize: 12, color: context.colors.textTertiary),
          ),
        ),
      ],
    );
  }
}

class _StatusLine extends StatelessWidget {
  const _StatusLine({required this.status, required this.session});

  final YoutubeSessionStatus status;
  final YoutubeSession? session;

  @override
  Widget build(BuildContext context) {
    final ok = status.isUsable;
    final detail = session == null
        ? ''
        : ' — ${session!.cookieCount} cookies'
            '${session!.isModern ? '' : ', from an older browser'}';

    return Row(
      children: [
        Icon(
          ok ? Icons.check_circle_outline : Icons.info_outline,
          size: 15,
          color: ok ? context.colors.success : context.colors.textTertiary,
        ),
        const SizedBox(width: 5),
        Flexible(
          child: Text(
            '${status.label}$detail',
            style: TextStyle(fontSize: 12, color: context.colors.textTertiary),
          ),
        ),
      ],
    );
  }
}

/// How to get the file, written out because every browser hides it somewhere
/// different and the Chrome answer changed.
class _ExportInstructions extends StatelessWidget {
  const _ExportInstructions();

  @override
  Widget build(BuildContext context) => ExpansionTile(
        tilePadding: EdgeInsets.zero,
        childrenPadding: const EdgeInsets.only(bottom: XSpace.sm),
        title: Text(
          'How to export cookies.txt',
          style: Theme.of(context).textTheme.labelLarge,
        ),
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: Text(
              '1. Sign in to youtube.com with the throwaway account.\n'
              '2. Install a cookie-export extension — "Get cookies.txt '
              'LOCALLY" is the usual one, and it works in Chrome and Edge.\n'
              '3. With a youtube.com tab open, use the extension and export '
              'for the current site. Save the file somewhere permanent; XPlay '
              're-reads it at every launch rather than copying it.\n'
              '4. Point the button above at that file.\n'
              '\n'
              'XPlay cannot read Chrome\'s cookies by itself. Chrome 127 tied '
              'its cookie encryption to the Chrome process, which broke every '
              'external reader including yt-dlp\'s, and there is no way around '
              'it that does not involve attacking your own browser. The export '
              'is the supported route, and it is the only one that works on '
              'Android as well.\n'
              '\n'
              'Sessions expire. When downloads start reporting sign-in '
              'requests again, export the file a second time over the top of '
              'the first — nothing else needs changing.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ],
      );
}

class _FailureNote extends StatelessWidget {
  const _FailureNote({required this.failure});

  final XPlayFailure failure;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(XSpace.md),
        decoration: BoxDecoration(
          color: context.colors.surfaceRaised,
          borderRadius: XRadius.allMedium,
          border: Border.all(color: context.colors.error),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              failure.message,
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w600,
                color: context.colors.error,
              ),
            ),
            if (failure.hint != null) ...[
              const SizedBox(height: 3),
              Text(failure.hint!, style: Theme.of(context).textTheme.bodySmall),
            ],
          ],
        ),
      );
}
