import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/sources/youtube_sabr.dart';

/// Writes a UMP part header the way the server does.
///
/// Only the one-byte and two-byte forms are needed to build fixtures; the
/// reader's handling of the longer forms is checked directly instead.
void _umpVarint(BytesBuilder out, int value) {
  if (value < 128) {
    out.addByte(value);
  } else if (value < 16384) {
    out.addByte(0x80 | (value & 0x3F));
    out.addByte(value >> 6);
  } else {
    // Five-byte form: a marker then a little-endian uint32.
    out.addByte(0xF0);
    final b = ByteData(4)..setUint32(0, value, Endian.little);
    out.add(b.buffer.asUint8List());
  }
}

Uint8List _ump(List<(int type, List<int> payload)> parts) {
  final out = BytesBuilder();
  for (final (type, payload) in parts) {
    _umpVarint(out, type);
    _umpVarint(out, payload.length);
    out.add(payload);
  }
  return out.toBytes();
}

/// A MediaHeader carrying only what the reader looks at.
Uint8List _mediaHeader({
  required int id,
  required int itag,
  required int start,
  int lastModified = 111,
  bool init = false,
  int? durationMs,
  ({int start, int duration, int scale})? timeRange,
}) {
  final w = ProtoWriter()
    ..varint(1, id)
    ..varint(3, itag)
    ..varint(4, lastModified)
    ..varint(6, start)
    ..varint(8, init ? 1 : 0);
  if (durationMs != null) w.varint(10, durationMs);
  if (timeRange != null) {
    w.message(
        15,
        ProtoWriter()
          ..varint(1, timeRange.start)
          ..varint(2, timeRange.duration)
          ..varint(3, timeRange.scale));
  }
  return w.toBytes();
}

Uint8List _media(int headerId, List<int> bytes) =>
    Uint8List.fromList([headerId, ...bytes]);

void main() {
  group('protobuf', () {
    test('round-trips a varint field', () {
      final bytes = (ProtoWriter()..varint(3, 300)).toBytes();
      expect(protoVarint(protoFields(bytes), 3), 300);
    });

    test('round-trips a length-delimited field', () {
      final bytes = (ProtoWriter()..bytes(9, const [1, 2, 3])).toBytes();
      expect(protoBytes(protoFields(bytes), 9), orderedEquals([1, 2, 3]));
    });

    test('encodes multi-byte varints the way the wire expects', () {
      // 300 is 0xAC 0x02: seven bits per byte, low group first.
      final bytes = (ProtoWriter()..varint(1, 300)).toBytes();
      expect(bytes, orderedEquals([0x08, 0xAC, 0x02]));
    });

    test('nests messages', () {
      final inner = ProtoWriter()..varint(1, 251);
      final outer = (ProtoWriter()..message(16, inner)).toBytes();
      final nested = protoBytes(protoFields(outer), 16);
      expect(protoVarint(protoFields(nested!), 1), 251);
    });

    test('stops at a truncated field instead of throwing', () {
      final full = (ProtoWriter()
            ..varint(1, 7)
            ..bytes(2, List.filled(40, 0)))
          .toBytes();
      final cut = Uint8List.sublistView(full, 0, full.length - 10);
      final fields = protoFields(cut);
      // The intact field survives; the truncated one is dropped.
      expect(protoVarint(fields, 1), 7);
      expect(protoBytes(fields, 2), isNull);
    });

    test('returns null for a field that is not there', () {
      expect(protoVarint(protoFields(Uint8List(0)), 4), isNull);
      expect(protoBytes(protoFields(Uint8List(0)), 4), isNull);
    });
  });

  group('UMP framing', () {
    test('splits parts', () {
      final body = _ump([
        (20, [1, 2, 3]),
        (21, [4, 5]),
      ]);
      final parts = umpParts(body);
      expect(parts.map((p) => p.type), [20, 21]);
      expect(parts[0].payload, orderedEquals([1, 2, 3]));
      expect(parts[1].payload, orderedEquals([4, 5]));
    });

    test('reads a part larger than a single-byte length', () {
      final payload = List.filled(5000, 7);
      final parts = umpParts(_ump([(21, payload)]));
      expect(parts, hasLength(1));
      expect(parts.single.payload, hasLength(5000));
    });

    test('stops cleanly when the body is cut short', () {
      final body = _ump([
        (21, List.filled(100, 1)),
      ]);
      final cut = Uint8List.sublistView(body, 0, body.length - 40);
      expect(umpParts(cut), isEmpty);
    });

    test('reads an empty body as no parts', () {
      expect(umpParts(Uint8List(0)), isEmpty);
    });
  });

  group('reading a response', () {
    test('keeps only the itag asked for', () {
      final body = _ump([
        (20, _mediaHeader(id: 0, itag: 251, start: 0)),
        (20, _mediaHeader(id: 1, itag: 136, start: 0)),
        (21, _media(0, [1, 2, 3, 4])),
        (21, _media(1, [9, 9, 9, 9])),
      ]);
      final answer = readSabrResponse(body, itag: 251);
      expect(answer.chunks, hasLength(1));
      expect(answer.chunks.single.bytes, orderedEquals([1, 2, 3, 4]));
    });

    test('places consecutive media parts after one another', () {
      final body = _ump([
        (20, _mediaHeader(id: 0, itag: 251, start: 1000)),
        (21, _media(0, [1, 2, 3])),
        (21, _media(0, [4, 5, 6])),
      ]);
      final answer = readSabrResponse(body, itag: 251);
      expect(answer.chunks.map((c) => c.start), [1000, 1003]);
    });

    test('reports the format so a later request can quote it back', () {
      final body = _ump([
        (
          42,
          (ProtoWriter()
                ..message(
                    2,
                    ProtoWriter()
                      ..varint(1, 251)
                      ..varint(2, 987654))
                ..varint(3, 4207361))
              .toBytes()
        ),
      ]);
      final answer = readSabrResponse(body, itag: 251);
      expect(answer.format?.itag, 251);
      expect(answer.format?.lastModified, 987654);
      expect(answer.durationMs, 4207361);
    });

    test('takes the served-until time from the segment timeline', () {
      final body = _ump([
        (
          20,
          _mediaHeader(
            id: 0,
            itag: 251,
            start: 0,
            durationMs: 10000,
            timeRange: (start: 10001, duration: 10000, scale: 1000),
          )
        ),
        (21, _media(0, [1])),
      ]);
      expect(readSabrResponse(body, itag: 251).servedUntilMs, 20001);
    });

    test('ignores the init segment when learning a segment length', () {
      final body = _ump([
        (20, _mediaHeader(id: 0, itag: 251, start: 0, init: true, durationMs: 22272)),
        (20, _mediaHeader(id: 1, itag: 251, start: 7741, durationMs: 16172)),
      ]);
      expect(readSabrResponse(body, itag: 251).segmentMs, 16172);
    });

    test('surfaces a refusal', () {
      final body = _ump([
        (44, 'sabr.malformed_config'.codeUnits),
      ]);
      expect(readSabrResponse(body, itag: 251).error, contains('sabr.'));
    });

    // The part that says why a transfer stops around a megabyte. It was being
    // scanned for the text "sabr." like an error message, which a two-byte
    // protobuf never contains, so the one statement the server makes about the
    // proof of origin was read as nothing at all.
    group('the stream protection status', () {
      test('is read as a status rather than as text', () {
        final body = _ump([
          (58, (ProtoWriter()..varint(1, 3)).toBytes()),
        ]);
        expect(
          readSabrResponse(body, itag: 251).protection,
          SabrProtection.required,
        );
      });

      test('reads the healthy and catching-up states too', () {
        for (final (wire, expected) in [
          (1, SabrProtection.ok),
          (2, SabrProtection.pending),
        ]) {
          final body = _ump([(58, (ProtoWriter()..varint(1, wire)).toBytes())]);
          expect(readSabrResponse(body, itag: 251).protection, expected);
        }
      });

      // A single answer may carry the transition. Where it ended up is what
      // decides whether asking again is worth anything.
      test('takes the last status in the answer', () {
        final body = _ump([
          (58, (ProtoWriter()..varint(1, 2)).toBytes()),
          (58, (ProtoWriter()..varint(1, 3)).toBytes()),
        ]);
        expect(
          readSabrResponse(body, itag: 251).protection,
          SabrProtection.required,
        );
      });

      test('is absent when the server did not say', () {
        final body = _ump([
          (20, _mediaHeader(id: 0, itag: 251, start: 0)),
          (21, _media(0, [1, 2, 3])),
        ]);
        expect(readSabrResponse(body, itag: 251).protection, isNull);
      });

      // An unfamiliar value must not be read as one of the known ones — least
      // of all as `required`, which ends a download.
      test('ignores a status it does not recognise', () {
        final body = _ump([
          (58, (ProtoWriter()..varint(1, 99)).toBytes()),
        ]);
        expect(readSabrResponse(body, itag: 251).protection, isNull);
      });
    });
  });

  group('assembling', () {
    test('emits chunks that arrive in order', () {
      final a = SabrAssembler();
      expect(a.add(SabrChunk(0, Uint8List(0))), isEmpty);
      final first = a.add(SabrChunk(0, Uint8List.fromList([1, 2, 3])));
      expect(first.single, orderedEquals([1, 2, 3]));
      expect(a.contiguous, 3);
    });

    test('holds a chunk past a hole until the hole is filled', () {
      final a = SabrAssembler();
      expect(a.add(SabrChunk(10, Uint8List.fromList([9, 9]))), isEmpty);
      expect(a.contiguous, 0);
      expect(a.spans, 1);

      final ready = a.add(SabrChunk(0, Uint8List.fromList(List.filled(10, 1))));
      expect(ready, hasLength(2));
      expect(a.contiguous, 12);
    });

    test('trims a chunk that straddles the front', () {
      final a = SabrAssembler();
      a.add(SabrChunk(0, Uint8List.fromList([1, 2, 3, 4])));
      expect(a.contiguous, 4);

      // Starts behind the front and runs past it: only the tail is new.
      final ready = a.add(SabrChunk(2, Uint8List.fromList([3, 4, 5, 6])));
      expect(ready.single, orderedEquals([5, 6]));
      expect(a.contiguous, 6);
    });

    test('ignores a chunk wholly behind the front', () {
      final a = SabrAssembler();
      a.add(SabrChunk(0, Uint8List.fromList([1, 2, 3, 4])));
      expect(a.add(SabrChunk(0, Uint8List.fromList([1, 2]))), isEmpty);
      expect(a.contiguous, 4);
    });

    test('does not double-count a repeated chunk', () {
      final a = SabrAssembler();
      a.add(SabrChunk(4, Uint8List.fromList([5, 6])));
      a.add(SabrChunk(4, Uint8List.fromList([5, 6])));
      expect(a.spans, 1);
      a.add(SabrChunk(0, Uint8List.fromList([1, 2, 3, 4])));
      expect(a.contiguous, 6);
    });
  });

  group('seeking', () {
    test('aims at the edge of what is held', () {
      final seek = sabrSeekFor(
        have: 500,
        totalBytes: 1000,
        durationMs: 60000,
        segmentMs: 10000,
      );
      expect(seek, 30000);
    });

    test('pulls back a little further on each stalled attempt', () {
      int at(int attempt) => sabrSeekFor(
            have: 500,
            totalBytes: 1000,
            durationMs: 60000,
            segmentMs: 10000,
            attempt: attempt,
          );
      expect(at(1), 25000);
      expect(at(2), 20000);
      expect(at(1), greaterThan(at(2)));
    });

    test('never asks for a negative time or past the end', () {
      expect(
        sabrSeekFor(
            have: 0,
            totalBytes: 1000,
            durationMs: 60000,
            segmentMs: 10000,
            attempt: 5),
        0,
      );
      expect(
        sabrSeekFor(
            have: 2000, totalBytes: 1000, durationMs: 60000, segmentMs: 1),
        60000,
      );
    });

    test('is zero when nothing is known about the stream', () {
      expect(
        sabrSeekFor(
            have: 10, totalBytes: 0, durationMs: 0, segmentMs: 0),
        0,
      );
    });
  });

  group('the session store', () {
    final session = SabrSession(
      playbackUrl: 'https://example.invalid/videoplayback',
      ustreamerConfig: Uint8List.fromList(const [1]),
      streamerContext: Uint8List.fromList(const [2]),
    );

    test('hands back what it was given', () {
      final store = SabrSessionStore()..put('abc', session);
      expect(store.forVideo('abc'), same(session));
      expect(store.count, 1);
    });

    test('knows nothing about another video', () {
      final store = SabrSessionStore()..put('abc', session);
      expect(store.forVideo('xyz'), isNull);
    });

    test('drops a session once it has aged out', () {
      final store = SabrSessionStore(life: Duration.zero)..put('abc', session);
      expect(store.forVideo('abc'), isNull);
      expect(store.count, 0);
    });

    test('forgets one that turned out not to work', () {
      final store = SabrSessionStore()..put('abc', session);
      store.forget('abc');
      expect(store.forVideo('abc'), isNull);
    });
  });
}
