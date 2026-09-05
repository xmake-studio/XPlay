import 'package:flutter_test/flutter_test.dart';
import 'package:xplay/core/ids.dart';
import 'package:xplay/sources/chapter_parser.dart';
import 'package:xplay/sources/source_models.dart';
import 'package:xplay/sources/title_parser.dart';
import 'package:xplay/sources/track_matcher.dart';
import 'package:xplay_core/xplay_core.dart';

SourceTrack _candidate({
  required String title,
  required String artist,
  required int seconds,
  String? uploader,
  TrackVariant variant = TrackVariant.original,
}) =>
    SourceTrack(
      ref: SourceRef(provider: 'youtube', id: 'aaaaaaaaaaa'),
      title: title,
      artist: artist,
      duration: Duration(seconds: seconds),
      uploaderName: uploader,
      variant: variant,
    );

void main() {
  group('TitleParser', () {
    test('splits the common Artist - Title form', () {
      final parsed = TitleParser.parse('Daft Punk - Around the World');
      expect(parsed.artist, 'Daft Punk');
      expect(parsed.title, 'Around the World');
    });

    test('strips official video noise', () {
      final parsed =
          TitleParser.parse('Gorillaz - Feel Good Inc. (Official Video) [HD]');
      expect(parsed.artist, 'Gorillaz');
      expect(parsed.title, 'Feel Good Inc.');
    });

    test('handles en and em dashes', () {
      expect(TitleParser.parse('Air – La Femme d\'Argent').artist, 'Air');
      expect(TitleParser.parse('Air — Sexy Boy').title, 'Sexy Boy');
    });

    test('uses a Topic channel as the artist', () {
      final parsed = TitleParser.parse(
        'Nightcall',
        uploader: 'Kavinsky - Topic',
      );
      expect(parsed.artist, 'Kavinsky');
      expect(parsed.title, 'Nightcall');
    });

    test('pulls out featured artists', () {
      final parsed = TitleParser.parse(
        'Calvin Harris - Feels (feat. Pharrell Williams, Katy Perry)',
      );
      expect(parsed.artist, 'Calvin Harris');
      expect(parsed.title, 'Feels');
      expect(parsed.featuring, ['Pharrell Williams', 'Katy Perry']);
    });

    group('a feature credit beside the artist', () {
      // The `ft.` fragment runs to the next bracket, so lifting it out before
      // the artist/title split swallowed the separator and the song name with
      // it: "Sinatic Ft. Veela - Forever Blue" became the title "Sinatic",
      // no separator was left to split on, and the uploader's channel name was
      // filed as the artist.
      test('does not swallow the separator and the title', () {
        final parsed = TitleParser.parse(
          'Sinatic Ft. Veela - Forever Blue (sage remix)',
          uploader: 'Some Uploads Channel',
        );
        expect(parsed.artist, 'Sinatic');
        expect(parsed.title, 'Forever Blue (sage remix)');
        expect(parsed.featuring, ['Veela']);
        expect(parsed.variant, TrackVariant.remix);
      });

      test('the uploader is not used when the title names the artist', () {
        final parsed = TitleParser.parse(
          'Artist ft. Someone Else - Song Name',
          uploader: 'NoCopyrightUploads',
        );
        expect(parsed.artist, 'Artist');
        expect(parsed.title, 'Song Name');
      });

      test('a credit on the title side is still lifted out', () {
        final parsed =
            TitleParser.parse('Artist - Song Name feat. Someone Else');
        expect(parsed.artist, 'Artist');
        expect(parsed.title, 'Song Name');
        expect(parsed.featuring, ['Someone Else']);
      });

      test('credits on both sides are collected', () {
        final parsed = TitleParser.parse(
          'Artist ft. One - Song (feat. Two)',
        );
        expect(parsed.artist, 'Artist');
        expect(parsed.title, 'Song');
        expect(parsed.featuring, ['One', 'Two']);
      });

      test('still does not match ft inside an ordinary word', () {
        final parsed = TitleParser.parse('Daft Punk - Aerodynamic');
        expect(parsed.artist, 'Daft Punk');
        expect(parsed.title, 'Aerodynamic');
        expect(parsed.featuring, isEmpty);
      });
    });

    test('falls back to the uploader when there is no separator', () {
      final parsed = TitleParser.parse('Nightcall', uploader: 'Some Channel');
      expect(parsed.artist, 'Some Channel');
      expect(parsed.title, 'Nightcall');
    });

    test('reports Unknown artist when nothing is available', () {
      expect(TitleParser.parse('Just A Title').artist, 'Unknown artist');
    });

    test('handles the quoted form', () {
      final parsed = TitleParser.parse('Radiohead "Creep"');
      expect(parsed.artist, 'Radiohead');
      expect(parsed.title, 'Creep');
    });

    test('strips emoji', () {
      final parsed = TitleParser.parse('Artist - Song 🔥🔥');
      expect(parsed.title, 'Song');
    });

    group('links in track lists', () {
      // Description track lists routinely append a streaming or download link
      // to each line. Left in, the URL ends up in the library as part of the
      // track name.
      test('drops a bracketed link and the empty brackets', () {
        final parsed = TitleParser.parse(
          'LONOWN - Scorpion (https://soundcloud.com/ukowens1/scorpion)',
        );
        expect(parsed.artist, 'LONOWN');
        expect(parsed.title, 'Scorpion');
      });

      test('drops a bare trailing link', () {
        final parsed = TitleParser.parse(
          'rivoices - sensitive https://soundcloud.com/rivoices/sensitive',
        );
        expect(parsed.artist, 'rivoices');
        expect(parsed.title, 'sensitive');
      });

      test('drops a domain without a scheme', () {
        final parsed =
            TitleParser.parse('SHXPE - VICISSITUDE (soundcloud.com/shxpe/vic)');
        expect(parsed.artist, 'SHXPE');
        expect(parsed.title, 'VICISSITUDE');
      });

      test('keeps a genuine parenthetical', () {
        final parsed = TitleParser.parse(
          'hypxrtenshi - love me (++ baeldorf) '
          '(https://soundcloud.com/hypertenshi/love-me-baeldorf)',
        );
        expect(parsed.artist, 'hypxrtenshi');
        expect(parsed.title, 'love me (++ baeldorf)');
      });
    });

    group('variant detection', () {
      test('recognises the browsable variants', () {
        const cases = {
          'Song (Instrumental)': TrackVariant.instrumental,
          'Song [slowed + reverb]': TrackVariant.slowed,
          'Song (sped up)': TrackVariant.spedUp,
          'Song (Nightcore)': TrackVariant.nightcore,
          'Song (Acoustic)': TrackVariant.acoustic,
          'Song - Live at Wembley': TrackVariant.live,
          'Song (Someone Remix)': TrackVariant.remix,
          'Song (cover by Someone)': TrackVariant.cover,
        };
        cases.forEach((input, expected) {
          expect(
            TitleParser.detectVariant(input),
            expected,
            reason: 'failed for "$input"',
          );
        });
      });

      test('a plain title is the original', () {
        expect(
          TitleParser.detectVariant('Artist - Ordinary Song'),
          TrackVariant.original,
        );
      });

      test('does not match remix inside another word', () {
        expect(
          TitleParser.detectVariant('Artist - Remixology Lessons'),
          TrackVariant.original,
        );
      });
    });
  });

  group('ChapterParser', () {
    test('parses a normal track list', () {
      final chapters = ChapterParser.fromDescription(
        '''
Tracklist:
0:00 First Song
3:12 Second Song
7:45 Third Song
11:02 Fourth Song
''',
        totalDuration: const Duration(minutes: 15),
      );

      expect(chapters, hasLength(4));
      expect(chapters.first.start, Duration.zero);
      expect(chapters.first.rawTitle, 'First Song');
      expect(chapters[1].start, const Duration(minutes: 3, seconds: 12));
      // Each chapter ends where the next begins.
      expect(chapters.first.end, chapters[1].start);
      // The last one runs to the end of the video.
      expect(chapters.last.end, const Duration(minutes: 15));
    });

    test('handles hour-long timestamps', () {
      final chapters = ChapterParser.fromDescription(
        '0:00 A\n45:00 B\n1:12:30 C\n1:50:00 D',
        totalDuration: const Duration(hours: 2),
      );
      expect(chapters, hasLength(4));
      expect(
        chapters[2].start,
        const Duration(hours: 1, minutes: 12, seconds: 30),
      );
    });

    test('strips list numbering and separators', () {
      final chapters = ChapterParser.fromDescription(
        '1. 0:00 - Artist One - Song One\n'
        '2. 4:00 - Artist Two - Song Two\n'
        '3. 8:00 - Artist Three - Song Three',
        totalDuration: const Duration(minutes: 12),
      );
      expect(chapters.first.rawTitle, 'Artist One - Song One');
      expect(chapters[1].rawTitle, 'Artist Two - Song Two');
    });

    test('sorts entries written out of order', () {
      final chapters = ChapterParser.fromDescription(
        '8:00 Third\n0:00 First\n4:00 Second',
        totalDuration: const Duration(minutes: 12),
      );
      expect(
        chapters.map((c) => c.rawTitle).toList(),
        ['First', 'Second', 'Third'],
      );
    });

    test('ignores a description with too few timestamps', () {
      expect(
        ChapterParser.fromDescription(
          'Check out the drop at 1:35, it is great',
          totalDuration: const Duration(minutes: 5),
        ),
        isEmpty,
      );
    });

    test('ignores timestamps past the end of the video', () {
      // 4:00:00 is longer than the video and is not a real chapter.
      final chapters = ChapterParser.fromDescription(
        '0:00 A\n2:00 B\n4:00 C\n9:59:00 Nonsense',
        totalDuration: const Duration(minutes: 10),
      );
      expect(chapters, hasLength(3));
    });

    test('drops decoration-only lines', () {
      final chapters = ChapterParser.fromDescription(
        '0:00 =========\n0:30 Real One\n4:00 Real Two\n8:00 Real Three',
        totalDuration: const Duration(minutes: 12),
      );
      expect(chapters.every((c) => c.rawTitle.contains('Real')), isTrue);
    });

    test('chapter titles go through the same cleanup as video titles', () {
      final chapters = ChapterParser.fromDescription(
        '0:00 Artist One - Song (Official Video)\n'
        '4:00 Artist Two - Other Song\n'
        '8:00 Artist Three - Third Song',
        totalDuration: const Duration(minutes: 12),
      );
      final parsed = chapters.first.parsed();
      expect(parsed.artist, 'Artist One');
      expect(parsed.title, 'Song');
    });
  });

  group('TrackMatcher scoring', () {
    int score(SourceTrack candidate, {TrackVariant wanted = TrackVariant.original}) =>
        TrackMatcher.scoreCandidate(
          candidate,
          title: 'Blue Monday',
          artist: 'New Order',
          duration: const Duration(minutes: 7, seconds: 29),
          wantedVariant: wanted,
        );

    test('an exact match scores highly', () {
      expect(
        score(_candidate(
          title: 'Blue Monday',
          artist: 'New Order',
          seconds: 449,
        )),
        greaterThan(100),
      );
    });

    test('a wildly different length is rejected', () {
      expect(
        score(_candidate(
          title: 'Blue Monday',
          artist: 'New Order',
          seconds: 3600,
        )),
        lessThan(60),
      );
    });

    test('an unrelated song scores low', () {
      expect(
        score(_candidate(
          title: 'Bizarre Love Triangle',
          artist: 'New Order',
          seconds: 250,
        )),
        lessThan(60),
      );
    });

    test('compilations and reactions are penalised', () {
      expect(
        score(_candidate(
          title: 'Blue Monday',
          artist: 'New Order',
          seconds: 449,
          uploader: 'Best 80s Full Album Mix',
        )),
        lessThan(
          score(_candidate(
            title: 'Blue Monday',
            artist: 'New Order',
            seconds: 449,
            uploader: 'New Order Official',
          )),
        ),
      );
    });

    test('a remix is rejected when the original was asked for', () {
      final remix = score(_candidate(
        title: 'Blue Monday',
        artist: 'New Order',
        seconds: 449,
        variant: TrackVariant.remix,
      ));
      final original = score(_candidate(
        title: 'Blue Monday',
        artist: 'New Order',
        seconds: 449,
      ));
      expect(remix, lessThan(original));
    });

    test('the original is rejected when a variant was asked for', () {
      final original = score(
        _candidate(title: 'Blue Monday', artist: 'New Order', seconds: 449),
        wanted: TrackVariant.instrumental,
      );
      expect(original, lessThan(60));
    });

    // A Spotify export gives an artist that is whoever holds the rights to
    // that upload and a length of zero. Measured on a real queue, that pair
    // was most of what "nothing found" meant: 97 tracks refused with an exact
    // title match sitting at the top of the results from both sources, scoring
    // 55 against a threshold of 60. An exact title was made worth ten more
    // points when it was the only signal there was, which let those through.
    //
    // That has since been taken back, and the group below now asserts the
    // opposite of what it used to. The reason is a track it let through:
    // "Gaijin Entertainment - Dancing on the Edge" was matched to a Korean
    // song of the same name by OpalROSE and downloaded, silently, with nothing
    // but the title agreeing. See the "no artist evidence" case further down.
    // An exact title shared by two different songs is not rare — it is how
    // covers, remakes and coincidences all look — and the cost of being wrong
    // is a library that quietly contains the wrong music.
    group('an import with no length and an artist nobody else uses', () {
      int loose(SourceTrack candidate) => TrackMatcher.scoreCandidate(
            candidate,
            title: 'Red Sun In The Sky',
            artist: 'Gippeul',
            duration: Duration.zero,
          );

      test('an exact title is not enough on its own', () {
        expect(
          loose(_candidate(
            title: 'Red Sun In The Sky',
            artist: 'DJ Z3D0NG',
            seconds: 374,
          )),
          lessThan(60),
        );
      });

      test('the same upload is taken once anything names the artist', () {
        // The rescue that survives, and the one that was always sound: the
        // uploader, the publisher or the title itself saying "Gippeul" is real
        // evidence, and it is what separates this from a coincidence of names.
        expect(
          loose(_candidate(
            title: 'Red Sun In The Sky',
            artist: 'DJ Z3D0NG',
            seconds: 374,
            uploader: 'Gippeul',
          )),
          greaterThanOrEqualTo(60),
        );
      });

      test('a title that merely contains it is still not', () {
        expect(
          loose(_candidate(
            title: 'Red Sun In The Sky Extended Megamix Compilation',
            artist: 'Someone',
            seconds: 374,
          )),
          lessThan(60),
        );
      });

      test('an exact title still loses to the right artist', () {
        final stranger = loose(_candidate(
          title: 'Red Sun In The Sky',
          artist: 'DJ Z3D0NG',
          seconds: 374,
        ));
        final theirs = loose(_candidate(
          title: 'Red Sun In The Sky',
          artist: 'Gippeul',
          seconds: 374,
        ));
        expect(stranger, lessThan(theirs));
      });

      test('a known length keeps the strict rule', () {
        // The same candidate, judged against a track whose length is known and
        // does not agree, must still be refused: the bonus above is for having
        // nothing else to go on, not for having something and ignoring it.
        expect(
          TrackMatcher.scoreCandidate(
            _candidate(
              title: 'Red Sun In The Sky',
              artist: 'DJ Z3D0NG',
              seconds: 62,
            ),
            title: 'Red Sun In The Sky',
            artist: 'Gippeul',
            duration: const Duration(seconds: 374),
          ),
          lessThan(60),
        );
      });
    });

    // The match that made all of the above worth revisiting. Downloaded and
    // committed at score 85, and only ever detectable by listening to it.
    group('no artist evidence', () {
      test('a same-named song by a stranger is refused', () {
        expect(
          TrackMatcher.scoreCandidate(
            // matchKey drops the bracketed part, so this is an *exact* title
            // match, of very nearly the right length. Everything agreed except
            // the one thing that identifies a recording.
            _candidate(
              title: 'Dancing on the Edge (끝자락에서의 춤)',
              artist: 'OpalROSE',
              seconds: 199,
              uploader: 'NuWaaV entertainment',
            ),
            title: 'Dancing on the Edge',
            artist: 'Gaijin Entertainment',
            duration: const Duration(seconds: 200),
          ),
          lessThan(60),
        );
      });

      test('the real upload is unaffected', () {
        expect(
          TrackMatcher.scoreCandidate(
            _candidate(
              title: 'Dancing on the Edge',
              artist: 'Gaijin Entertainment',
              seconds: 200,
            ),
            title: 'Dancing on the Edge',
            artist: 'Gaijin Entertainment',
            duration: const Duration(seconds: 200),
          ),
          greaterThanOrEqualTo(60),
        );
      });

      // The other side of the same rule, and the reason it is not simply
      // "no artist, no match". An artist written in another script, or a
      // rights holder no upload ever names, is not a doubt about identity —
      // and on this library that pile was 236 of 590 refusals, every one of
      // them landing exactly one point below the bar.
      group('unless the title and the length settle it', () {
        int scoreOf({
          required String candidateTitle,
          required String candidateArtist,
          required int candidateSeconds,
          required String wantedTitle,
          required String wantedArtist,
          required int wantedSeconds,
        }) =>
            TrackMatcher.scoreCandidate(
              _candidate(
                title: candidateTitle,
                artist: candidateArtist,
                seconds: candidateSeconds,
              ),
              title: wantedTitle,
              artist: wantedArtist,
              duration: Duration(seconds: wantedSeconds),
            );

        test('an artist in a different script is accepted', () {
          expect(
            scoreOf(
              candidateTitle: 'Выхода нет [Клип]',
              candidateArtist: 'СПЛИН',
              candidateSeconds: 231,
              wantedTitle: 'Выхода нет',
              wantedArtist: 'Splean',
              wantedSeconds: 231,
            ),
            greaterThanOrEqualTo(60),
          );
        });

        test('a studio credited as the artist is accepted', () {
          expect(
            scoreOf(
              candidateTitle: 'Arzagir 4.04 (Intro)',
              candidateArtist: 'Aleksey Vanchuk and Andrey Kulik',
              candidateSeconds: 88,
              wantedTitle: 'Arzagir 4.04 (Intro)',
              wantedArtist: 'WoT Music Team',
              wantedSeconds: 88,
            ),
            greaterThanOrEqualTo(60),
          );
        });

        // The whole exemption turns on this. Without it the rule is "an exact
        // title is enough", which is what the clamp was added to stop.
        test('a length that is one second out is not enough', () {
          expect(
            scoreOf(
              candidateTitle: 'Arzagir 4.04 (Intro)',
              candidateArtist: 'Aleksey Vanchuk and Andrey Kulik',
              candidateSeconds: 89,
              wantedTitle: 'Arzagir 4.04 (Intro)',
              wantedArtist: 'WoT Music Team',
              wantedSeconds: 88,
            ),
            lessThan(60),
          );
        });

        test('a length nobody knows is not enough', () {
          expect(
            scoreOf(
              candidateTitle: 'Arzagir 4.04 (Intro)',
              candidateArtist: 'Aleksey Vanchuk and Andrey Kulik',
              candidateSeconds: 88,
              wantedTitle: 'Arzagir 4.04 (Intro)',
              wantedArtist: 'WoT Music Team',
              wantedSeconds: 0,
            ),
            lessThan(60),
          );
        });

        test('a partly overlapping title is not enough, however well the '
            'length agrees', () {
          expect(
            scoreOf(
              candidateTitle: 'Dancing in the Rain',
              candidateArtist: 'Somebody Else',
              candidateSeconds: 200,
              wantedTitle: 'Dancing on the Edge',
              wantedArtist: 'Gaijin Entertainment',
              wantedSeconds: 200,
            ),
            lessThan(60),
            reason: 'some of the words in common is the evidence the clamp is '
                'there to distrust, whatever the stopwatch says',
          );
        });

        // A candidate naming only part of the wanted title *does* qualify,
        // and it has to: the wanted title is often the upload's name with a
        // subtitle still attached, and it is the subtitle that goes missing.
        // "Dive Back In Time - 动画《时光代理人》片头曲" is stored with the
        // series name; the upload is called "Dive Back In Time(動畫《時光代理人》
        // 片頭曲)", whose bracket [Ids.matchKey] strips — so what is actually
        // being compared is "dive back in time" against the longer stored
        // name. The exact second is what carries this.
        test('a title the stored name merely extends still qualifies', () {
          expect(
            scoreOf(
              candidateTitle: 'Dive Back In Time(動畫《時光代理人》片頭曲)',
              candidateArtist: '白鯊JAWS',
              candidateSeconds: 175,
              wantedTitle: 'Dive Back In Time - 动画《时光代理人》片头曲',
              wantedArtist: 'BaishaJAWS',
              wantedSeconds: 175,
            ),
            greaterThanOrEqualTo(60),
          );
        });

        // matchKey drops bracketed qualifiers, which is right for "(Official
        // Video)" and catastrophic here: a karaoke cut has the song's name,
        // the song's artist and the song's length, and would clear all three
        // of the tests above.
        test('a karaoke cut is still refused', () {
          expect(
            scoreOf(
              candidateTitle: 'Если в сердце живёт любовь (Караоке)',
              candidateArtist: 'Юлия Савичева',
              candidateSeconds: 190,
              wantedTitle: 'Если в сердце живёт любовь',
              wantedArtist: 'Yulia Savicheva',
              wantedSeconds: 190,
            ),
            lessThan(60),
          );
        });

        test('but a karaoke track that asked for one is not', () {
          expect(
            scoreOf(
              candidateTitle: 'Что-то (Караоке)',
              candidateArtist: 'Кто-то',
              candidateSeconds: 190,
              wantedTitle: 'Что-то (Караоке)',
              wantedArtist: 'Somebody',
              wantedSeconds: 190,
            ),
            greaterThanOrEqualTo(60),
          );
        });
      });

      test('a track with no artist to check is still matchable', () {
        // Nothing to hold a candidate against, so the rule must not apply:
        // refusing everything for failing to match "unknown artist" would
        // leave these with no way to be downloaded at all.
        expect(
          TrackMatcher.scoreCandidate(
            _candidate(
              title: 'Dancing on the Edge',
              artist: 'Whoever',
              seconds: 200,
            ),
            title: 'Dancing on the Edge',
            artist: 'Unknown artist',
            duration: const Duration(seconds: 200),
          ),
          greaterThanOrEqualTo(60),
        );
      });
    });

    // The list a person looked at and did not believe: searching for "RADIO
    // TAPOK - Black Betty" put "Чёрный октябрь" — a different song of theirs
    // entirely — above their Black Betty, which is the only upload of it.
    group('the right artist, the wrong song', () {
      int forTapok(SourceTrack candidate) => TrackMatcher.scoreCandidate(
            candidate,
            title: 'Black Betty',
            artist: 'RADIO TAPOK',
            duration: const Duration(seconds: 168),
          );

      // How their whole catalogue is titled, and what the parser makes of it.
      final theirCover = _candidate(
        title: 'Black Betty (Cover by Radio Tapok | на русском)',
        artist: 'Spiderbait',
        seconds: 168,
        uploader: 'RADIO TAPOK',
        variant: TrackVariant.cover,
      );
      final otherSong = _candidate(
        title: 'Чёрный октябрь (Lyric Video 2022)',
        artist: 'RADIO TAPOK',
        seconds: 168,
      );

      test('an unrelated song by the same artist is not confident', () {
        // Exact artist, agreeing length, original variant — everything but the
        // one field that says which song it is.
        expect(forTapok(otherSong), lessThan(60));
      });

      test('and does not outrank the song that was asked for', () {
        expect(forTapok(otherSong), lessThan(forTapok(theirCover)));
      });

      test('their own cover is the recording, not a downgrade', () {
        expect(forTapok(theirCover), greaterThanOrEqualTo(60));
      });

      test("but somebody else's cover still is a downgrade", () {
        // The narrowness of the rule: no RADIO TAPOK anywhere on the upload.
        final stranger = _candidate(
          title: 'Black Betty (Cover)',
          artist: 'Spiderbait',
          seconds: 168,
          uploader: 'Some Covers Channel',
          variant: TrackVariant.cover,
        );
        expect(forTapok(stranger), lessThan(forTapok(theirCover)));
      });
    });

    group('noise words the request asked for', () {
      // "mix" is inside "remix", so every upload of a track the user imported
      // *because* it is a remix lost 25 points for being one. Live scores for
      // "Krusty Krab Spongebob Trap Remix Vine Theme" came back at -5.
      int wanted(SourceTrack candidate) => TrackMatcher.scoreCandidate(
            candidate,
            title: 'Krusty Krab Spongebob Trap Remix Vine Theme',
            artist: 'William Jacobs',
            duration: Duration.zero,
          );

      test('a remix asked for by name is not penalised for being one', () {
        expect(
          wanted(_candidate(
            title: 'Krusty Krab Spongebob Trap Remix Vine Theme',
            artist: 'Aditya Bajpai',
            seconds: 121,
            variant: TrackVariant.remix,
            // The upload credits the artist the request named. Needed since a
            // candidate nothing at all vouches for can no longer clear the
            // threshold on its title alone; this test is about the noise-word
            // penalty, so it is given the artist evidence to keep it there.
            uploader: 'William Jacobs',
          )),
          greaterThanOrEqualTo(60),
        );
      });

      test('the remix label itself still costs nothing', () {
        // The point of the group, isolated from the artist rule: the same
        // upload must not score lower for carrying the variant the request
        // asked for by name.
        int forVariant(TrackVariant variant) => wanted(_candidate(
              title: 'Krusty Krab Spongebob Trap Remix Vine Theme',
              artist: 'William Jacobs',
              seconds: 121,
              variant: variant,
            ));
        expect(
          forVariant(TrackVariant.remix),
          greaterThanOrEqualTo(forVariant(TrackVariant.original)),
        );
      });

      test('an actual mix compilation still is', () {
        expect(
          TrackMatcher.scoreCandidate(
            _candidate(
              title: 'Blue Monday',
              artist: 'New Order',
              seconds: 449,
              uploader: 'Best 80s Mix',
            ),
            title: 'Blue Monday',
            artist: 'New Order',
            duration: const Duration(seconds: 449),
          ),
          lessThan(
            TrackMatcher.scoreCandidate(
              _candidate(
                title: 'Blue Monday',
                artist: 'New Order',
                seconds: 449,
                uploader: 'New Order Official',
              ),
              title: 'Blue Monday',
              artist: 'New Order',
              duration: const Duration(seconds: 449),
            ),
          ),
        );
      });

      test('a word that merely contains a noise word is left alone', () {
        // "loop" inside "Loopers", which used to cost 25 points.
        expect(
          TrackMatcher.scoreCandidate(
            _candidate(
              title: 'Blue Monday',
              artist: 'New Order',
              seconds: 449,
              uploader: 'Loopers Records',
            ),
            title: 'Blue Monday',
            artist: 'New Order',
            duration: const Duration(seconds: 449),
          ),
          TrackMatcher.scoreCandidate(
            _candidate(
              title: 'Blue Monday',
              artist: 'New Order',
              seconds: 449,
              uploader: 'Serious Records',
            ),
            title: 'Blue Monday',
            artist: 'New Order',
            duration: const Duration(seconds: 449),
          ),
        );
      });
    });
  });

  group('TrackMatcher variant matching', () {
    // The "other versions" browser used to fall back to the raw search results
    // whenever nothing matched, so a tab for a variant nobody had ever made
    // filled up with unrelated songs — a slowed edit of a different track by a
    // different artist, offered under "Sped up".
    bool plausible(
      SourceTrack candidate, {
      TrackVariant wanted = TrackVariant.slowed,
      String title = 'Blue Monday',
      String artist = 'New Order',
    }) =>
        TrackMatcher.isPlausibleVariant(
          candidate,
          title: title,
          artist: artist,
          wanted: wanted,
        );

    test('accepts the same song in the requested form', () {
      expect(
        plausible(_candidate(
          title: 'Blue Monday (slowed + reverb)',
          artist: 'New Order',
          seconds: 520,
          variant: TrackVariant.slowed,
        )),
        isTrue,
      );
    });

    test('a length that differs is fine: that is what slowing down means', () {
      expect(
        plausible(_candidate(
          title: 'Blue Monday [slowed]',
          artist: 'New Order',
          seconds: 700,
          variant: TrackVariant.slowed,
        )),
        isTrue,
      );
    });

    test('rejects a different song in the right form', () {
      expect(
        plausible(_candidate(
          title: 'Sweater Weather (slowed + reverb)',
          artist: 'The Neighbourhood',
          seconds: 500,
          variant: TrackVariant.slowed,
        )),
        isFalse,
      );
    });

    test('rejects the right song by the wrong artist', () {
      expect(
        plausible(_candidate(
          title: 'Blue Monday (slowed)',
          artist: '8 Bit Arcade',
          seconds: 500,
          variant: TrackVariant.slowed,
        )),
        isFalse,
      );
    });

    test('rejects a different variant than the one asked for', () {
      expect(
        plausible(
          _candidate(
            title: 'Blue Monday (slowed + reverb)',
            artist: 'New Order',
            seconds: 520,
            variant: TrackVariant.slowed,
          ),
          wanted: TrackVariant.spedUp,
        ),
        isFalse,
      );
    });

    test('the uploader can vouch for the artist', () {
      expect(
        plausible(_candidate(
          title: 'Blue Monday (nightcore)',
          artist: 'Nightcore Zone',
          seconds: 300,
          uploader: 'New Order fan uploads',
          variant: TrackVariant.nightcore,
        ), wanted: TrackVariant.nightcore),
        isTrue,
      );
    });
  });

  group('Ids', () {
    test('generates valid v4 uuids', () {
      final uuid = Ids.uuid();
      expect(
        RegExp(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ).hasMatch(uuid),
        isTrue,
        reason: uuid,
      );
    });

    test('uuids do not repeat', () {
      final generated = {for (var i = 0; i < 500; i++) Ids.uuid()};
      expect(generated, hasLength(500));
    });

    test('makes file names safe for Windows', () {
      expect(Ids.safeFileName('AC/DC: Back in Black?'), 'AC-DC- Back in Black-');
      expect(Ids.safeFileName('CON'), '_CON');
      expect(Ids.safeFileName('trailing dots...'), 'trailing dots');
      expect(Ids.safeFileName(''), 'untitled');
    });

    test('match keys ignore punctuation and bracketed noise', () {
      expect(
        Ids.matchKey("Don't Stop Me Now (Remastered 2011)"),
        'dont stop me now',
      );
    });
  });
}
