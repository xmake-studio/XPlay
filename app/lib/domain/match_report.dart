import 'package:flutter/foundation.dart';
import 'package:xplay_core/xplay_core.dart';

/// One way a downloaded recording can fail to be the song it was filed under.
///
/// The order of the values is the order of the review list: the rules at the
/// top are the ones that are almost never wrong about being wrong, so a person
/// working down the list spends their certainty first and their judgement
/// last. That order comes from measuring a real library rather than from
/// taste — see [MatchAudit] for the numbers.
enum MatchIssue {
  /// The upload is gone: deleted, private, or taken down.
  ///
  /// Not strictly a wrong match — it may have been perfectly right when it was
  /// fetched — but the file can never be replaced from that ref again, so it
  /// belongs in the same list and at the top of it.
  gone(
    'Upload is gone',
    'The recording this was taken from is deleted or private.',
  ),

  /// Far too short to be the song. A teaser, a Short, or a news clip.
  ///
  /// The rule that caught "Yolka — Прованс": twenty-three seconds of a news
  /// bulletin about the singer, filed as a four-minute song.
  tooShort(
    'Far too short',
    'This is seconds long. A song is not.',
  ),

  /// Far too long to be one song. A full album, an OST rip, or a DJ set.
  ///
  /// Excludes tracks cut out of a compilation, which are long by construction
  /// and are the one case where sharing a long recording is correct.
  tooLong(
    'Far too long',
    'This is long enough to be a whole album or a mix.',
  ),

  /// Another track in the library was matched to this same upload.
  ///
  /// Two different songs cannot both be one recording, so one of the pair is
  /// wrong — but *which* way it is wrong has two answers, and the detail says
  /// both because the fix is different. Usually it is a version pair, a song
  /// and its slowed edit, where the edit was handed the original; sometimes it
  /// is the same song imported twice under two spellings, and then nothing was
  /// mis-matched and the answer is to delete one of them.
  ///
  /// Measured on a real library: three of these in a sample of 120, two of
  /// them duplicate entries and one a genuine wrong version.
  sharedUpload(
    'Shared with another track',
    'Another track plays this exact recording — so either one of them got '
        'the wrong version, or the two are the same song imported twice.',
  ),

  /// The version asked for is not the version that was downloaded.
  ///
  /// The single most common failure by a wide margin, and the reason this
  /// whole feature exists: a title ending in "- slowed", "(Sped Up)",
  /// "- VIZE Remix" or "Instrumental Version" was matched to the plain
  /// original, which passes every other test there is.
  wrongVersion(
    'Wrong version',
    'You asked for one version of this song and got another.',
  ),

  /// Nothing in the upload's title resembles the song's title.
  wrongSong(
    'Looks like a different song',
    'The recording is called something else entirely.',
  ),

  /// The artist is named nowhere on the upload — not in its title, its artist
  /// or its channel.
  wrongArtist(
    'Different artist',
    'Nothing on this upload names the artist you asked for.',
  ),

  /// The upload's own length disagrees with the length on file.
  ///
  /// Weakest of the rules and deliberately last, because for an imported track
  /// the two usually agree by construction: the length in the library was
  /// copied off the match. It earns its place when they *have* drifted apart,
  /// which means the row and the file are describing different recordings.
  wrongLength(
    'Length does not match',
    'The upload is a noticeably different length from this track.',
  );

  const MatchIssue(this.label, this.detail);

  /// Short name, shown on the chip in the review list.
  final String label;

  /// One sentence explaining it, shown under the row.
  final String detail;

  /// Whether this is a fact about the recording rather than a judgement about
  /// the names.
  ///
  /// The certain ones are what the bulk button is allowed to act on without
  /// anybody reading them: a deleted upload, a twenty-second "song", and two
  /// tracks claiming one recording are not opinions. Everything else can be
  /// argued with — a transliterated title, a channel that spells the artist
  /// differently — and goes to a person.
  bool get isCertain =>
      this == MatchIssue.gone ||
      this == MatchIssue.tooShort ||
      this == MatchIssue.tooLong ||
      this == MatchIssue.sharedUpload;

  static MatchIssue? fromName(String name) {
    for (final issue in MatchIssue.values) {
      if (issue.name == name) return issue;
    }
    return null;
  }
}

/// What an audit found out about one track's downloaded recording.
///
/// Stored rather than recomputed because finding it out costs a network round
/// trip per track, and because [accepted] — the user saying "this one is
/// actually right" — is a decision that has to outlive the scan that provoked
/// it.
@immutable
class MatchReport {
  const MatchReport({
    required this.trackId,
    required this.source,
    required this.checkedAt,
    this.uploadTitle,
    this.uploadArtist,
    this.uploadUploader,
    this.uploadDuration,
    this.score = 0,
    this.issues = const [],
    this.accepted = false,
  });

  final String trackId;

  /// The ref this verdict is about.
  ///
  /// Kept so the verdict expires by itself: once a track has been re-matched
  /// it points somewhere else, the refs disagree, and the old opinion is
  /// plainly about a recording that is no longer here.
  final SourceRef source;

  /// What the upload turned out to be called. Null when it could not be read.
  final String? uploadTitle;
  final String? uploadArtist;

  /// Channel or uploader. Frequently the only thing that separates the artist's
  /// own upload from a fan re-upload, so it is shown in the list.
  final String? uploadUploader;

  final Duration? uploadDuration;

  /// What the matcher scores this upload today, out of about 115.
  ///
  /// Not a rule of its own — the issues are the verdict — but it orders rows
  /// within an issue, and it is the honest answer to "how close was it".
  final int score;

  final List<MatchIssue> issues;

  /// The user has looked at this and said it is right.
  ///
  /// Survives re-scans, and is dropped only when the track is matched to
  /// something else, because at that point the thing they approved is gone.
  final bool accepted;

  final DateTime checkedAt;

  bool get isClean => issues.isEmpty;

  /// Whether this should appear in the review list.
  bool get needsAttention => issues.isNotEmpty && !accepted;

  /// The issue the row leads with: the most certain one found.
  ///
  /// [MatchIssue] is declared worst-first, so the earliest value present is
  /// the one to show.
  MatchIssue? get headline {
    for (final issue in MatchIssue.values) {
      if (issues.contains(issue)) return issue;
    }
    return null;
  }

  /// How the upload describes itself, in one line, for the list.
  String get uploadLine {
    final title = uploadTitle;
    if (title == null || title.isEmpty) return 'Could not be read';
    final artist = uploadArtist;
    if (artist == null || artist.isEmpty) return title;
    // A parsed title usually already carries the artist ("Artist - Song"), and
    // repeating it in front would read as "Artist — Artist - Song".
    if (title.toLowerCase().contains(artist.toLowerCase())) return title;
    return '$artist — $title';
  }

  MatchReport copyWith({
    List<MatchIssue>? issues,
    bool? accepted,
  }) =>
      MatchReport(
        trackId: trackId,
        source: source,
        checkedAt: checkedAt,
        uploadTitle: uploadTitle,
        uploadArtist: uploadArtist,
        uploadUploader: uploadUploader,
        uploadDuration: uploadDuration,
        score: score,
        issues: issues ?? this.issues,
        accepted: accepted ?? this.accepted,
      );
}

/// A row of the review list: the track, and what is wrong with its audio.
///
/// The two are carried together because every part of the list needs both —
/// the name the library holds is the *claim*, the report is what was actually
/// downloaded, and the whole point of the screen is showing them side by side.
@immutable
class MatchProblem {
  const MatchProblem({required this.track, required this.report});

  final Track track;
  final MatchReport report;

  MatchIssue? get issue => report.headline;
}
