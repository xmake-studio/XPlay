import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:xplay_core/xplay_core.dart';

import '../core/app_log.dart';
import '../data/repositories/library_repository.dart';
import '../data/settings/settings_controller.dart';
import 'audio_engine.dart';

/// Orchestrates the queue, the engine and the persisted playback settings.
///
/// This is the only place that knows how a button press becomes a sound: the
/// UI calls methods here and renders the resulting state, and the engine below
/// knows nothing about tracks, queues or preferences.
class PlayerController extends ChangeNotifier {
  PlayerController({
    required AudioEngine engine,
    required LibraryRepository library,
    required SettingsController settings,
    void Function(Track track)? onNeedsDownload,
  })  : _engine = engine,
        _library = library,
        _settings = settings,
        _onNeedsDownload = onNeedsDownload {
    _queue = PlayQueue.empty().copyWith(
      repeat: settings.value.repeat,
      shuffle: settings.value.shuffle,
    );
    _engine.status.addListener(_onEngineStatus);
    _completionSubscription = _engine.completions.listen(_onCompleted);
    _errorSubscription = _engine.errors.listen(_onEngineError);
  }

  final AudioEngine _engine;
  final LibraryRepository _library;
  final SettingsController _settings;

  /// Invoked when the user tries to play a track that was never downloaded.
  ///
  /// A callback rather than a direct reference to the download manager: the
  /// player has no business knowing that downloads exist, and this keeps it
  /// constructible in a test with nothing behind it.
  final void Function(Track track)? _onNeedsDownload;

  static const String _tag = 'player';

  late PlayQueue _queue;
  Track? _currentTrack;
  EngineStatus _engineStatus = const EngineStatus();

  StreamSubscription<void>? _completionSubscription;
  StreamSubscription<XPlayFailure>? _errorSubscription;

  /// Set while [_advanceTo] is running, so a completion event arriving during
  /// a track change cannot trigger a second, overlapping advance.
  bool _switching = false;

  /// Guards against counting the same play twice when a user scrubs back and
  /// forth over the threshold.
  bool _playCounted = false;

  /// The most recent failure, for the UI to surface. Cleared once shown.
  final ValueNotifier<XPlayFailure?> lastFailure =
      ValueNotifier<XPlayFailure?>(null);

  // ------------------------------------------------------------------ state

  PlayQueue get queue => _queue;

  Track? get currentTrack => _currentTrack;

  EngineStatus get engineStatus => _engineStatus;

  bool get isPlaying => _engineStatus.isPlaying;

  bool get hasTrack => _currentTrack != null;

  /// Position within the *track*, which for a clip is not the file position.
  Duration get position {
    final raw = _engineStatus.position - _clipStart;
    return raw < Duration.zero ? Duration.zero : raw;
  }

  /// Length of the track, which for a clip is its span, not the whole file.
  Duration get duration {
    final clip = _currentTrack?.audio?.clipDuration;
    if (clip != null) return clip;
    return _engineStatus.duration > Duration.zero
        ? _engineStatus.duration
        : (_currentTrack?.duration ?? Duration.zero);
  }

  /// Offset of the current track inside its file. Zero for ordinary tracks.
  Duration _clipStart = Duration.zero;

  /// Where the current track ends inside its file, or null when it runs to the
  /// end of the file.
  Duration? _clipEnd;

  RepeatMode get repeat => _queue.repeat;

  ShuffleMode get shuffle => _queue.shuffle;

  /// Slider position in 0..1, not amplitude.
  double get volume => _settings.value.volume;

  VolumeCurve get volumeCurve => _settings.value.volumeCurve;

  EqualizerSettings get equalizer => _settings.value.equalizerOrFlat;

  TempoSettings get tempo => _settings.value.tempo;

  ReverbSettings get reverb => _settings.value.reverb;

  bool get normalizeLoudness => _settings.value.normalizeLoudness;

  /// Turns the loudness match on or off. Takes effect on the spot.
  Future<void> setNormalizeLoudness({required bool enabled}) async {
    _settings.update((current) => current.copyWith(normalizeLoudness: enabled));
    // Both halves of the match: the measured gain on the track that is
    // playing, and the realtime filter that stands in for it on the tracks
    // nobody has measured.
    await _applyAmplitude();
    await _applyDsp();
  }

  /// False on backends whose libmpv cannot convolve. See [AudioEngine].
  bool get supportsReverb => _engine.supportsReverb;

  /// Whether the loudness match can run here.
  ///
  /// The same answer as [supportsReverb] and for the same reason — both need a
  /// libavfilter that was not compiled down to one filter — but asked as its
  /// own question, so a UI does not have to know they happen to coincide.
  bool get supportsLoudnessMatch => _engine.supportsReverb;

  // -------------------------------------------------------------- lifecycle

  /// Applies persisted volume and DSP to the engine. Call once after
  /// [AudioEngine.initialize].
  Future<void> restoreSettings() async {
    final settings = _settings.value;
    await _applyAmplitude();
    await _engine.setDsp(
      equalizer: settings.equalizerOrFlat,
      tempo: settings.tempo,
      reverb: settings.reverb,
      normalizeLoudness: settings.normalizeLoudness,
    );
  }

  /// Lets go of the file the engine has open, and hands back the way to pick
  /// it up again.
  ///
  /// Windows refuses to rename or delete a file that any process has open, so
  /// moving the library folder while a track is loaded would fail on exactly
  /// one file — the one the user is listening to. Rather than have that undo a
  /// whole move, the file is released first and reopened afterwards, at the
  /// same position and playing or paused as it was. The returned callback is
  /// safe to run whatever happened in between: it resolves the path again, so
  /// it opens wherever the file has ended up.
  Future<Future<void> Function()> suspendForFileMove() async {
    final track = _currentTrack;
    if (track == null) return () async {};

    final wasPlaying = _engineStatus.isPlaying;
    final resumeAt = position;
    await _engine.stop();

    return () async {
      final path = _library.audioPath(track);
      if (path == null) {
        log.warn(_tag, 'could not reopen ${track.title} after the move');
        return;
      }
      try {
        await _engine.load(
          path,
          startAt: _clipStart + resumeAt,
          title: track.title,
        );
        if (wasPlaying) await _engine.play();
      } on XPlayFailure catch (failure) {
        lastFailure.value = failure;
      }
    };
  }

  // -------------------------------------------------- replacing the file

  /// The track whose file is being swapped out from under it, if any.
  String? _awaitingReplacement;

  /// Lets go of [trackId]'s file because a different recording of it is about
  /// to be downloaded.
  ///
  /// Picking a new source for the song that is playing has to stop it. The old
  /// file is deleted as part of the swap, and on Windows a file the engine
  /// still has open cannot be deleted at all — so without this the delete
  /// silently failed and the user went on listening to the recording they had
  /// just rejected while its replacement downloaded behind it.
  ///
  /// The track stays *current*: the bar keeps naming it, and
  /// [resumeReplacedTrack] picks it up again the moment there is a file.
  Future<void> releaseForReplacement(String trackId) async {
    if (_currentTrack?.id != trackId) return;
    _awaitingReplacement = trackId;
    await _engine.stop();
    notifyListeners();
  }

  /// Starts playing [trackId] again once its new file has landed.
  ///
  /// Does nothing unless this is the same track [releaseForReplacement] was
  /// called for — an ordinary download finishing must not hijack whatever is
  /// playing.
  Future<void> resumeReplacedTrack(String trackId) async {
    if (_awaitingReplacement != trackId) return;
    _awaitingReplacement = null;
    if (_queue.currentTrackId != trackId) return;
    log.info(_tag, 'playing the replacement recording of $trackId');
    await _loadCurrent(autoPlay: true);
  }

  // ------------------------------------------------------------- transport

  /// The playlist the current queue was started from, or null.
  ///
  /// Only used to mark that playlist in the lists of them. The queue itself is
  /// a flat list of tracks and stays that way — this is a label on where it
  /// came from, not a link the player follows, so a playlist edited or deleted
  /// mid-listen changes nothing about what is playing.
  String? get playingCollectionId => _playingCollectionId;
  String? _playingCollectionId;

  /// Replaces the queue with [tracks] and starts at [startIndex].
  Future<void> playAll(
    List<Track> tracks, {
    int startIndex = 0,
    String? collectionId,
  }) async {
    if (tracks.isEmpty) return;

    final previousTrackId = _currentTrack?.id;
    _playingCollectionId = collectionId;
    // Every way of starting a playlist arrives here with its id, so this is the
    // one place that has to stamp it — and the lists of playlists sort on that
    // stamp. A collection that is not a playlist simply updates no rows.
    if (collectionId != null) _library.markPlaylistPlayed(collectionId);
    _queue = PlayQueue.of(
      [
        for (final track in tracks)
          QueueItem(
            trackId: track.id,
            artist: track.artist,
            playCount: track.playCount,
          ),
      ],
      startIndex: startIndex,
      repeat: _queue.repeat,
      shuffle: _queue.shuffle,
    );
    // Picking a song from a list is moving to another track as much as the
    // skip button is, and it is how most track changes happen. Without this
    // the track repeat survived every one of them, and the new song simply
    // looped forever. Clicking the song that is already looping is not a
    // move, so that keeps it. Asked of the queue rather than of [startIndex]:
    // with shuffle on, the queue does not necessarily start there.
    if (_queue.currentTrackId != previousTrackId) _dropRepeatOne();
    _trackCache
      ..clear()
      ..addEntries(tracks.map((track) => MapEntry(track.id, track)));

    await _loadCurrent(autoPlay: true, chosenByUser: true);
  }

  /// Plays a single track, replacing the queue.
  Future<void> playTrack(Track track) => playAll([track]);

  Future<void> togglePlayPause() async {
    if (_currentTrack == null) return;
    if (_engineStatus.isPlaying) {
      await _engine.pause();
    } else {
      // Restarting after the queue ran out should begin again from the top of
      // the *track*. [seek] adds the clip offset back on, which the engine's
      // own seek does not: a chapter restarted with a bare zero would start
      // playing the first song of the compilation instead of itself.
      if (_engineStatus.state == EngineState.completed) {
        await seek(Duration.zero);
      }
      await _engine.play();
    }
  }

  Future<void> next() async {
    _dropRepeatOne();
    _queue = _queue.advance(manual: true);
    await _loadCurrent(autoPlay: true);
  }

  Future<void> previous() async {
    // Standard behaviour: within the first few seconds, go back a track;
    // after that, restart the current one. Measured within the track, not
    // within the file: a chapter that begins forty minutes in is at second
    // zero of itself when it starts.
    if (position > const Duration(seconds: 4)) {
      await seek(Duration.zero);
      return;
    }
    _dropRepeatOne();
    _queue = _queue.back();
    await _loadCurrent(autoPlay: true);
  }

  Future<void> jumpTo(int orderIndex) async {
    _dropRepeatOne();
    _queue = _queue.jumpToOrderIndex(orderIndex);
    await _loadCurrent(autoPlay: true, chosenByUser: true);
  }

  Future<void> seek(Duration position) async {
    final clamped = position < Duration.zero ? Duration.zero : position;
    await _engine.seek(clamped + _clipStart);
  }

  /// Seeks by a relative amount, clamped to the track. Used by media keys.
  Future<void> seekBy(Duration delta) async {
    // [position] and not the engine's: [seek] adds the clip offset back on, so
    // starting from the file position would apply it twice and send a media
    // key press for +10 seconds an hour into the recording.
    final target = position + delta;
    await seek(target < Duration.zero ? Duration.zero : target);
  }

  // ------------------------------------------------------------ queue edits

  void playNext(Track track) {
    _trackCache[track.id] = track;
    _queue = _queue.playNext(
      QueueItem(
        trackId: track.id,
        artist: track.artist,
        playCount: track.playCount,
      ),
    );
    notifyListeners();
  }

  void addToQueue(Track track) {
    _trackCache[track.id] = track;
    _queue = _queue.append(
      QueueItem(
        trackId: track.id,
        artist: track.artist,
        playCount: track.playCount,
      ),
    );
    notifyListeners();
  }

  void removeFromQueue(int orderIndex) {
    _queue = _queue.removeAt(orderIndex);
    notifyListeners();
  }

  /// Tracks in the current queue, in playback order.
  List<Track> get queuedTracks => [
        for (final item in _queue.ordered)
          if (_trackCache[item.trackId] != null) _trackCache[item.trackId]!,
      ];

  final Map<String, Track> _trackCache = {};

  // ----------------------------------------------------------------- modes

  void cycleRepeat() {
    final mode = _queue.repeat.next;
    _queue = _queue.withRepeat(mode);
    _settings.update((current) => current.copyWith(repeat: mode));
    notifyListeners();
  }

  /// Like Spotify: repeating the track lasts only until the user moves to
  /// another one, then it falls back to repeating the queue.
  ///
  /// Every way of changing track goes through here: the skip buttons, the
  /// media keys (which call [next] and [previous]), the queue and any list
  /// ([playAll]).
  void _dropRepeatOne() {
    if (_queue.repeat != RepeatMode.one) return;
    _queue = _queue.withRepeat(RepeatMode.all);
    _settings.update((current) => current.copyWith(repeat: RepeatMode.all));
    // The load that follows notifies too, but only once it gets its turn in
    // the load chain; the button should change the moment it is pressed.
    notifyListeners();
  }

  void setShuffle(ShuffleMode mode) {
    _queue = _queue.withShuffle(mode);
    _settings.update((current) => current.copyWith(shuffle: mode));
    notifyListeners();
  }

  /// Convenience for the toolbar button: off <-> the user's last shuffle mode.
  void toggleShuffle() =>
      setShuffle(_queue.shuffle.isOn ? ShuffleMode.off : ShuffleMode.random);

  // --------------------------------------------------------------- audio

  Future<void> setVolume(double slider) async {
    final clamped = slider.clamp(0.0, 1.0);
    _settings.update((current) => current.copyWith(volume: clamped));
    await _applyAmplitude();
    notifyListeners();
  }

  /// The level the engine is actually given: the slider, times whatever the
  /// track that is loaded needs to sit at everyone else's level.
  ///
  /// One place rather than at each of the four call sites, because the two
  /// gains multiply and forgetting one of them somewhere is a volume that
  /// jumps when an unrelated setting is touched.
  double get _amplitude {
    final settings = _settings.value;
    return settings.volumeCurve.amplitudeFor(settings.volume) *
        Loudness.amplitudeFor(loudnessGainDb);
  }

  Future<void> _applyAmplitude() => _engine.setAmplitude(_amplitude);

  /// The loudness match for the track that is loaded, in decibels.
  ///
  /// Zero unless the match is on, the file has been measured, and the boost it
  /// asks for fits under the file's own peak — see [Loudness]. Zero is also
  /// what every track gets on a build that cannot measure anything, which is
  /// why the realtime filter is still there behind the same switch.
  double get loudnessGainDb {
    if (!_settings.value.normalizeLoudness) return 0;
    final audio = _currentTrack?.audio;
    if (audio == null) return 0;
    return Loudness.safeGainDbFor(
          measuredLufs: audio.loudnessLufs,
          peak: audio.peak,
        ) ??
        0;
  }

  /// Adjusts volume by a step, for keyboard and media-key control.
  Future<void> nudgeVolume(double delta) =>
      setVolume((_settings.value.volume + delta).clamp(0.0, 1.0));

  Future<void> setVolumeCurveRange(double decibels) async {
    _settings.update((current) => current.copyWith(volumeRangeDb: decibels));
    await _applyAmplitude();
    notifyListeners();
  }

  Future<void> setEqualizer(EqualizerSettings equalizer) async {
    _settings.update((current) => current.copyWith(equalizer: equalizer));
    await _applyDsp();
  }

  Future<void> setTempo(TempoSettings tempo) async {
    _settings.update((current) => current.copyWith(tempo: tempo));
    await _applyDsp();
  }

  /// Sets the reverb, coalescing bursts of changes.
  ///
  /// Every other effect is applied on the spot, but the reverb cannot be:
  /// changing it rewrites mpv's filter chain, which restarts the convolver and
  /// drops whatever tail it was in the middle of — a soft thud, once per frame
  /// of a slider drag. mpv's `af-command` would let the balance move inside
  /// the running graph instead, but it reports failure against this build for
  /// every filter and command tried, and a control that silently does nothing
  /// is worse than one that clicks.
  ///
  /// So the state updates immediately — the sliders stay live under the
  /// finger — and the engine sees the first change at once and then at most
  /// one every [_reverbInterval], with the value the drag finished on always
  /// applied last.
  Future<void> setReverb(ReverbSettings reverb) async {
    _settings.update((current) => current.copyWith(reverb: reverb));
    notifyListeners();

    if (_reverbPending != null) {
      // A burst is already in flight; the timer will pick up the new value.
      _reverbPending = reverb;
      return;
    }
    _reverbPending = reverb;
    await _applyDsp();
    _reverbTimer = Timer(_reverbInterval, _flushReverb);
  }

  /// Applies whatever the reverb ended up as, if it moved during the interval.
  void _flushReverb() {
    final pending = _reverbPending;
    _reverbPending = null;
    if (pending == null) return;
    if (pending == _settings.value.reverb && _appliedReverb == pending) return;
    unawaited(setReverb(_settings.value.reverb));
  }

  /// How often the reverb may be pushed to the engine during a drag.
  ///
  /// Short enough that the sound follows the slider, long enough that the
  /// convolver is not restarted sixty times a second.
  static const Duration _reverbInterval = Duration(milliseconds: 140);

  Timer? _reverbTimer;
  ReverbSettings? _reverbPending;
  ReverbSettings? _appliedReverb;

  /// Hands the engine the whole DSP state.
  ///
  /// All of it every time, because the equaliser, the speed, the pitch and the
  /// reverb share mpv's filter chain and speed property: there is no way to
  /// write one without restating the others.
  Future<void> _applyDsp() async {
    final settings = _settings.value;
    _appliedReverb = settings.reverb;
    await _engine.setDsp(
      equalizer: settings.equalizerOrFlat,
      tempo: settings.tempo,
      reverb: settings.reverb,
      normalizeLoudness: settings.normalizeLoudness,
    );
    notifyListeners();
  }

  // -------------------------------------------------------------- internal

  /// Loads whatever the queue is pointing at.
  ///
  /// [chosenByUser] separates "the listener clicked this exact track" from
  /// "the queue moved on by itself", and the two want opposite handling when
  /// the track cannot be played:
  ///
  ///  * A track someone picked is reported by name and playback stops there.
  ///    Silently moving on and starting a different song means the message on
  ///    screen names one track, the click was on a second, and the sound
  ///    coming out is a third.
  ///  * A track the queue reached on its own is stepped over, and the whole
  ///    run of skips is reported once at the end.
  /// Serialises loads, so only one is ever in the engine at a time.
  ///
  /// Loading a track is asynchronous, and nothing above stops a second load
  /// starting while the first is still going: two taps on *next*, a click on a
  /// row while the queue is already changing tracks, a track ending as the
  /// user picks something else. Each call used to set [_currentTrack] and then
  /// race the other to the engine, and the two races were resolved
  /// independently — so the fields could describe one track while the engine
  /// finished opening the other's file.
  ///
  /// That is the state the player got stuck in: audio playing, the bar naming
  /// a different song and its artist, and the position stuck at zero, because
  /// [position] subtracts the clip offset belonging to the track that won the
  /// fields from the playhead of the file that won the engine. For a chapter
  /// starting forty minutes into a compilation that subtraction is negative
  /// for the whole track, and negative clamps to zero — forever, since nothing
  /// ever corrects it.
  ///
  /// So loads queue behind one another, and a load that has been superseded by
  /// the time its turn comes is dropped rather than run. Queueing rather than
  /// cancelling matters: cancelling still leaves the engine holding whatever
  /// the abandoned load had already opened.
  Future<void> _loadChain = Future<void>.value();

  /// Which load is the current one. Anything older is stale by definition.
  int _loadGeneration = 0;

  Future<void> _loadCurrent({
    required bool autoPlay,
    bool chosenByUser = false,
  }) {
    final generation = ++_loadGeneration;
    final queued = _loadChain.then(
      (_) => _runLoad(
        generation,
        autoPlay: autoPlay,
        chosenByUser: chosenByUser,
      ),
    );
    // One failed load must not poison every later one, so the chain itself
    // only ever carries "the previous attempt has finished".
    _loadChain = queued.then((_) {}, onError: (Object _) {});
    return queued;
  }

  /// Loads whatever the queue points at *now*, if this attempt is still the
  /// current one.
  ///
  /// Called directly rather than through [_loadCurrent] by the skip path,
  /// which is already running inside the chain: queueing behind itself would
  /// wait for a future that cannot complete until it returns.
  Future<void> _runLoad(
    int generation, {
    required bool autoPlay,
    bool chosenByUser = false,
  }) async {
    // Overtaken while it waited its turn. The newer load is queued right
    // behind this one and describes what the user actually asked for.
    if (generation != _loadGeneration) return;

    final trackId = _queue.currentTrackId;
    if (trackId == null) {
      _currentTrack = null;
      notifyListeners();
      return;
    }

    // The library decides what is on disk, not the cache. The cache holds the
    // copy the queue was built from, and for anything downloaded since then
    // that copy still says there is no file — which reported a track that had
    // just finished downloading as never downloaded, and queued it again.
    final track = _library.track(trackId) ?? _trackCache[trackId];
    if (track == null) {
      log.warn(_tag, 'queued track $trackId is gone; skipping');
      await _skipUnplayable();
      return;
    }
    _trackCache[trackId] = track;
    _currentTrack = track;
    _playCounted = false;
    _clipStart = track.audio?.clipStart ?? Duration.zero;
    _clipEnd = track.audio?.clipEnd;
    notifyListeners();

    // "Never downloaded" and "the file went missing" are different problems
    // with different remedies, and telling someone their file is gone when it
    // was never there sends them hunting for nothing.
    if (track.audio == null) {
      _onNeedsDownload?.call(track);
      await _cannotPlay(
        PlaybackFailure.notDownloaded(title: track.title),
        chosenByUser: chosenByUser,
      );
      return;
    }

    final path = _library.audioPath(track);
    if (path == null) {
      await _cannotPlay(
        PlaybackFailure.fileMissing(title: track.title),
        chosenByUser: chosenByUser,
      );
      return;
    }

    _switching = true;
    try {
      await _engine.load(path, startAt: _clipStart, title: track.title);
      // Between opening the file and starting it: [_amplitude] reads the
      // current track, which is now this one, and nothing has come out of the
      // speakers yet — so the first buffer is already at the right level
      // rather than a moment of the previous track's correction.
      await _applyAmplitude();
      // A newer load was asked for while this file was opening. It runs next
      // and will replace what the engine now holds; starting playback here
      // would put a moment of the wrong song out of the speakers first.
      if (generation != _loadGeneration) return;
      if (autoPlay) await _engine.play();
    } on XPlayFailure catch (failure) {
      if (generation != _loadGeneration) return;
      await _cannotPlay(failure, chosenByUser: chosenByUser);
      return;
    } finally {
      _switching = false;
    }

    // A track is playing again, so the run of skips is over and the guard
    // against an all-unplayable queue starts fresh.
    _unplayableStreak = 0;
    _flushSkips();
  }

  /// Deals with a track that will not play.
  Future<void> _cannotPlay(
    XPlayFailure failure, {
    required bool chosenByUser,
  }) async {
    if (chosenByUser) {
      _report(failure);
      await _stopPlayback();
      return;
    }
    _skipped.add(failure);
    await _skipUnplayable();
  }

  /// Failures gathered while stepping past tracks the queue reached on its own.
  final List<XPlayFailure> _skipped = [];

  /// Reports the run of skips as a single message, then forgets it.
  void _flushSkips() {
    if (_skipped.isEmpty) return;
    final failures = List<XPlayFailure>.of(_skipped);
    _skipped.clear();
    _report(
      failures.length == 1
          ? failures.first
          : PlaybackFailure.severalSkipped(count: failures.length),
    );
  }

  /// Moves past a track that cannot be played.
  ///
  /// Stops rather than looping when nothing in the queue is playable, which is
  /// what happens if a whole folder went missing.
  Future<void> _skipUnplayable() async {
    if (_unplayableStreak >= _queue.length || _queue.length == 0) {
      _unplayableStreak = 0;
      await _stopPlayback();
      _flushSkips();
      return;
    }
    _unplayableStreak++;
    _queue = _queue.advance(manual: true);
    // Direct, not chained: this already runs inside the chain, and a fresh
    // generation so the step forward counts as the current intent.
    await _runLoad(++_loadGeneration, autoPlay: true);
  }

  /// Stops and clears what was loaded.
  ///
  /// Clearing the current track matters as much as stopping: leaving it set
  /// makes the player bar advertise something that is not playing and cannot
  /// play, which is how a failed track appeared to be loaded and running.
  Future<void> _stopPlayback() async {
    _currentTrack = null;
    _clipStart = Duration.zero;
    _clipEnd = null;
    await _engine.stop();
    notifyListeners();
  }

  int _unplayableStreak = 0;

  void _onEngineStatus() {
    _engineStatus = _engine.status.value;
    _maybeCountPlay();
    _maybeEndClip();
    notifyListeners();
  }

  /// Ends a clipped track at its own boundary rather than the file's.
  ///
  /// Tracks split out of a long recording share one file, so the engine will
  /// happily play straight into the next song. This is what stops it.
  void _maybeEndClip() {
    final end = _clipEnd;
    if (end == null || _switching || !_engineStatus.isPlaying) return;
    if (_engineStatus.position < end) return;

    _clipEnd = null; // do not fire twice while the advance is in flight
    unawaited(_onCompleted(null));
  }

  /// Counts a play once the track has been listened to properly.
  ///
  /// Half the track or thirty seconds, whichever comes first — the same rule
  /// scrobblers use, and it keeps "most played" meaningful instead of counting
  /// every accidental skip.
  void _maybeCountPlay() {
    if (_playCounted || _currentTrack == null) return;
    final total = duration;
    if (total <= Duration.zero) return;

    final threshold = total ~/ 2 < const Duration(seconds: 30)
        ? total ~/ 2
        : const Duration(seconds: 30);
    // Within the track: a chapter starting forty minutes into a recording is
    // already past any threshold measured against the file, so every one of
    // them would be counted as played the moment it loaded.
    if (position < threshold) return;

    _playCounted = true;
    _library.recordPlay(_currentTrack!.id);
    _unplayableStreak = 0;
  }

  Future<void> _onCompleted(void _) async {
    if (_switching) return;

    if (_queue.repeat == RepeatMode.one) {
      // Track coordinates, not file coordinates — see [togglePlayPause].
      await seek(Duration.zero);
      // Repeating a clip means its end boundary has to be armed again; it was
      // cleared when the track reached it.
      _clipEnd = _currentTrack?.audio?.clipEnd;
      await _engine.play();
      _playCounted = false;
      return;
    }

    _queue = _queue.advance();
    await _loadCurrent(autoPlay: true);
  }

  void _onEngineError(XPlayFailure failure) => _report(failure);

  void _report(XPlayFailure failure) {
    log.failure(_tag, failure);
    lastFailure.value = failure;
  }

  bool _disposed = false;

  @override
  void dispose() {
    // Idempotent: this controller is owned by [AppServices] and also handed to
    // a `ChangeNotifierProvider`, and both dispose what they hold.
    if (_disposed) return;
    _disposed = true;
    _engine.status.removeListener(_onEngineStatus);
    _reverbTimer?.cancel();
    unawaited(_completionSubscription?.cancel());
    unawaited(_errorSubscription?.cancel());
    lastFailure.dispose();
    super.dispose();
  }
}
