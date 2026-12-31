/// YouTube's SABR protocol: enough of it to copy one audio stream to disk.
///
/// ## Why this exists
///
/// Everything else the app can do is capped. From an address YouTube has
/// decided about, an ordinary progressive stream URL serves 1,048,576 bytes
/// and refuses the rest — and that budget is spent per *video, per address*,
/// not per URL or per identity. Smaller ranges, a fresh URL for every window
/// and a newly minted visitor id for every window were each measured against
/// it, and all three stop on the same byte. HLS escapes it but is only offered
/// for a minority of videos.
///
/// SABR is the protocol YouTube's own web player uses, and it is not capped —
/// but only when the request carries a proof of origin the player was issued.
/// The same SABR request without one stops at the same 1 MB as everything
/// else, which is how it was established that the budget follows the
/// attestation rather than the protocol.
///
/// With a real one attached, a request for a point 4,000 seconds into a
/// seventy-minute upload was answered with the bytes at offset 67,098,908 —
/// the whole file, at full speed, from the address that refuses byte 1,048,577
/// of the same audio by every other route.
///
/// ## What this file is and is not
///
/// It is the wire format: how to phrase a request, how to read the answer, and
/// how to walk a file from beginning to end. It is deliberately ignorant of
/// where the proof of origin comes from — that is [SabrSession], which the app
/// fills in from a browser that YouTube has already attested, because minting
/// one requires running Google's own attestation code and no amount of Dart
/// substitutes for it.
///
/// ## How the shapes below were established
///
/// Not from a specification — there is not one. A real request was captured
/// from a signed-in player, decoded field by field, and each field's meaning
/// confirmed by changing it and watching what came back. The field numbers in
/// [_Request] and [_ClientAbrState] are the ones that were observed on the
/// wire and then verified to do what their names say. Where a number is not
/// verified it is not here.
library;

import 'dart:typed_data';

// ------------------------------------------------------------------ protobuf

/// A protobuf writer, cut down to the two wire types this protocol needs.
class ProtoWriter {
  final BytesBuilder _out = BytesBuilder();

  void _varint(int value) {
    var v = value;
    while (v > 0x7F) {
      _out.addByte((v & 0x7F) | 0x80);
      v >>= 7;
    }
    _out.addByte(v);
  }

  void varint(int field, int value) {
    _varint((field << 3) | 0);
    _varint(value);
  }

  void bytes(int field, List<int> value) {
    _varint((field << 3) | 2);
    _varint(value.length);
    _out.add(value);
  }

  void message(int field, ProtoWriter inner) => bytes(field, inner.toBytes());

  /// Re-emits a field exactly as [protoFields] read it.
  void field(ProtoField f) {
    switch (f.wire) {
      case 0:
        varint(f.number, f.varint ?? 0);
      case 2:
        bytes(f.number, f.bytes ?? Uint8List(0));
      default:
        _varint((f.number << 3) | f.wire);
        _out.add(f.bytes ?? Uint8List(0));
    }
  }

  Uint8List toBytes() => _out.toBytes();
}

/// One field as it appeared on the wire.
class ProtoField {
  const ProtoField(this.number, this.wire, this.varint, this.bytes);

  final int number;
  final int wire;
  final int? varint;
  final Uint8List? bytes;
}

/// Splits [data] into its fields, keeping enough to re-emit them unchanged.
///
/// Tolerant on purpose: a truncated or unfamiliar tail stops the walk rather
/// than throwing, because this parses bytes from a server that adds fields
/// without warning and a new one must not break a download.
List<ProtoField> protoFields(Uint8List data) {
  final out = <ProtoField>[];
  var i = 0;

  int readVarint() {
    var shift = 0;
    var value = 0;
    while (i < data.length) {
      final b = data[i++];
      value |= (b & 0x7F) << shift;
      if (b & 0x80 == 0) break;
      shift += 7;
    }
    return value;
  }

  while (i < data.length) {
    final key = readVarint();
    final number = key >> 3;
    final wire = key & 7;
    if (number == 0) break;
    switch (wire) {
      case 0:
        out.add(ProtoField(number, 0, readVarint(), null));
      case 2:
        final length = readVarint();
        if (i + length > data.length) return out;
        out.add(ProtoField(
            number, 2, null, Uint8List.sublistView(data, i, i + length)));
        i += length;
      case 5:
        if (i + 4 > data.length) return out;
        out.add(ProtoField(
            number, 5, null, Uint8List.sublistView(data, i, i + 4)));
        i += 4;
      case 1:
        if (i + 8 > data.length) return out;
        out.add(ProtoField(
            number, 1, null, Uint8List.sublistView(data, i, i + 8)));
        i += 8;
      default:
        return out;
    }
  }
  return out;
}

/// The first varint value for [field], or null.
int? protoVarint(List<ProtoField> fields, int field) {
  for (final f in fields) {
    if (f.number == field && f.wire == 0) return f.varint;
  }
  return null;
}

/// The first length-delimited value for [field], or null.
Uint8List? protoBytes(List<ProtoField> fields, int field) {
  for (final f in fields) {
    if (f.number == field && f.wire == 2) return f.bytes;
  }
  return null;
}

// ----------------------------------------------------------------------- UMP

/// UMP frames the response as a run of `[type][size][payload]`, where the two
/// numbers use a varint of their own — nothing like protobuf's. The top bits
/// of the first byte say how many bytes follow, and the remaining low bits are
/// the value's most significant part.
int _umpVarintSize(int first) {
  if (first < 128) return 1;
  if (first < 192) return 2;
  if (first < 224) return 3;
  if (first < 240) return 4;
  return 5;
}

/// One part of a UMP response.
class UmpPart {
  const UmpPart(this.type, this.payload);

  final int type;
  final Uint8List payload;

  /// A header describing the bytes that follow it.
  static const int mediaHeader = 20;

  /// Media bytes. The first byte names the header they belong to.
  static const int media = 21;

  /// End of one header's run of media.
  static const int mediaEnd = 22;

  /// Everything known about one format, including its total byte count.
  static const int formatInitialisation = 42;

  /// Carries the reason when the server declines to serve.
  static const int sabrError = 44;

  /// How long to wait before the next request, among other pacing hints.
  static const int nextRequestPolicy = 35;

  /// The server asking for a fresh player response: this session, on this
  /// host, will not be served again.
  static const int reloadPlayerResponse = 46;

  /// A piece of state the next requests have to carry back.
  ///
  /// Observed on 2026-12-18 as `{1: type, 2: scope, 3: value, 4: send by
  /// default, 5: write policy}`, and echoed by the web player in the next
  /// request's streamer context as field 5, `{1: type, 2: value}`. A walk that
  /// keeps sending the context it was captured with is served a few segments
  /// and then nothing.
  static const int sabrContextUpdate = 57;

  /// Whether the proof of origin this request carried is being accepted.
  ///
  /// The part that says why a transfer stops around a megabyte, and it was
  /// being read as though it were another kind of error text. It is not text:
  /// it is a one-field message holding [SabrProtection], and the server sends
  /// it *while still answering 200* — a walk that ignores it sees an ordinary
  /// answer, then an answer with no media in it, and reports a stall.
  static const int streamProtectionStatus = 58;
}

/// What the server makes of the proof of origin a request carried.
///
/// The values are the ones observed on the wire and they mean something quite
/// specific: [pending] is the player being allowed to keep going while
/// attestation catches up, and [required] is the budget — from here the
/// answers keep arriving and keep containing no media, which is exactly the
/// ~1 MB stop this app kept reporting as a timeout.
enum SabrProtection {
  ok(1),
  pending(2),
  required(3);

  const SabrProtection(this.wire);

  final int wire;

  static SabrProtection? fromWire(int? value) {
    if (value == null) return null;
    for (final status in values) {
      if (status.wire == value) return status;
    }
    return null;
  }
}

/// Splits a UMP body into parts.
List<UmpPart> umpParts(Uint8List data) {
  final out = <UmpPart>[];
  var pos = 0;

  int? readVarint() {
    if (pos >= data.length) return null;
    final first = data[pos];
    final size = _umpVarintSize(first);
    if (pos + size > data.length) return null;
    pos++;
    switch (size) {
      case 1:
        return first;
      case 2:
        return (first & 0x3F) | (data[pos++] << 6);
      case 3:
        final v = (first & 0x1F) | (data[pos] << 5) | (data[pos + 1] << 13);
        pos += 2;
        return v;
      case 4:
        final v = (first & 0x0F) |
            (data[pos] << 4) |
            (data[pos + 1] << 12) |
            (data[pos + 2] << 20);
        pos += 3;
        return v;
      default:
        final v = data.buffer.asByteData(data.offsetInBytes + pos).getUint32(0, Endian.little);
        pos += 4;
        return v;
    }
  }

  while (pos < data.length) {
    final type = readVarint();
    final size = readVarint();
    if (type == null || size == null) break;
    if (pos + size > data.length) break;
    out.add(UmpPart(type, Uint8List.sublistView(data, pos, pos + size)));
    pos += size;
  }
  return out;
}

// ------------------------------------------------------------------- request

/// Field numbers in `VideoPlaybackAbrRequest`, as observed on the wire.
abstract final class _Request {
  static const int clientAbrState = 1;
  static const int selectedFormats = 2;

  /// An opaque blob out of the player response. The request is refused with
  /// `sabr.malformed_config` without it, and it is not interpreted here.
  static const int ustreamerConfig = 5;

  static const int preferredAudioFormat = 16;

  /// Carries the proof of origin. This is the field that decides whether the
  /// answer stops at a megabyte or runs to the end of the file.
  static const int streamerContext = 19;
}

abstract final class _ClientAbrState {
  /// Where the player is, in milliseconds. The server answers with the
  /// segments *after* the one containing this time, which is why seeking to a
  /// gap is the one way never to be sent it.
  static const int playerTimeMs = 28;

  /// A bitfield of the track types wanted. One means audio and nothing else,
  /// which halves the transfer by leaving the video behind.
  static const int enabledTrackTypes = 40;
}

abstract final class _FormatId {
  static const int itag = 1;
  static const int lastModified = 2;
}

/// Identifies one stream: its itag and the timestamp of the copy on the
/// server. Both matter — the itag alone is ambiguous once a video is
/// re-encoded.
class SabrFormat {
  const SabrFormat({required this.itag, required this.lastModified});

  final int itag;
  final int lastModified;

  ProtoWriter _write() => ProtoWriter()
    ..varint(_FormatId.itag, itag)
    ..varint(_FormatId.lastModified, lastModified);

  @override
  String toString() => 'SabrFormat(itag=$itag, lmt=$lastModified)';
}

/// Everything a SABR request needs that this app cannot mint for itself.
///
/// All three come from a browser YouTube has already attested. They belong
/// together: a context minted for one session does not work against another
/// session's URL, which was measured — the proof of origin is bound to the
/// session that was issued it, not to the video.
class SabrSession {
  const SabrSession({
    required this.playbackUrl,
    required this.ustreamerConfig,
    required this.streamerContext,
  });

  /// `serverAbrStreamingUrl` from the player response.
  final String playbackUrl;

  /// `videoPlaybackUstreamerConfig`, already base64-decoded.
  final Uint8List ustreamerConfig;

  /// The `streamerContext` message, carrying the proof of origin. Copied
  /// verbatim rather than rebuilt: it holds fields this app does not model,
  /// and re-encoding what it does not understand would drop them.
  final Uint8List streamerContext;
}

/// The sessions the app currently holds, one per video.
///
/// ## Why a store rather than one session
///
/// Only part of a session is reusable. The proof of origin belongs to the
/// browser session that was issued it and lasts for hours, but the playback
/// URL and the ustreamer config are minted per video and are useless for any
/// other. Pairing one video's URL with another session's proof was measured
/// and refused, so the three travel together and are kept together.
///
/// ## Why the app cannot fill this in itself
///
/// It was tried. Asking the player endpoint as the web client — the only
/// client that is handed a SABR configuration worth having — is answered
/// "Video unavailable" from this app no matter what it carries: the right
/// visitor id, the browser's own proof of origin, both at once. The web
/// client's answer is reserved for something YouTube has attested, and that
/// is a browser. So a browser fills this in, over the loopback bridge, and
/// everything after that — the whole transfer, at full speed — is the app's
/// own work.
class SabrSessionStore {
  SabrSessionStore({
    this.life = const Duration(hours: 3),
    Future<SabrSession?> Function(String videoId)? mint,
  }) : _mint = mint;

  /// Makes a session for a video that has none, when the app has something
  /// that can — the built-in browser engine. Null on a build or a platform
  /// with none, which leaves [obtain] behaving exactly like [forVideo].
  final Future<SabrSession?> Function(String videoId)? _mint;

  /// Whether a session can be made for a video that has none.
  ///
  /// Read by the resolver rather than only by [obtain], because which streams
  /// are worth offering depends on it: a build that can mint reaches the
  /// adaptive formats whole, and one that cannot is held to whatever the
  /// ordinary connection will still serve.
  bool get canMint => _mint != null && !(suppressMint?.call() ?? false);

  /// When true, the built-in engine is not asked to make sessions.
  ///
  /// Set by the app to "a browser extension is connected": the extension's
  /// route works on connections where the built-in engine's sessions are cut
  /// short, and a refusal that falls through quickly reaches it in seconds
  /// rather than after the engine has spent a minute or two finding out.
  bool Function()? suppressMint;

  /// The session for [videoId], making one if it can.
  ///
  /// This is what the download path calls. Everything that makes a session
  /// expensive — a page load, a moment of playback — happens behind it, once
  /// per video, and only for videos that are actually being downloaded.
  Future<SabrSession?> obtain(String videoId) async {
    final held = forVideo(videoId);
    if (held != null) return held;

    final mint = _mint;
    if (mint == null || !canMint) return null;

    final minted = await mint(videoId);
    if (minted != null) put(videoId, minted);
    return minted;
  }

  /// How long a session is trusted. Generous, because the cost of trying a
  /// stale one is a single refused request, while the cost of discarding a
  /// good one is asking the browser again.
  final Duration life;

  final Map<String, ({SabrSession session, DateTime at})> _byVideo = {};

  /// Videos a download asked about and did not find a session for.
  ///
  /// The store notices its own misses rather than being told about them
  /// separately, which is what keeps the queue and the browser from having to
  /// know about each other: the queue asks for what it needs, and the browser
  /// reads this list and supplies it.
  final Set<String> _wanted = <String>{};

  /// Beyond this the oldest wants are dropped. A queue can be thousands of
  /// tracks long and the browser can only work through so many.
  static const int _wantedLimit = 200;

  /// Records the session for [videoId].
  void put(String videoId, SabrSession session) {
    _byVideo[videoId] = (session: session, at: DateTime.now());
    _wanted.remove(videoId);
  }

  /// The session for [videoId], or null when there is none or it has aged out.
  SabrSession? forVideo(String videoId) {
    final held = _byVideo[videoId];
    if (held != null && DateTime.now().difference(held.at) < life) {
      return held.session;
    }
    if (held != null) _byVideo.remove(videoId);
    if (_wanted.length >= _wantedLimit) _wanted.remove(_wanted.first);
    _wanted.add(videoId);
    return null;
  }

  /// The videos a session is wanted for, oldest request first.
  List<String> get wanted => List.unmodifiable(_wanted);

  /// Forgets [videoId], after its session turned out not to work.
  void forget(String videoId) {
    _byVideo.remove(videoId);
    _wanted.add(videoId);
  }

  /// How many live sessions are held, for the settings screen to report.
  int get count {
    _byVideo.removeWhere(
        (_, held) => DateTime.now().difference(held.at) >= life);
    return _byVideo.length;
  }
}

/// Builds the body asking for [format] from [atMs] onwards.
Uint8List buildSabrRequest({
  required SabrSession session,
  required SabrFormat format,
  required int atMs,
  Map<int, Uint8List> contexts = const {},
}) {
  final state = ProtoWriter()
    ..varint(_ClientAbrState.playerTimeMs, atMs)
    ..varint(_ClientAbrState.enabledTrackTypes, 1);

  return (ProtoWriter()
        ..message(_Request.clientAbrState, state)
        ..message(_Request.selectedFormats, format._write())
        ..message(_Request.preferredAudioFormat, format._write())
        ..bytes(_Request.ustreamerConfig, session.ustreamerConfig)
        ..bytes(
          _Request.streamerContext,
          contexts.isEmpty
              ? session.streamerContext
              : withSabrContexts(session.streamerContext, contexts),
        ))
      .toBytes();
}

/// Field number of a context entry inside the streamer context.
const int _streamerContextSabrContext = 5;


/// [streamerContext] with its context entries replaced by [contexts], one
/// entry per type, keeping every other field exactly as captured.
///
/// Entries already present whose type [contexts] does not mention are kept:
/// the page may have been told about a context before the capture that the
/// walk is never told about again.
Uint8List withSabrContexts(
  Uint8List streamerContext,
  Map<int, Uint8List> contexts,
) {
  final merged = <int, Uint8List>{};
  final out = ProtoWriter();
  for (final f in protoFields(streamerContext)) {
    if (f.number == _streamerContextSabrContext && f.wire == 2) {
      final inner = protoFields(f.bytes!);
      final type = protoVarint(inner, 1);
      final value = protoBytes(inner, 2);
      if (type != null && value != null) merged[type] = value;
      continue;
    }
    out.field(f);
  }
  merged.addAll(contexts);
  for (final entry in merged.entries) {
    out.message(
      _streamerContextSabrContext,
      ProtoWriter()
        ..varint(1, entry.key)
        ..bytes(2, entry.value),
    );
  }
  return out.toBytes();
}

// ------------------------------------------------------------------ response

/// Field numbers in `MediaHeader`.
abstract final class _MediaHeader {
  static const int headerId = 1;
  static const int itag = 3;
  static const int lastModified = 4;

  /// Where this run of media sits in the file.
  static const int startRange = 6;
  static const int isInitSegment = 8;
  static const int durationMs = 10;

  /// Where this segment sits on the timeline, as
  /// `{start, duration, timescale}` in ticks.
  ///
  /// This is the field that makes the walk exact. Working out where to ask
  /// next by scaling bytes against the runtime looks equivalent and is not:
  /// audio is not a constant number of bytes per second, so the estimate
  /// drifts, and once it drifts by about one segment every answer arrives
  /// ending exactly where the last one did. The download then stops several
  /// megabytes in with no error to explain it.
  static const int timeRange = 15;
}

abstract final class _TimeRange {
  static const int startTicks = 1;
  static const int durationTicks = 2;
  static const int timescale = 3;
}

/// Field numbers in the format-initialisation part.
abstract final class _FormatInit {
  static const int formatId = 2;

  /// The stream's runtime in milliseconds — *not* its byte count, which is the
  /// trap this constant exists to name. Reading it as a length makes a
  /// seventy-minute upload look like a four-megabyte file, and a download that
  /// stops at four megabytes then looks complete.
  static const int durationMs = 3;
}

/// A run of bytes and where it belongs in the file.
class SabrChunk {
  const SabrChunk(this.start, this.bytes);

  final int start;
  final Uint8List bytes;

  int get end => start + bytes.length;
}

/// What one SABR response yielded.
class SabrResponse {
  const SabrResponse({
    required this.chunks,
    this.durationMs,
    this.format,
    this.segmentMs,
    this.servedUntilMs,
    this.error,
    this.protection,
    this.contextUpdates = const {},
    this.backoffMs,
    this.reload = false,
    this.partTypes = const [],
  });

  final List<SabrChunk> chunks;

  /// Contexts the server asked to have carried on later requests, by type.
  final Map<int, Uint8List> contextUpdates;

  /// How long the server asked the client to wait before asking again.
  final int? backoffMs;

  /// Whether the server asked for a fresh player response instead.
  final bool reload;

  /// Every part type in the answer, in order, for a log line when it held
  /// nothing useful.
  final List<int> partTypes;

  /// The stream's runtime, when the response declared it.
  final int? durationMs;

  /// The format the server actually served, including the `lastModified` a
  /// later request has to quote back.
  final SabrFormat? format;

  /// How long one segment runs, used to aim the next seek.
  final int? segmentMs;

  /// The end of the furthest segment served, in milliseconds, taken from the
  /// segment's own timeline rather than estimated from its size. Seeking here
  /// asks for the segment after the last one received.
  final int? servedUntilMs;

  /// The reason the server gave for declining, if it declined.
  final String? error;

  /// What the server made of the proof of origin, when it said.
  ///
  /// Null means the answer carried no such part, which is the ordinary case
  /// for a session it is happy with — only the transitions are announced.
  final SabrProtection? protection;
}

/// Reads a UMP response, keeping the media that belongs to [itag].
///
/// Media parts are matched to headers by the id in their first byte; a
/// response interleaves several formats and the ids are how they are told
/// apart. Everything not asked for is dropped rather than concatenated, which
/// is the difference between an audio file and an audio file with video in the
/// middle of it.
SabrResponse readSabrResponse(Uint8List body, {required int itag}) {
  final headers = <int, List<ProtoField>>{};
  final cursors = <int, int>{};
  final chunks = <SabrChunk>[];
  int? durationMs;
  int? segmentMs;
  int? servedUntilMs;
  SabrFormat? format;
  String? error;
  SabrProtection? protection;
  final contextUpdates = <int, Uint8List>{};
  int? backoffMs;
  var reload = false;
  final partTypes = <int>[];

  for (final part in umpParts(body)) {
    partTypes.add(part.type);
    switch (part.type) {
      case UmpPart.sabrContextUpdate:
        final fields = protoFields(part.payload);
        final type = protoVarint(fields, 1);
        final value = protoBytes(fields, 3);
        // "Send by default" unset means the context is held back until the
        // server asks for it, which this walk has never been seen to do.
        if (type != null && value != null && protoVarint(fields, 4) != 0) {
          contextUpdates[type] = Uint8List.fromList(value);
        }

      case UmpPart.nextRequestPolicy:
        final wait = protoVarint(protoFields(part.payload), 4);
        if (wait != null && wait > 0) backoffMs = wait;

      case UmpPart.reloadPlayerResponse:
        reload = true;

      case UmpPart.formatInitialisation:
        final fields = protoFields(part.payload);
        final id = protoBytes(fields, _FormatInit.formatId);
        if (id == null) break;
        final inner = protoFields(id);
        if (protoVarint(inner, _FormatId.itag) != itag) break;
        durationMs ??= protoVarint(fields, _FormatInit.durationMs);
        final lmt = protoVarint(inner, _FormatId.lastModified);
        if (lmt != null) format ??= SabrFormat(itag: itag, lastModified: lmt);

      case UmpPart.mediaHeader:
        final fields = protoFields(part.payload);
        final id = protoVarint(fields, _MediaHeader.headerId);
        if (id == null) break;
        headers[id] = fields;
        cursors[id] = protoVarint(fields, _MediaHeader.startRange) ?? 0;
        if (protoVarint(fields, _MediaHeader.itag) == itag) {
          final lmt = protoVarint(fields, _MediaHeader.lastModified);
          if (lmt != null) {
            format ??= SabrFormat(itag: itag, lastModified: lmt);
          }
          // Only a real segment's duration means anything; the init segment
          // carries a value here that is not a duration at all.
          final isInit = protoVarint(fields, _MediaHeader.isInitSegment) == 1;
          final ms = protoVarint(fields, _MediaHeader.durationMs);
          if (!isInit && ms != null && ms > 1000) segmentMs = ms;

          final range = protoBytes(fields, _MediaHeader.timeRange);
          if (!isInit && range != null) {
            final r = protoFields(range);
            final scale = protoVarint(r, _TimeRange.timescale) ?? 1000;
            final start = protoVarint(r, _TimeRange.startTicks) ?? 0;
            final length = protoVarint(r, _TimeRange.durationTicks) ?? 0;
            if (scale > 0) {
              final endMs = ((start + length) * 1000 / scale).round();
              if (servedUntilMs == null || endMs > servedUntilMs) {
                servedUntilMs = endMs;
              }
            }
          }
        }

      case UmpPart.media:
        if (part.payload.isEmpty) break;
        final fields = headers[part.payload[0]];
        if (fields == null) break;
        if (protoVarint(fields, _MediaHeader.itag) != itag) break;
        final at = cursors[part.payload[0]] ?? 0;
        final bytes = Uint8List.sublistView(part.payload, 1);
        cursors[part.payload[0]] = at + bytes.length;
        if (bytes.isNotEmpty) chunks.add(SabrChunk(at, bytes));

      case UmpPart.sabrError:
        final text = String.fromCharCodes(
            part.payload.where((b) => b >= 32 && b < 127));
        if (text.contains('sabr.')) error ??= text.trim();

      case UmpPart.streamProtectionStatus:
        // The last one in the answer wins. A single response may carry the
        // transition — pending, then required — and it is where it ended up
        // that decides whether there is any point asking again.
        protection =
            SabrProtection.fromWire(protoVarint(protoFields(part.payload), 1)) ??
                protection;
    }
  }

  return SabrResponse(
    chunks: chunks,
    durationMs: durationMs,
    format: format,
    segmentMs: segmentMs,
    servedUntilMs: servedUntilMs,
    error: error,
    protection: protection,
    contextUpdates: contextUpdates,
    backoffMs: backoffMs,
    reload: reload,
    partTypes: partTypes,
  );
}

// -------------------------------------------------------------- reassembling

/// Collects chunks that arrive out of order and reports what is contiguous.
///
/// The server schedules its own answers: asked to continue after segment
/// three it may reply with five and six, leaving a hole to be asked for
/// separately. Nothing here assumes an order — chunks are filed at the offset
/// their header gave, and [contiguous] is how much of the file can actually be
/// written yet.
class SabrAssembler {
  SabrAssembler();

  final Map<int, Uint8List> _atOffset = {};
  int _contiguous = 0;

  /// How many bytes from the start are present with no holes.
  int get contiguous => _contiguous;

  /// Distinct runs held, including any that are past a hole.
  int get spans => _atOffset.length;

  /// Files [chunk]. Returns the bytes that extend the contiguous run, which is
  /// what a caller should write, or an empty list when it only fills a hole
  /// further on.
  ///
  /// Chunks that *straddle* the front are the case worth spelling out. Asked
  /// for a point in the file the server answers from a segment boundary a
  /// little before it, so most responses begin with bytes already held and
  /// then continue past them. Filing those by their start offset and waiting
  /// for one that begins exactly on the front means waiting forever: the run
  /// never advances, every answer looks like a duplicate, and the download
  /// stops a few megabytes in with no error anywhere. Overlap is trimmed and
  /// the remainder appended.
  List<Uint8List> add(SabrChunk chunk) {
    if (chunk.end <= _contiguous) return const [];

    if (chunk.start <= _contiguous) {
      final keep =
          Uint8List.sublistView(chunk.bytes, _contiguous - chunk.start);
      _contiguous += keep.length;
      return [keep, ..._drain()];
    }

    final existing = _atOffset[chunk.start];
    if (existing != null && existing.length >= chunk.bytes.length) {
      return const [];
    }
    _atOffset[chunk.start] = chunk.bytes;
    return _drain();
  }

  List<Uint8List> _drain() {
    final ready = <Uint8List>[];
    while (true) {
      final next = _atOffset[_contiguous];
      if (next == null) break;
      ready.add(next);
      _contiguous += next.length;
    }
    // Anything wholly behind the front is never needed again.
    _atOffset.removeWhere((start, bytes) => start + bytes.length <= _contiguous);
    return ready;
  }
}

/// Where to seek to be sent the bytes at [have].
///
/// The mapping is by proportion of the file rather than by any index, because
/// a request is phrased in time while progress is measured in bytes, and
/// nothing in the protocol converts between the two.
///
/// It aims straight at the edge of what is held rather than ahead of it. The
/// server answers from a segment boundary at or a little before the seek, so
/// asking at the edge always returns some bytes already held and then
/// continues past them — which is exactly the overlap [SabrAssembler] trims.
/// Aiming past the edge would step over bytes and open a hole.
///
/// [attempt] pulls the aim gradually backwards, and is only for the case where
/// an answer added nothing: landing further back guarantees a segment boundary
/// below the edge, at the cost of re-sending bytes already held.
int sabrSeekFor({
  required int have,
  required int totalBytes,
  required int durationMs,
  required int segmentMs,
  int attempt = 0,
}) {
  if (totalBytes <= 0 || durationMs <= 0) return 0;
  final at = have / totalBytes * durationMs;
  final seek = (at - segmentMs * 0.5 * attempt).round();
  if (seek < 0) return 0;
  if (seek > durationMs) return durationMs;
  return seek;
}
