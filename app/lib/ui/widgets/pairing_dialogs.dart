import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/theme.dart';
import '../../providers.dart';
import '../../sync/lan_pairing.dart';
import '../../sync/lan_sync.dart';

/// Asks the nearby device to show its code and takes what the user types.
/// Returns true once the two are paired.
Future<bool> showPairingDialog(
  BuildContext context, {
  required String deviceId,
  required String deviceName,
}) async =>
    await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _EnterCodeDialog(deviceId: deviceId, deviceName: deviceName),
    ) ??
    false;

class _EnterCodeDialog extends ConsumerStatefulWidget {
  const _EnterCodeDialog({required this.deviceId, required this.deviceName});

  final String deviceId;
  final String deviceName;

  @override
  ConsumerState<_EnterCodeDialog> createState() => _EnterCodeDialogState();
}

class _EnterCodeDialogState extends ConsumerState<_EnterCodeDialog> {
  final TextEditingController _code = TextEditingController();
  late final LanSyncService _service = ref.read(lanSyncProvider);
  LanPairingAttempt? _attempt;
  bool _busy = true;
  bool _done = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_begin());
  }

  @override
  void dispose() {
    final attempt = _attempt;
    if (attempt != null && !_done) unawaited(_service.cancelPairing(attempt));
    _code.dispose();
    super.dispose();
  }

  Future<void> _begin() async {
    setState(() {
      _busy = true;
      _error = null;
      _attempt = null;
      _code.clear();
    });
    try {
      final attempt = await _service.beginPairing(widget.deviceId);
      if (!mounted) {
        unawaited(_service.cancelPairing(attempt));
        return;
      }
      setState(() => _attempt = attempt);
    } on LanPairingException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submit() async {
    final attempt = _attempt;
    if (attempt == null || _busy || _code.text.length != LanPairing.codeLength) {
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await _service.finishPairing(attempt, _code.text);
      _done = true;
      if (mounted) Navigator.pop(context, true);
    } on LanPairingException catch (error) {
      if (!mounted) return;
      setState(() {
        _error = error.message;
        _code.clear();
        if (!error.canRetry) _attempt = null;
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text('Pair with ${widget.deviceName}'),
        content: SizedBox(
          width: 340,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                _attempt == null
                    ? _busy
                        ? 'Asking that device for a code…'
                        : 'No code is being shown.'
                    : 'Type the code now shown on ${widget.deviceName}.',
              ),
              if (_attempt != null) ...[
                const SizedBox(height: XSpace.md),
                TextField(
                  key: const ValueKey('pairing-code'),
                  controller: _code,
                  autofocus: true,
                  textAlign: TextAlign.center,
                  keyboardType: TextInputType.number,
                  maxLength: LanPairing.codeLength,
                  inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                  style: const TextStyle(fontSize: 26, letterSpacing: 8),
                  decoration: const InputDecoration(counterText: ''),
                  onChanged: (_) => setState(() {}),
                  onSubmitted: (_) => _submit(),
                ),
              ],
              if (_error != null) ...[
                const SizedBox(height: XSpace.md),
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          if (_attempt == null)
            FilledButton(
              onPressed: _busy ? null : _begin,
              child: const Text('Try again'),
            )
          else
            FilledButton(
              onPressed: _busy || _code.text.length != LanPairing.codeLength
                  ? null
                  : _submit,
              child: const Text('Pair'),
            ),
        ],
      );
}

/// Shows the code when another device asks to pair, whatever screen is open,
/// and takes it away once it has been used, withdrawn or has expired.
class PairingListener extends ConsumerStatefulWidget {
  const PairingListener({required this.child, super.key});

  final Widget child;

  @override
  ConsumerState<PairingListener> createState() => _PairingListenerState();
}

class _PairingListenerState extends ConsumerState<PairingListener> {
  LanSyncService? _service;
  DialogRoute<void>? _route;
  String? _shownId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _service = ref.read(lanSyncProvider);
      _service!.addListener(_onChanged);
      _onChanged();
    });
  }

  @override
  void dispose() {
    _service?.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (!mounted) return;
    final offer = _service!.pairingOffer;
    if (offer?.id == _shownId) return;
    final navigator = Navigator.of(context, rootNavigator: true);
    final old = _route;
    _route = null;
    _shownId = offer?.id;
    if (old != null && old.isActive) navigator.removeRoute(old);
    if (offer == null) return;
    final route = _route = DialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => PopScope(
        canPop: false,
        child: _ShowCodeDialog(offer: offer, onDecline: _service!.declinePairing),
      ),
    );
    unawaited(navigator.push(route));
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _ShowCodeDialog extends StatelessWidget {
  const _ShowCodeDialog({required this.offer, required this.onDecline});

  final LanPairingOffer offer;
  final VoidCallback onDecline;

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text('${offer.deviceName} wants to pair'),
        content: SizedBox(
          width: 340,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text(
                'Type this code on that device. The two will then keep their '
                'libraries, audio included, in sync.',
              ),
              const SizedBox(height: XSpace.lg),
              Text(
                '${offer.code.substring(0, 3)} ${offer.code.substring(3)}',
                key: const ValueKey('pairing-offer-code'),
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 36,
                  fontWeight: FontWeight.w700,
                  letterSpacing: 4,
                  color: context.colors.textPrimary,
                ),
              ),
              const SizedBox(height: XSpace.lg),
              Text(
                'Not you? Decline: nothing is shared without the code.',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(onPressed: onDecline, child: const Text('Decline')),
        ],
      );
}
