/// XPlay's shared domain layer.
///
/// Pure Dart: no Flutter, no `dart:io`, no platform channels. Both the app and
/// the sync server depend on this package, which is what keeps their
/// understanding of a "track" from drifting apart.
library;

export 'src/audio_quality.dart';
export 'src/failures.dart';
export 'src/library_query.dart';
export 'src/loudness.dart';
export 'src/lyrics.dart';
export 'src/playback_settings.dart';
export 'src/playlist.dart';
export 'src/queue.dart';
export 'src/result.dart';
export 'src/sync_protocol.dart';
export 'src/text_search.dart';
export 'src/track.dart';
export 'src/volume_curve.dart';
