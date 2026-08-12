import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:xplay_core/xplay_core.dart';

import '../../core/theme.dart';
import '../../providers.dart';

/// Surfaces playback failures as a message the user can read and act on.
///
/// Wrapping the whole app means no individual screen has to remember to show
/// errors, and a failure that happens while the user is on another screen is
/// still reported.
class FailureListener extends ConsumerStatefulWidget {
  const FailureListener({required this.child, super.key});

  final Widget child;

  @override
  ConsumerState<FailureListener> createState() => _FailureListenerState();
}

class _FailureListenerState extends ConsumerState<FailureListener> {
  ProviderSubscription<Object?>? _subscription;
  VoidCallback? _detach;

  @override
  void initState() {
    super.initState();
    // Attach after the first frame: reading services during initState would
    // run before the ProviderScope override is available in some test setups.
    WidgetsBinding.instance.addPostFrameCallback((_) => _attach());
  }

  void _attach() {
    if (!mounted) return;
    final notifier = ref.read(playerProvider).lastFailure;
    void listener() {
      final failure = notifier.value;
      if (failure == null) return;
      notifier.value = null;
      _show(failure);
    }

    notifier.addListener(listener);
    _detach = () => notifier.removeListener(listener);
  }

  void _show(XPlayFailure failure) {
    if (!mounted) return;
    // Cancellations are the user's own doing; announcing them is noise.
    if (failure is CancelledFailure) return;

    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;

    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 6),
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Icon(
                    failure.isUserFault
                        ? Icons.info_outline
                        : Icons.error_outline,
                    size: 17,
                    color: failure.isUserFault
                        ? context.colors.warning
                        : context.colors.error,
                  ),
                  const SizedBox(width: XSpace.sm),
                  Expanded(
                    child: Text(
                      failure.message,
                      style: TextStyle(
                        color: context.colors.textPrimary,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              if (failure.hint != null)
                Padding(
                  padding: const EdgeInsets.only(top: 4, left: 25),
                  child: Text(
                    failure.hint!,
                    style: TextStyle(
                      color: context.colors.textSecondary,
                      fontSize: 12.5,
                      height: 1.35,
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
  }

  @override
  void dispose() {
    _detach?.call();
    _subscription?.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
