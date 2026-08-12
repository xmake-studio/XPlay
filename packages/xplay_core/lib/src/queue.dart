import 'dart:math' as math;

import 'package:meta/meta.dart';

import 'playback_settings.dart';

/// The minimum a track must expose for the queue to order it.
///
/// Deliberately not [Track]: keeping the queue algorithms dependent on a tiny
/// interface makes them trivial to unit test with literals.
@immutable
class QueueItem {
  const QueueItem({
    required this.trackId,
    this.artist = '',
    this.playCount = 0,
  });

  final String trackId;
  final String artist;
  final int playCount;
}

/// An immutable playback queue.
///
/// Holds the source list once and a separate [order] of indices into it. That
/// separation is what makes toggling shuffle non-destructive: turning shuffle
/// off restores the original order, and the currently playing track stays
/// playing rather than jumping.
@immutable
class PlayQueue {
  const PlayQueue({
    required this.items,
    required this.order,
    required this.position,
    this.repeat = RepeatMode.off,
    this.shuffle = ShuffleMode.off,
  });

  const PlayQueue.empty()
      : items = const [],
        order = const [],
        position = -1,
        repeat = RepeatMode.off,
        shuffle = ShuffleMode.off;

  /// Tracks in the order they were added.
  final List<QueueItem> items;

  /// Indices into [items], in playback order.
  final List<int> order;

  /// Index into [order] of the current track, or -1 when nothing is loaded.
  final int position;

  final RepeatMode repeat;
  final ShuffleMode shuffle;

  bool get isEmpty => items.isEmpty;

  int get length => items.length;

  /// The currently playing item, or null.
  QueueItem? get current =>
      position < 0 || position >= order.length ? null : items[order[position]];

  String? get currentTrackId => current?.trackId;

  /// Items in playback order, for rendering the up-next list.
  List<QueueItem> get ordered => [for (final index in order) items[index]];

  /// Items that come after the current one, in playback order.
  List<QueueItem> get upNext => position < 0
      ? ordered
      : [for (final index in order.skip(position + 1)) items[index]];

  bool get hasNext =>
      repeat != RepeatMode.off || (position >= 0 && position < order.length - 1);

  bool get hasPrevious => position > 0 || repeat == RepeatMode.all;

  /// Builds a queue from [items], starting at [startIndex] in source order.
  static PlayQueue of(
    List<QueueItem> items, {
    int startIndex = 0,
    RepeatMode repeat = RepeatMode.off,
    ShuffleMode shuffle = ShuffleMode.off,
    math.Random? random,
  }) {
    if (items.isEmpty) return const PlayQueue.empty();
    final clampedStart = startIndex.clamp(0, items.length - 1);
    final order = buildOrder(
      items,
      shuffle,
      pinnedFirst: shuffle.isOn ? clampedStart : null,
      random: random,
    );
    return PlayQueue(
      items: items,
      order: order,
      position: shuffle.isOn ? 0 : order.indexOf(clampedStart),
      repeat: repeat,
      shuffle: shuffle,
    );
  }

  /// Advances one track, honouring [repeat].
  ///
  /// [RepeatMode.one] does not move: repeating a single track is handled by
  /// seeking to zero, so that pressing "next" still skips forward like a user
  /// expects. Use [advance] with `manual: true` for a button press.
  PlayQueue advance({bool manual = false}) {
    if (order.isEmpty) return this;
    if (repeat == RepeatMode.one && !manual) return this;
    if (position < order.length - 1) {
      return _at(position + 1);
    }
    return switch (repeat) {
      RepeatMode.all || RepeatMode.one => _at(0),
      RepeatMode.off => this,
    };
  }

  /// Steps back one track, wrapping when repeating the whole queue.
  PlayQueue back() {
    if (order.isEmpty) return this;
    if (position > 0) return _at(position - 1);
    if (repeat == RepeatMode.all) return _at(order.length - 1);
    return _at(0);
  }

  /// Jumps to a position in the *ordered* list, as shown in the up-next UI.
  PlayQueue jumpToOrderIndex(int index) =>
      order.isEmpty ? this : _at(index.clamp(0, order.length - 1));

  /// Jumps to a specific track id. Returns unchanged when not queued.
  PlayQueue jumpToTrack(String trackId) {
    final index =
        order.indexWhere((sourceIndex) => items[sourceIndex].trackId == trackId);
    return index < 0 ? this : _at(index);
  }

  /// Changes shuffle mode while keeping the current track playing.
  PlayQueue withShuffle(ShuffleMode mode, {math.Random? random}) {
    if (items.isEmpty) return copyWith(shuffle: mode);
    final currentSourceIndex = position >= 0 && position < order.length
        ? order[position]
        : null;
    final newOrder = buildOrder(
      items,
      mode,
      pinnedFirst: mode.isOn ? currentSourceIndex : null,
      random: random,
    );
    final newPosition = currentSourceIndex == null
        ? 0
        : newOrder.indexOf(currentSourceIndex);
    return PlayQueue(
      items: items,
      order: newOrder,
      position: newPosition < 0 ? 0 : newPosition,
      repeat: repeat,
      shuffle: mode,
    );
  }

  PlayQueue withRepeat(RepeatMode mode) => copyWith(repeat: mode);

  /// Inserts [item] directly after the current track.
  PlayQueue playNext(QueueItem item) {
    final newItems = [...items, item];
    final insertAt = position < 0 ? 0 : position + 1;
    final newOrder = [...order]..insert(insertAt, newItems.length - 1);
    return PlayQueue(
      items: newItems,
      order: newOrder,
      position: position,
      repeat: repeat,
      shuffle: shuffle,
    );
  }

  /// Appends [item] to the end of the queue.
  PlayQueue append(QueueItem item) => PlayQueue(
        items: [...items, item],
        order: [...order, items.length],
        position: position,
        repeat: repeat,
        shuffle: shuffle,
      );

  /// Removes the entry at [orderIndex] in playback order.
  PlayQueue removeAt(int orderIndex) {
    if (orderIndex < 0 || orderIndex >= order.length) return this;
    final removedSourceIndex = order[orderIndex];
    final newItems = [...items]..removeAt(removedSourceIndex);
    final newOrder = <int>[];
    for (var i = 0; i < order.length; i++) {
      if (i == orderIndex) continue;
      final sourceIndex = order[i];
      newOrder.add(
        sourceIndex > removedSourceIndex ? sourceIndex - 1 : sourceIndex,
      );
    }
    var newPosition = position;
    if (orderIndex < position) {
      newPosition -= 1;
    } else if (orderIndex == position && newPosition >= newOrder.length) {
      newPosition = newOrder.isEmpty ? -1 : newOrder.length - 1;
    }
    return PlayQueue(
      items: newItems,
      order: newOrder,
      position: newPosition,
      repeat: repeat,
      shuffle: shuffle,
    );
  }

  PlayQueue _at(int newPosition) => copyWith(position: newPosition);

  PlayQueue copyWith({
    List<QueueItem>? items,
    List<int>? order,
    int? position,
    RepeatMode? repeat,
    ShuffleMode? shuffle,
  }) =>
      PlayQueue(
        items: items ?? this.items,
        order: order ?? this.order,
        position: position ?? this.position,
        repeat: repeat ?? this.repeat,
        shuffle: shuffle ?? this.shuffle,
      );

  /// Produces the playback order for [mode].
  ///
  /// When [pinnedFirst] is given, that source index is placed at the front so
  /// switching shuffle on never interrupts what is currently playing.
  static List<int> buildOrder(
    List<QueueItem> items,
    ShuffleMode mode, {
    int? pinnedFirst,
    math.Random? random,
  }) {
    final rng = random ?? math.Random();
    final indices = List<int>.generate(items.length, (i) => i);

    List<int> result;
    switch (mode) {
      case ShuffleMode.off:
        return indices;
      case ShuffleMode.random:
        result = indices..shuffle(rng);
      case ShuffleMode.spread:
        result = _spreadByArtist(items, rng);
      case ShuffleMode.leastPlayed:
        result = _weightedByPlayCount(items, rng);
    }

    if (pinnedFirst != null) {
      result.remove(pinnedFirst);
      result.insert(0, pinnedFirst);
    }
    return result;
  }

  /// Random order that avoids putting the same artist back to back.
  ///
  /// Buckets by artist, then lays each bucket down at evenly spaced slots with
  /// a random phase. Large buckets are placed first so they get the cleanest
  /// spacing; collisions fall through to the nearest free slot.
  static List<int> _spreadByArtist(List<QueueItem> items, math.Random rng) {
    final buckets = <String, List<int>>{};
    for (var i = 0; i < items.length; i++) {
      final key = items[i].artist.trim().toLowerCase();
      buckets.putIfAbsent(key, () => <int>[]).add(i);
    }

    final total = items.length;
    final slots = List<int?>.filled(total, null);
    final ordered = buckets.values.toList()
      ..sort((a, b) => b.length.compareTo(a.length));

    for (final bucket in ordered) {
      bucket.shuffle(rng);
      final stride = total / bucket.length;
      final phase = rng.nextDouble() * stride;
      for (var k = 0; k < bucket.length; k++) {
        var slot = (phase + k * stride).floor() % total;
        // Linear probe to the next free slot.
        var probes = 0;
        while (slots[slot] != null && probes < total) {
          slot = (slot + 1) % total;
          probes++;
        }
        slots[slot] = bucket[k];
      }
    }

    return [
      for (final slot in slots)
        if (slot != null) slot,
    ];
  }

  /// Weighted sampling without replacement, favouring rarely played tracks.
  static List<int> _weightedByPlayCount(List<QueueItem> items, math.Random rng) {
    final pool = List<int>.generate(items.length, (i) => i);
    final weights = [
      for (final item in items) 1.0 / (item.playCount + 1),
    ];
    final result = <int>[];
    var totalWeight = weights.fold<double>(0, (sum, w) => sum + w);

    while (pool.isNotEmpty) {
      var target = rng.nextDouble() * totalWeight;
      var chosen = pool.length - 1;
      for (var i = 0; i < pool.length; i++) {
        target -= weights[pool[i]];
        if (target <= 0) {
          chosen = i;
          break;
        }
      }
      final index = pool.removeAt(chosen);
      totalWeight -= weights[index];
      result.add(index);
    }
    return result;
  }
}
