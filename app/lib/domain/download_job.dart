import 'package:flutter/foundation.dart';
import 'package:xplay_core/xplay_core.dart';

/// Lifecycle of a queued download.
enum DownloadState {
  queued('Queued'),
  resolving('Finding audio'),
  downloading('Downloading'),
  finishing('Finishing'),
  completed('Done'),
  failed('Failed'),
  paused('Paused'),
  cancelled('Cancelled');

  const DownloadState(this.label);

  final String label;

  bool get isTerminal =>
      this == DownloadState.completed ||
      this == DownloadState.cancelled;

  bool get isActive =>
      this == DownloadState.resolving ||
      this == DownloadState.downloading ||
      this == DownloadState.finishing;

  /// States the queue runner is allowed to pick up.
  bool get isPending =>
      this == DownloadState.queued || this == DownloadState.failed;

  static DownloadState fromName(String? name) => DownloadState.values.firstWhere(
        (state) => state.name == name,
        orElse: () => DownloadState.queued,
      );
}

/// One track's download, persisted so an interrupted batch resumes on restart.
@immutable
class DownloadJob {
  const DownloadJob({
    required this.id,
    required this.trackId,
    required this.quality,
    required this.state,
    required this.createdAt,
    required this.updatedAt,
    this.priority = 0,
    this.bytesTotal = 0,
    this.bytesDone = 0,
    this.attempts = 0,
    this.failure,
  });

  final String id;
  final String trackId;
  final AudioQuality quality;
  final DownloadState state;

  /// Higher runs first. Used to jump a track the user just pressed play on to
  /// the front of a large playlist import.
  final int priority;

  final int bytesTotal;
  final int bytesDone;
  final int attempts;

  /// Why it failed, preserved across restarts so the user still sees the
  /// reason rather than a bare "Failed".
  final XPlayFailure? failure;

  final DateTime createdAt;
  final DateTime updatedAt;

  /// 0..1, or null when the total size is not known yet.
  double? get progress =>
      bytesTotal <= 0 ? null : (bytesDone / bytesTotal).clamp(0.0, 1.0);

  /// Whether an automatic retry is worth attempting.
  bool get canAutoRetry =>
      state == DownloadState.failed &&
      attempts < maxAttempts &&
      (failure?.isRetryable ?? false);

  static const int maxAttempts = 3;

  DownloadJob copyWith({
    DownloadState? state,
    int? priority,
    int? bytesTotal,
    int? bytesDone,
    int? attempts,
    Object? failure = _unset,
    DateTime? updatedAt,
  }) =>
      DownloadJob(
        id: id,
        trackId: trackId,
        quality: quality,
        state: state ?? this.state,
        priority: priority ?? this.priority,
        bytesTotal: bytesTotal ?? this.bytesTotal,
        bytesDone: bytesDone ?? this.bytesDone,
        attempts: attempts ?? this.attempts,
        failure: failure == _unset ? this.failure : failure as XPlayFailure?,
        createdAt: createdAt,
        updatedAt: updatedAt ?? DateTime.now().toUtc(),
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) || (other is DownloadJob && other.id == id);

  @override
  int get hashCode => id.hashCode;

  @override
  String toString() =>
      'DownloadJob($id, track=$trackId, ${state.name}, $bytesDone/$bytesTotal)';
}

const Object _unset = Object();

/// Aggregate progress across the whole queue, for the header readout.
@immutable
class DownloadQueueSummary {
  const DownloadQueueSummary({
    required this.pending,
    required this.active,
    required this.failed,
    required this.completed,
    required this.bytesTotal,
    required this.bytesDone,
  });

  static const DownloadQueueSummary empty = DownloadQueueSummary(
    pending: 0,
    active: 0,
    failed: 0,
    completed: 0,
    bytesTotal: 0,
    bytesDone: 0,
  );

  final int pending;
  final int active;
  final int failed;
  final int completed;
  final int bytesTotal;
  final int bytesDone;

  int get remaining => pending + active;

  /// Every job the summary counted.
  ///
  /// The downloads screen is handed only the head of a long queue, and this is
  /// what tells it how much it is not showing. Cancelled rows are outside the
  /// counts above and so outside this too, which is why the screen treats a
  /// difference of zero or less as "you can see all of it".
  int get total => pending + active + failed + completed;

  bool get isIdle => remaining == 0;

  /// Bytes still to transfer, never below zero.
  ///
  /// [bytesTotal] is partly made of estimates — a source that does not report
  /// a content length has its size derived from the bitrate — so a queue can
  /// legitimately transfer more bytes than it thought it was going to. The
  /// subtraction is clamped here rather than at the one place that reads it,
  /// because "-1129179 B to go" reaching the header once already means every
  /// reader of these two numbers wants the same guard.
  int get bytesRemaining =>
      bytesTotal <= bytesDone ? 0 : bytesTotal - bytesDone;

  double? get progress =>
      bytesTotal <= 0 ? null : (bytesDone / bytesTotal).clamp(0.0, 1.0);
}
