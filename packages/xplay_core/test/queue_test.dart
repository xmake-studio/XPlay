import 'dart:math';

import 'package:test/test.dart';
import 'package:xplay_core/xplay_core.dart';

List<QueueItem> _items(int count, {String artistPattern = 'artist'}) => [
      for (var i = 0; i < count; i++)
        QueueItem(
          trackId: 't$i',
          artist: artistPattern == 'artist' ? 'artist$i' : artistPattern,
          playCount: i,
        ),
    ];

void main() {
  group('PlayQueue navigation', () {
    test('advances through the queue in order', () {
      var queue = PlayQueue.of(_items(3));
      expect(queue.currentTrackId, 't0');
      queue = queue.advance();
      expect(queue.currentTrackId, 't1');
      queue = queue.advance();
      expect(queue.currentTrackId, 't2');
    });

    test('stops at the end when repeat is off', () {
      var queue = PlayQueue.of(_items(2)).jumpToOrderIndex(1);
      expect(queue.hasNext, isFalse);
      queue = queue.advance();
      expect(queue.currentTrackId, 't1');
    });

    test('wraps to the start when repeating the queue', () {
      var queue = PlayQueue.of(_items(2), repeat: RepeatMode.all)
          .jumpToOrderIndex(1);
      expect(queue.hasNext, isTrue);
      queue = queue.advance();
      expect(queue.currentTrackId, 't0');
    });

    test('repeat-one holds position on natural end but not on skip', () {
      final queue = PlayQueue.of(_items(3), repeat: RepeatMode.one);
      expect(queue.advance().currentTrackId, 't0');
      expect(queue.advance(manual: true).currentTrackId, 't1');
    });

    test('back steps to the previous track and floors at the first', () {
      final queue = PlayQueue.of(_items(3)).jumpToOrderIndex(2);
      expect(queue.back().currentTrackId, 't1');
      expect(queue.back().back().back().currentTrackId, 't0');
    });

    test('back wraps to the end when repeating the queue', () {
      final queue = PlayQueue.of(_items(3), repeat: RepeatMode.all);
      expect(queue.back().currentTrackId, 't2');
    });
  });

  group('PlayQueue editing', () {
    test('playNext inserts directly after the current track', () {
      final queue = PlayQueue.of(_items(3))
          .playNext(const QueueItem(trackId: 'inserted'));
      expect(queue.advance().currentTrackId, 'inserted');
    });

    test('append adds to the end', () {
      final queue =
          PlayQueue.of(_items(2)).append(const QueueItem(trackId: 'last'));
      expect(queue.ordered.last.trackId, 'last');
    });

    test('removeAt keeps the current track playing', () {
      var queue = PlayQueue.of(_items(4)).jumpToOrderIndex(2);
      expect(queue.currentTrackId, 't2');
      queue = queue.removeAt(0);
      expect(queue.currentTrackId, 't2');
      expect(queue.length, 3);
    });

    test('removing the last item while it plays steps back', () {
      var queue = PlayQueue.of(_items(2)).jumpToOrderIndex(1);
      queue = queue.removeAt(1);
      expect(queue.length, 1);
      expect(queue.currentTrackId, 't0');
    });
  });

  group('shuffle', () {
    test('keeps every track exactly once', () {
      for (final mode in ShuffleMode.values) {
        final order = PlayQueue.buildOrder(_items(50), mode, random: Random(7));
        expect(order.toSet().length, 50, reason: '$mode dropped items');
        expect(order.length, 50, reason: '$mode duplicated items');
      }
    });

    test('turning shuffle on keeps the current track playing', () {
      final queue = PlayQueue.of(_items(20)).jumpToOrderIndex(7);
      final shuffled =
          queue.withShuffle(ShuffleMode.random, random: Random(3));
      expect(shuffled.currentTrackId, queue.currentTrackId);
    });

    test('turning shuffle off restores source order', () {
      final queue = PlayQueue.of(_items(10))
          .withShuffle(ShuffleMode.random, random: Random(1))
          .withShuffle(ShuffleMode.off);
      expect(
        queue.ordered.map((item) => item.trackId).toList(),
        [for (var i = 0; i < 10; i++) 't$i'],
      );
    });

    test('smart shuffle separates tracks by the same artist', () {
      // Four artists, ten tracks each. A plain shuffle would routinely place
      // the same artist back to back; the spread shuffle should almost never.
      final items = <QueueItem>[
        for (var artist = 0; artist < 4; artist++)
          for (var track = 0; track < 10; track++)
            QueueItem(trackId: 'a$artist-t$track', artist: 'artist$artist'),
      ];
      final order =
          PlayQueue.buildOrder(items, ShuffleMode.spread, random: Random(42));

      var adjacent = 0;
      for (var i = 1; i < order.length; i++) {
        if (items[order[i]].artist == items[order[i - 1]].artist) adjacent++;
      }
      expect(adjacent, lessThanOrEqualTo(2), reason: 'artists clustered');
    });

    test('rediscover shuffle front-loads rarely played tracks', () {
      // playCount == index, so low indices are the least played.
      final items = _items(100);
      const runs = 25;

      double averageOpeningPlayCount(ShuffleMode mode) {
        var total = 0;
        for (var run = 0; run < runs; run++) {
          final order =
              PlayQueue.buildOrder(items, mode, random: Random(run));
          for (final index in order.take(25)) {
            total += items[index].playCount;
          }
        }
        return total / (runs * 25);
      }

      final rediscover = averageOpeningPlayCount(ShuffleMode.leastPlayed);
      final uniform = averageOpeningPlayCount(ShuffleMode.random);

      // Compared against a uniform shuffle measured the same way, rather than
      // a hard-coded number: this asserts the property we actually care about
      // and does not break when the weighting is retuned.
      expect(
        rediscover,
        lessThan(uniform * 0.75),
        reason: 'rediscover ($rediscover) should skew well below a plain '
            'shuffle ($uniform)',
      );
      // It stays a shuffle, not a sort: the opening stretch must not simply be
      // the 25 least played tracks in order.
      expect(rediscover, greaterThan(12));
    });
  });
}
