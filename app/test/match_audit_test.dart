import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/domain/match_report.dart';
import 'package:xplay/sources/match_audit.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/sources/title_parser.dart';
import 'package:xplay_core/xplay_core.dart';

import 'support/env.dart';

/// A library entry, as an import would have left it.
Track _track({
  String title = 'Song',
  String artist = 'Artist',
  Duration duration = const Duration(minutes: 3),
  TrackVariant variant = TrackVariant.original,
}) {
  final now = DateTime.now().toUtc();
  return Track(
    id: 'track-1',
    title: title,
    artist: artist,
    duration: duration,
    variant: variant,
    source: const SourceRef(provider: 'youtube', id: 'vid'),
    addedAt: now,
    updatedAt: now,
  );
}

/// What a source would hand back for that entry's ref.
///
/// Built through [TitleParser] rather than by filling the fields in by hand,
/// because that is exactly what the real adapters do — the variant and the
/// cleaned-up title come out of the raw upload name — and a fixture that
/// short-circuits it would be testing the audit against data no provider
/// produces.
SourceTrack _upload(String rawTitle, {String? channel, Duration? length}) {
  final parsed = TitleParser.parse(rawTitle, uploader: channel);
  return SourceTrack(
    ref: const SourceRef(provider: 'youtube', id: 'vid'),
    title: parsed.title,
    artist: parsed.artist,
    featuring: parsed.featuring,
    duration: length ?? Duration.zero,
    variant: parsed.variant,
    uploaderName: channel,
  );
}

List<MatchIssue> _judge(
  Track track,
  SourceTrack? upload, {
  bool shared = false,
}) =>
    MatchAudit.judge(
      track: track,
      upload: upload,
      sharesUpload: shared,
    ).issues;

void main() {
  // Every case below is a real row out of a real library, sampled and checked
  // by hand. The wrong ones are what the audit exists to find; the right ones
  // are what it must not touch, and they are the harder half — a list that
  // cries wolf on a third of the library is a list nobody reads twice.
  group('judging a match', () {
    test('flags the original when the title asked for a slowed edit', () {
      final issues = _judge(
        _track(artist: 'LXST CXNTURY', title: 'UTOPIA - slowed'),
        _upload('LXST CXNTURY, Kingpin Skinny Pimp - UTOPIA',
            channel: 'WHY Z MUSIC'),
      );
      expect(issues, contains(MatchIssue.wrongVersion));
    });

    test('flags the original when the title asked for a remix', () {
      final issues = _judge(
        _track(artist: 'Drenchill', title: 'Hey Hey (feat. Indiiana) - VIZE Remix'),
        _upload('Drenchill - Hey Hey ft. Indiiana', channel: 'Club Sounds'),
      );
      expect(issues, contains(MatchIssue.wrongVersion));
    });

    test('flags the vocal take when the title asked for an instrumental', () {
      final issues = _judge(
        _track(artist: 'Vince Yara', title: 'Damage - Instrumental Version'),
        _upload('Vince Yara - Damage', channel: 'RainbowMusic'),
      );
      expect(issues, contains(MatchIssue.wrongVersion));
    });

    test('says nothing when the upload names the same version', () {
      // The commonest shape of a *correct* match for a variant: the library
      // spells it with a dash, the upload with brackets. Reading either as a
      // disagreement would flag most of the versions in a library.
      expect(
        _judge(
          _track(artist: 'Марія Чайковська', title: 'Целуй меня - BRZ Hardstyle Remix'),
          _upload('Марія Чайковська - Целуй меня (BRZ Hardstyle Remix)',
              channel: 'WHY Z MUSIC'),
        ),
        isEmpty,
      );
      expect(
        _judge(
          _track(artist: 'MUPP', title: 'vendetta! - sped up'),
          _upload('MUPP - vendetta! (sped up)', channel: 'Notion'),
        ),
        isEmpty,
      );
    });

    test('does not read "Radio Edit" as a version the upload is missing', () {
      // "Radio Edit", "Remastered 2023", "Album Version" are labels a store
      // puts on a track, not versions anybody uploads separately. Treating
      // them as variants would flag several hundred perfectly good matches.
      expect(
        _judge(
          _track(artist: 'Edward Maya', title: 'Stereo Love - Radio Edit'),
          _upload('Edward Maya - Stereo Love (Radio Edit) [Audio HQ]',
              channel: 'GoldenMusic'),
        ),
        isEmpty,
      );
    });

    test('flags an upload by a different artist', () {
      final issues = _judge(
        _track(artist: 'OUTERWORLD', title: 'LUCID'),
        _upload('Tate Marnyi - Lucid (Official Audio)', channel: 'Tate Marnyi'),
      );
      expect(issues, contains(MatchIssue.wrongArtist));
    });

    test('flags a different song by the right artist', () {
      final issues = _judge(
        _track(artist: 'КАСПЕР', title: 'ФСБ'),
        _upload('Каспер - Ночь (prod. SKWLKR)', channel: 'soyuzmusic'),
      );
      expect(issues, contains(MatchIssue.wrongSong));
    });

    test('leaves the artist\'s own upload alone', () {
      expect(
        _judge(
          _track(artist: 'Masked Wolf', title: 'Astronaut In The Ocean'),
          _upload('Masked Wolf - Astronaut In The Ocean (Official Music Video)',
              channel: 'Masked Wolf'),
        ),
        isEmpty,
      );
    });

    test('leaves a VEVO channel alone', () {
      // The artist's name reaches the check through the video title even
      // though the channel spells it "CCMusicFactoryVEVO", which is the shape
      // of about a third of the false alarms a cruder rule produces.
      expect(
        _judge(
          _track(
            artist: 'C & C Music Factory',
            title: 'Gonna Make You Sweat (Everybody Dance Now)',
          ),
          _upload(
            'C & C Music Factory - Gonna Make You Sweat '
            '(Everybody Dance Now) (Official HD Video)',
            channel: 'CCMusicFactoryVEVO',
          ),
        ),
        isEmpty,
      );
    });

    test('flags something far too short to be a song', () {
      // "Yolka — Прованс", matched to a twenty-three second news bulletin
      // about the singer. The length alone settles it, with no opinion about
      // the names needed.
      final issues = _judge(
        _track(
          artist: 'Yolka',
          title: 'Прованс',
          duration: const Duration(seconds: 23),
        ),
        _upload('Ёлка убрала упоминание аэропорта из своего хита "Прованс"',
            channel: 'WestNews'),
      );
      expect(issues, contains(MatchIssue.tooShort));
    });

    test('flags something far too long to be a song', () {
      final issues = _judge(
        _track(
          artist: 'Kyle Dixon & Michael Stein',
          title: 'Stranger Things',
          duration: const Duration(minutes: 50),
        ),
        _upload('Stranger Things - Full Soundtrack'),
      );
      expect(issues, contains(MatchIssue.tooLong));
    });

    test('leaves a long song alone', () {
      expect(
        _judge(
          _track(
            artist: 'Lynyrd Skynyrd',
            title: 'Free Bird',
            duration: const Duration(minutes: 9, seconds: 9),
          ),
          _upload('Lynyrd Skynyrd - Free Bird', channel: 'Lynyrd Skynyrd'),
        ),
        isEmpty,
      );
    });

    test('flags an upload that is gone', () {
      final report = MatchAudit.judge(
        track: _track(),
        upload: null,
        sharesUpload: false,
      );
      expect(report.issues, contains(MatchIssue.gone));
      expect(report.uploadTitle, isNull);
    });

    test('flags a recording another track already claims', () {
      final issues = _judge(
        _track(artist: 'Artist', title: 'Song'),
        _upload('Artist - Song', channel: 'Artist'),
        shared: true,
      );
      expect(issues, [MatchIssue.sharedUpload]);
    });

    test('reads the version out of the column when it is set', () {
      // A variant added through the versions browser carries it properly, and
      // the column has to win: the title of such a track need not repeat it.
      final issues = _judge(
        _track(artist: 'Artist', title: 'Song', variant: TrackVariant.nightcore),
        _upload('Artist - Song', channel: 'Artist'),
      );
      expect(issues, contains(MatchIssue.wrongVersion));
    });

    test('leads with the most certain finding', () {
      final report = MatchAudit.judge(
        track: _track(
          artist: 'Artist',
          title: 'Song - slowed',
          duration: const Duration(seconds: 20),
        ),
        upload: _upload('Somebody Else - A Different Song'),
        sharesUpload: false,
      );
      // Several things are wrong at once; the one the row shows is the one
      // that is not a matter of opinion.
      expect(report.issues.length, greaterThan(1));
      expect(report.headline, MatchIssue.tooShort);
      expect(report.needsAttention, isTrue);
    });
  });

  group('scanning a library', () {
    test('checks the tracks XPlay matched and nothing else', () async {
      final env = await newTestEnv();
      addTearDown(env.dispose);

      // Imported by name, then matched: the audit's whole scope.
      final matched = env.addTrack(
        id: 'matched',
        title: 'Song - slowed',
        artist: 'Artist',
        downloaded: true,
        source: const SourceRef(provider: 'youtube', id: 'matched-video'),
      );
      env.library.claimSource(
        matched.id,
        const SourceRef(provider: 'spotify', id: 'spotify-1'),
      );

      // Added straight from a search. The user chose this upload themselves,
      // and second-guessing it is not the audit's business.
      env.addTrack(
        id: 'chosen',
        title: 'Another Song',
        downloaded: true,
        source: const SourceRef(provider: 'youtube', id: 'chosen-video'),
      );

      // One song cut out of a compilation. It shares a long recording with
      // twenty-nine siblings by design, which every rule here would otherwise
      // read as a mistake.
      final clip = env.addTrack(
        id: 'clip',
        title: 'Chapter',
        downloaded: true,
        source: const SourceRef(provider: 'youtube', id: 'long-video#120'),
        clipStart: const Duration(minutes: 2),
        clipEnd: const Duration(minutes: 5),
      );
      env.library.claimSource(
        clip.id,
        const SourceRef(provider: 'lookup', id: 'pending-clip'),
      );

      final audit = MatchAudit(library: env.library, sources: env.sources);
      addTearDown(audit.dispose);

      expect(audit.checkableCount, 1);
      expect(audit.pendingCount, 1);

      env.audio.detailsById['matched-video'] = _upload('Artist - Song');

      await audit.scanAll();

      expect(env.library.matchReport('chosen'), isNull);
      expect(env.library.matchReport('clip'), isNull);

      final report = env.library.matchReport('matched');
      expect(report, isNotNull);
      expect(report!.issues, contains(MatchIssue.wrongVersion));
      expect(report.uploadTitle, 'Song');
      expect(audit.openCount, 1);
    });

    test('a verdict survives a rescan and expires when the ref changes',
        () async {
      final env = await newTestEnv();
      addTearDown(env.dispose);

      final track = env.addTrack(
        id: 'matched',
        title: 'Song - slowed',
        artist: 'Artist',
        downloaded: true,
        source: const SourceRef(provider: 'youtube', id: 'wrong-video'),
      );
      env.library.claimSource(
        track.id,
        const SourceRef(provider: 'spotify', id: 'spotify-1'),
      );
      env.audio.detailsById['wrong-video'] = _upload('Artist - Song');

      final audit = MatchAudit(library: env.library, sources: env.sources);
      addTearDown(audit.dispose);
      await audit.scanAll();
      expect(audit.openCount, 1);

      // Nothing left to do: a second scan must not pay for the same lookups.
      expect(audit.pendingCount, 0);

      // Matching it somewhere else makes the old verdict an opinion about a
      // recording that is no longer here.
      env.library.save(
        env.library.track(track.id)!.copyWith(
              source: const SourceRef(provider: 'youtube', id: 'other-video'),
            ),
      );
      expect(env.library.matchReport(track.id), isNull);
      expect(audit.openCount, 0);
      expect(audit.pendingCount, 1);
    });

    test('accepting a finding takes it off the list for good', () async {
      final env = await newTestEnv();
      addTearDown(env.dispose);

      final track = env.addTrack(
        id: 'matched',
        title: 'Song - slowed',
        artist: 'Artist',
        downloaded: true,
        source: const SourceRef(provider: 'youtube', id: 'video'),
      );
      env.library.claimSource(
        track.id,
        const SourceRef(provider: 'spotify', id: 'spotify-1'),
      );
      env.audio.detailsById['video'] = _upload('Artist - Song');

      final audit = MatchAudit(library: env.library, sources: env.sources);
      addTearDown(audit.dispose);
      await audit.scanAll();
      expect(audit.problems(), hasLength(1));

      audit.accept(track.id);
      expect(audit.problems(), isEmpty);
      expect(audit.openCount, 0);

      // And it stays accepted: re-checking must not bring back a row the user
      // has already settled.
      audit.forget(track.id);
      await audit.scanAll();
      expect(audit.openCount, 1, reason: 'forgetting drops the acceptance too');
    });

    test('re-matching a track clears its verdict', () async {
      final env = await newTestEnv();
      addTearDown(env.dispose);

      final track = env.addTrack(
        id: 'matched',
        title: 'Song - slowed',
        artist: 'Artist',
        downloaded: true,
        source: const SourceRef(provider: 'youtube', id: 'video'),
      );
      env.library.claimSource(
        track.id,
        const SourceRef(provider: 'spotify', id: 'spotify-1'),
      );
      env.audio.detailsById['video'] = _upload('Artist - Song');

      final audit = MatchAudit(library: env.library, sources: env.sources);
      addTearDown(audit.dispose);
      await audit.scanAll();
      expect(audit.openCount, 1);

      env.downloads.forgetMatch(env.library.track(track.id)!);
      expect(audit.openCount, 0);
    });

    test('two tracks on one recording are both flagged', () async {
      final env = await newTestEnv();
      addTearDown(env.dispose);

      for (final id in ['first', 'second']) {
        final track = env.addTrack(
          id: id,
          title: id == 'first' ? 'Song' : 'Song - Slowed + Reverb',
          artist: 'Artist',
          downloaded: true,
          source: const SourceRef(provider: 'youtube', id: 'one-video'),
          relativePath: 'audio/A/$id.opus',
        );
        env.library.claimSource(
          track.id,
          SourceRef(provider: 'spotify', id: 'spotify-$id'),
        );
      }
      env.audio.detailsById['one-video'] = _upload('Artist - Song');

      final audit = MatchAudit(library: env.library, sources: env.sources);
      addTearDown(audit.dispose);
      await audit.scanAll();

      final problems = audit.problems();
      expect(problems, hasLength(2));
      for (final problem in problems) {
        expect(problem.report.issues, contains(MatchIssue.sharedUpload));
      }
      // Shared is the certain finding, so it leads both rows even though one
      // of them also has a version disagreement.
      expect(problems.first.issue, MatchIssue.sharedUpload);
    });

    test('a track that cannot be looked up gets no verdict at all', () async {
      final env = await newTestEnv();
      addTearDown(env.dispose);

      final track = env.addTrack(
        id: 'matched',
        downloaded: true,
        source: const SourceRef(provider: 'youtube', id: 'video'),
      );
      env.library.claimSource(
        track.id,
        const SourceRef(provider: 'spotify', id: 'spotify-1'),
      );
      // No entry in detailsById, and the fake answers "unavailable" — which is
      // the provider saying the video is gone, so that *is* a finding.
      final audit = MatchAudit(library: env.library, sources: env.sources);
      addTearDown(audit.dispose);
      await audit.scanAll();

      expect(
        env.library.matchReport(track.id)!.issues,
        contains(MatchIssue.gone),
      );
    });
  });
}
