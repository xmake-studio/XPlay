# XPlay — how it is built

The developer's side: design decisions, building from source, the sync server,
and the details of importing. What the app does and how to install it is in the
[README](../README.md), in Russian.

---

A music player for Windows and Android: everything stored locally, no
subscriptions, no streaming, no telemetry. Import from YouTube, SoundCloud,
Bandcamp, Audius, the Internet Archive, Spotify and Deezer, download once at a
quality you choose, and sync the library between your devices through a server
you run yourself.

---

## Why it is built this way

A few decisions shape everything else.

**Downloads are never transcoded.** YouTube already serves Opus at roughly 50,
70 and 160 kbps. XPlay copies the stream it wants straight to disk. Opus at
160 kbps matches MP3 320 for quality at about half the size, so there is
nothing to gain from re-encoding and plenty to lose. It also means the
download screen can show a real byte total instead of a guess, because the
source reports exact stream sizes.

**One long video is downloaded once.** Compilation videos with a track list in
the description are split into separate tracks that all point into the same
file with their own start and end offsets. No ffmpeg, no bundled encoder, no
thirty copies of the same two hours of audio.

**When the connection is refused, take the other road.** YouTube decides about
an address rather than about an app. Once a network is on the wrong side of
that decision, its ordinary stream URLs serve exactly 1,048,576 bytes and
refuse the rest — a budget spent per video, per address, which smaller windows,
fresh URLs and fresh visitor ids were all measured against and none of them
reset. A proof-of-origin token does not lift it either.

What does lift it is asking through a different protocol. The same audio is
also published as an HLS playlist: a few dozen segments of a few hundred
kilobytes, each its own URL, and those transfer whole and at full speed from
the same refused address. So when the app finds the budget in force it fetches
the playlist renditions instead and concatenates their segments, which are raw
AAC once their ID3 tags come off — no demuxing, no ffmpeg, still nothing
transcoded. The file lands as `.aac` rather than `.webm`, and the library
records it honestly as AAC.

Not every video is offered HLS, and for the rest there is one route left that
works for all of them. YouTube's own web player is not under the budget,
because its requests carry a proof of origin minted by attestation code that
only a real browser runs. That proof cannot be forged, borrowed by another
client, or minted out of process — all three were tried and measured.

So the app carries a browser engine and lets YouTube attest it. Nothing is
shown and nothing is downloaded through it: it loads one page, plays a few
muted seconds so the player mints a session, and hands the session over. Every
byte of every track is then fetched by the app itself, in its own process. A
seventy-minute upload comes down in about thirty seconds this way, from the
same connection that refuses byte 1,048,577 of it by every other route.

That happens automatically, the first time a download needs it. There is
nothing to install, no extension, and nothing to keep open. See
`sources/youtube_attestation.dart` for what the engine does and
`sources/youtube_sabr.dart` for the protocol the app then speaks, both of which
document what was measured rather than assumed.

There is still a plain detour for anyone who would rather the app never opened
a browser engine at all: *Settings → YouTube* sends only YouTube's traffic
through a proxy, which moves the address the decision was made about. And the
extension in `extension/` remains for saving the video you happen to be
watching. Either way the track lands as an ordinary library entry with its
YouTube link recorded, so the next device to sync downloads it the ordinary
way.

**Audio never leaves your devices.** The sync server holds the track list,
track details and source links — not the music. That is what lets a library far
larger than a small VPS's disk sync happily through one.

**No animations except scrolling and the playing marker.** Route transitions
are instant, ripples are off, `MediaQuery.disableAnimations` is set app-wide —
which collapses Flutter's implicit animations to zero duration — and even
switching theme is a cut rather than a 200 ms cross-fade.

The one exception is the three little bars on whatever is playing, in the track
list and on the playlist the queue came from. Held still they are
indistinguishable from an icon, and "which of these forty rows is the one I am
listening to" is the question they exist to answer. They are driven by an
explicit controller with `AnimationBehavior.preserve`, because the app-wide
`disableAnimations` would otherwise run them twenty times too fast rather than
not at all. A widget test can freeze them with `stillPlayingBars()`: an
animation that never settles turns `pumpAndSettle` into a timeout.

**One palette, two brightnesses.** Every colour is named once, as a role
(`textSecondary`, `accentWash`), and a widget asks the theme for it rather than
hard-coding a hex value. That is what lets the same screens render in light or
dark. XPlay follows the OS by default; *Settings → Appearance* overrides it.

**Errors are written for a person.** Every failure carries a plain-language
message *and* a hint about what to do. Layers below the UI never throw raw
exceptions across their boundary.

---

## Layout

```
XPlay/
├─ packages/xplay_core/   Pure Dart domain layer. No Flutter, no I/O.
│                         Shared verbatim by the app and the server, which is
│                         what stops their idea of a "track" drifting apart.
├─ app/                   Flutter app for Windows and Android.
├─ server/                Sync server. Compiles to one native binary.
├─ extension/             Chrome extension. A Save to XPlay button on YouTube,
│                         and one that sends lists from streaming services.
├─ docs/                  This file, and the README's screenshots.
└─ tool/                  Setup scripts.
```

### Inside `app/lib`

| Directory    | Holds                                                     |
|--------------|-----------------------------------------------------------|
| `core/`      | Theme, formatting, ids, logging. No feature logic.        |
| `data/`      | SQLite DAOs, file storage, settings, repositories.        |
| `sources/`   | External providers behind small interfaces.               |
| `downloads/` | Queue runner and the byte-level downloader.               |
| `imports/`   | Turning a pasted link into library entries.               |
| `playback/`  | Audio engine, DSP, queue orchestration, OS media controls.|
| `sync/`      | Client half of the sync protocol.                         |
| `features/`  | One directory per screen.                                 |
| `ui/`        | Shell and shared widgets.                                 |

Dependencies point downward only: `features` may use `data`, `data` never uses
`features`.

---

## Setup

Requires **Flutter 3.44+**. On Windows you also need Visual Studio with the
*Desktop development with C++* workload, and Developer Mode enabled
(`start ms-settings:developers`) so Flutter can create plugin symlinks.

```bash
git clone <your-repo> XPlay && cd XPlay
```

For Android, without installing Android Studio:

```bash
powershell -ExecutionPolicy Bypass -File tool/install-android-sdk.ps1
```

The script stops and tells you what to run if the SDK licences have not been
accepted yet — that step has to be done by a person:

```bash
D:\dev\android-sdk\cmdline-tools\latest\bin\sdkmanager.bat --licenses --sdk_root="D:\dev\android-sdk"
```

Building the Windows app also needs a Rust toolchain, because the Windows
media-key integration (`smtc_windows`) is a Rust plugin. Nothing Rust ships
inside the app:

```bash
winget install --id Rustlang.Rustup -e
```

And the NuGet command line, which the built-in browser engine's plugin uses to
fetch the WebView2 headers at build time. Without it the Windows build stops
with `NUGET-NOTFOUND` and a wall of MSBuild noise that does not name the actual
problem:

```bash
winget install --id Microsoft.NuGet -e
```

The engine itself needs nothing installed at run time: WebView2 ships with
Windows 11, and on Android the system WebView is already there.

A build that stops before it reaches the app, in either of these two ways, has
left the engine out rather than failed outright — and an app without the engine
still runs, still imports, and fails every download that needs attestation. So
if downloads stop working, check that `flutter_inappwebview_windows_plugin.dll`
is sitting next to `xplay.exe` before looking anywhere else. Visual Studio 2026
also compiles that plugin's `<experimental/coroutine>` include as a hard error;
`windows/CMakeLists.txt` defines the flag that reopens it.

### Run it

The quickest path is `build-and-run.bat` in the repository root: double-click
it, and it closes a running XPlay, builds the release, copies it to
`dist\windows` and starts it. `build-and-run.bat debug` runs `flutter run`
instead, with hot reload; `build-and-run.bat start` starts the last build
without building.

The packaging script does the same build and copy without starting anything:

```bash
powershell -ExecutionPolicy Bypass -File tool/package-windows.ps1
```

That produces `dist\windows\xplay.exe`. Double-click it, or make a shortcut.
Copy the **whole** `dist\windows` folder if you move it — the exe needs the
DLLs and `data` folder beside it.

To build by hand instead, note that `cd app && flutter ...` does **not** work
in Windows PowerShell: `&&` is a parse error there. Use two commands.

```bash
cd app
```

```bash
flutter run -d windows
```

Flutter leaves its own output at
`app\build\windows\x64\runner\Release\xplay.exe`, which is why it looks like
nothing was produced if you only check the project root.

For Android:

```bash
flutter build apk --release --split-per-abi
```

APKs land in `app\build\app\outputs\flutter-apk\`. Install
`app-arm64-v8a-release.apk` on any phone from the last several years.

### If the build or launch fails

**"Building with plugins requires symlink support"** — turn on Developer Mode
(`start ms-settings:developers`).

**Rust or cargo not found** — `smtc_windows` is a Rust plugin. Install rustup
and open a new terminal so `%USERPROFILE%\.cargo\bin` is on PATH.

**"Couldn't resolve native function 'sqlite3_initialize'"** — `build\native_assets`
was deleted or is stale. It holds the mapping from sqlite3's FFI asset to its
DLL, and nothing regenerates it on an incremental build. Fix with a clean
rebuild:

```bash
flutter clean
```

```bash
flutter build windows --release
```

**libmpv "Integrity check failed"** — CMake's downloader silently wrote a
zero-byte file. Delete
`app\build\windows\x64\mpv-dev-*.7z` and build again. XPlay downloads a second,
larger libmpv of its own; if that one is the one complaining the message names
it, and the fix is the same file in the same folder.

**The effects sheet says the reverb is unavailable, on Windows** — the bundle
is running `media_kit`'s libmpv rather than the full one. Check
*Settings → Diagnostics* for the line naming the backend, and rebuild: the swap
happens at install time, so a bundle assembled before that change keeps the old
DLL.

### Tests

```bash
cd packages/xplay_core && dart test
```

```bash
cd app && flutter test
```

```bash
cd server && dart test
```

The app's suite runs offline and deterministically. It uses a real in-memory
SQLite database, the real repository, the real queue runner and the real
byte-level downloader against a throwaway media root — only the providers and
the audio backend are faked, because those are the only genuine seams. Shared
setup lives in `app/test/support/`.

The README's screenshots are drawn from a made-up library by
`flutter test tool/readme_screenshots.dart`, on Windows.

A second suite talks to the live services. It is skipped by default so an
outage at YouTube never looks like a broken build:

```bash
cd app && flutter test test/manual --run-skipped
```

That one really downloads tracks end to end and checks the bytes landed. Its
fixtures are deliberately awkward — a seventy-minute compilation with a
twenty-track list in its description, imported, split and transferred in full —
because the interesting YouTube failures only show up past the first megabyte,
and a test that reads a short prefix passes straight through them.

One suite in there talks to libmpv rather than to the network, because the fake
audio engine cannot fail the way the real one did, and it skips itself unless
the Windows app has been built at least once — that build is what downloads
libmpv.

The filter chains have their own harness, because unit tests cannot reach them:
they are strings handed to another process, and every mistake in one fails
silently, leaving an effect that looks switched on and does nothing. It renders
audio through the real thing and measures what comes out — that a click grows a
decaying tail, that 0.85x really runs 1.18 times longer with the pitch
unmoved, that an octave up is 880 Hz. It needs the matching `mpv.exe` from the
release named in `libmpv_full.cmake`:

```bash
cd app && dart run tool/verify_dsp.dart /path/to/mpv.com
```

The Spotify cases need your own app credentials and skip themselves without
them:

```bash
$env:XPLAY_SPOTIFY_ID = "..."; $env:XPLAY_SPOTIFY_SECRET = "..."
```

---

## The sync server

Runs on anything with a few hundred megabytes of RAM. It stores metadata, so
its disk use stays tiny however large your library gets.

```bash
cd server
dart compile exe bin/xplay_server.dart -o xplay-server
```

Copy the single binary to your VPS, then:

```bash
./xplay-server adduser yourname
```

```bash
./xplay-server serve --database /var/lib/xplay/xplay.db
```

It binds to `127.0.0.1` by default. **Put HTTPS in front of it** — Caddy or
nginx as a reverse proxy. The app refuses to send your password over plain
`http` to anything other than localhost unless you explicitly opt in, and that
refusal is there for a reason.

Then in the app: *Settings → Sync*, enter the address, username and password.

### Security

- Passwords hashed with PBKDF2-HMAC-SHA256, 210 000 iterations, per-password salt.
- Session tokens are stored **hashed**; a stolen database cannot be used to impersonate anyone.
- Unknown usernames and wrong passwords produce byte-identical responses, so the API never reveals which accounts exist.
- Repeated failures lock an account out for fifteen minutes.
- No endpoint that touches data is reachable without a valid token.
- Changing a password signs out every device.
- Uploads are refused unless an explicit per-account quota is set.

### Commands

| Command                              | Does                                        |
|--------------------------------------|---------------------------------------------|
| `serve`                              | Runs the server                             |
| `adduser <name> [--quota MB]`        | Creates an account                          |
| `passwd <name>`                      | Changes a password, signs out all devices   |
| `quota <name> <MB>`                  | Sets the upload allowance                   |
| `users`                              | Lists accounts and their usage              |

### Syncing without a server

*Settings → Manual sync* writes the same thing a push carries — your tracks,
what you have starred and played, and your playlists — to a zip you move
between devices yourself.

Importing one **merges** it; it is not a restore. Songs the archive does not
mention stay, songs it adds are added, and where both libraries changed the
same song the newer change wins and play counts add up — the same rules the
server applies, run against a file.

The one thing a file cannot assume is that both sides mean the same thing by an
id. Two libraries built separately give the same song two different ones, so an
id XPlay does not recognise is looked up the way an import is: by every source
the track has been known by, then by artist and title. A song already here is
recognised rather than duplicated. Deletions are the exception — a tombstone
only ever matches on its id, because a guess is not enough to remove a song on.

Audio files are not in the archive, for the same reason they never reach the
server. Anything new arrives ready to download.

### Syncing across the local network

Devices sync directly with each other once they have been paired; nothing is
exchanged between devices that have not. *Settings → LAN sync* lists every XPlay
on the network. Clicking one makes it show a six-digit code; typing that code
here pairs the two, and from then on they exchange everything that changed
whenever they see each other — tracks, stars, play counts, playlists, covers and
audio files. *Unpair* on either one ends it on both.

**Discovery.** Every running instance announces its name and port over UDP
(50505), to the general broadcast address and to the local network's own, so a
VPN that has taken the general route does not hide it.

**Pairing.** The code is never sent. Both sides run SPEKE — a Diffie-Hellman
exchange whose generator is derived from the code — so a recorded pairing cannot
be used to guess the code, and somebody taking part gets one guess per attempt.
Three wrong codes discard it, and it lives for two minutes. The result is a
random 256-bit secret each device keeps in `lan_paired_devices`.
See `sync/lan_pairing.dart`.

**Every request after that** is signed with the secret (HMAC-SHA256), over the
receiver's session id, a nonce used once, the path and the body. Answers and
files carry a signature of their own. Before anything about the library is sent,
the receiver has to prove it holds the secret. Unsigned requests get a 401.

The limit is that contents are signed but **not encrypted**: somebody able to
record traffic on the same network could read track names and copy the audio in
transit. They cannot join in or change anything.

**Merging** uses the server's rules, so the two can be used together. Stars
follow the most recent explicit star or unstar. Independent imports of one song
are matched by source, or by artist, title, variant and duration within two
seconds; each device keeps its own ids and files. A song no paired device has a
file for is queued as an ordinary download.

All paired devices need protocol v4. Older versions, which synced with anybody
on the network, are ignored, so update every device and pair them once.

---

## Importing

| Paste this                                   | XPlay does                                                |
|----------------------------------------------|-----------------------------------------------------------|
| A YouTube video link                         | Imports one track                                         |
| A YouTube playlist link                      | Imports the whole playlist, optionally as a playlist      |
| A long video with a track list               | Offers three ways to treat it — see below                 |
| A SoundCloud track, set, profile or likes    | Imports it, every track at once                           |
| A Bandcamp track, album or artist page       | Imports it — an artist page is their whole discography    |
| An Audius track, playlist, album or profile  | Imports it                                                |
| An Internet Archive item                     | Imports every recording in it, FLAC where there is one    |
| A Spotify playlist / album / track           | Reads the track list, then finds each song to download    |
| A Deezer playlist / album / track / artist   | The same as Spotify, with no credentials needed           |
| A page on Spotify, Deezer, Yandex Music or Zvuk, through the extension's button | The same, with no credentials and nothing to paste |
| Anything else                                | Searches every enabled source at once, and you pick       |

Or pick *Spotify export* to take playlists and Liked Songs straight out of the
data zip Spotify sends you — no credentials needed. See below.

Everything is ticked when the preview appears, and you can untick whatever you
do not want before importing — for a playlist, a compilation or a search alike.

Local files go through *Add files*, where the title and artist are guessed from
the filename and you can correct them before importing.

### Your whole Spotify account

*Spotify export* takes the zip Spotify emails when you ask for your data under
*Privacy Settings → Download your data*, or the folder you unpacked it into.
That file has what no link and no API key can reach: every playlist you own,
private ones included, and your Liked Songs.

The dialog lists what it found — each playlist with its track count, and Liked
Songs — everything ticked, so taking a subset is a matter of unticking. Liked
Songs become a playlist of their own unless you would rather they just landed
in the library. Downloading can be left off, which imports the track lists
alone and leaves the audio for later.

Podcast episodes and rows Spotify has emptied out are skipped and counted, a
song listed twice is imported once, and a song in three playlists is stored
once and shared between them. Like a pasted Spotify link, the export carries no
audio: each song is matched to a source that has some, at download time.

An export is thousands of tracks, so the queue is built for that size: rows are
written in one transaction and announced once rather than per track, the
downloads screen is handed the head of the queue instead of all of it, progress
updates are coalesced so the cost of drawing does not scale with the number of
transfers, and pause, resume and *Retry all* are single statements. A track
with no length — which is every track in an export — costs one search to match
rather than three, and takes its real length from the recording it matched.

### One long video with a track list

Three choices, because the obvious one is not always the right one:

**Keep as one track** — the video becomes a single entry.

**Split by timecodes** — the video is downloaded once and each song plays a
slice of it. Exact, and by far the smallest download.

**Use the track list only** — reads the names out of the description and finds
each song at its own source, ignoring the video entirely. Timecodes in a
description are typed by hand and are routinely a second or two out, and plenty
of mixes are beat-matched or cross-faded so there is no clean cut to make at
all. Both are barely noticeable played in order and ruinous on shuffle, where
every track starts with the tail of whatever preceded it in the mix. This costs
a bigger download and gets you separate, whole recordings.

### When YouTube starts refusing

A large import is thousands of searches in an afternoon, and Google notices.
Two things happen when it does.

The whole queue backs off **together** — 30 seconds, then 2, 5 and 15 minutes
while refusals keep coming — instead of each job retrying on its own schedule
and every refused request extending the block. While it recovers, one track
downloads at a time, and full speed comes back on its own after a run of clean
downloads. Being refused never counts against the track: it goes back in the
queue with its attempts intact, so a bad hour cannot leave hundreds of songs
marked permanently failed. The downloads screen says what is happening and
counts the wait down, with a *Try now* if you would rather not wait.

The second thing is **SoundCloud**, tried when YouTube will not answer or has
nothing convincing. Its catalogue covers what YouTube handles worst — remixes,
slowed and sped-up edits, phonk, anything that lives on one upload rather than
a label's channel — and it tolerates a bulk import far better. Measured against
a real imported library it finds and downloads about seven tracks in ten; what
it cannot serve is mostly label-distributed releases, which are encrypted there
and are exactly the ones YouTube does have. Whichever source matched a track is
the one that resolves and serves its bytes. No credentials are needed; the
public client id is read out of SoundCloud's own web player,
which is also the part most likely to break when they redeploy:

```bash
flutter test test/manual/soundcloud_live_test.dart --run-skipped
```

Spotify needs your own app credentials from
[developer.spotify.com](https://developer.spotify.com) — free, and set in
*Settings → Imports*. XPlay uses the Client Credentials flow: it reads public
playlist contents and never signs in to your account.

### More places to look

YouTube and SoundCloud between them have most of what people import, and
nothing at all of a good deal of the rest — which is where a track ends up on
the wrong-matches list, or matched to the wrong upload. Three more sources
serve audio, and each covers a different gap:

| Source | Good for | Audio |
|---|---|---|
| **Bandcamp** | The artist's or label's own release, under its real title and running order. Independent, electronic, metal. | 128 kbps MP3, as the page's player streams it |
| **Audius** | An open service with its own catalogue of electronic and hip-hop uploads, edits and remixes. | MP3, usually 320 kbps |
| **Internet Archive** | Live concerts, netlabels, old records, radio. | The uploader's original — often FLAC — or the MP3 and Ogg made from it |

None of them needs an account or a key. Bandcamp is read the way its own pages
are: every track and album page carries its player data, including a stream
per track, and that is what gets copied. Audius publishes an open API for
third-party players and asks only that a client name itself. The Archive states
the exact size of every file, so an import from it shows a real total rather
than an estimate, and *Best available* keeps the lossless original.

All of them are searched **at the same time** as YouTube, so a source costs
only its own response time rather than adding to everyone else's. YouTube keeps
its preference — the first source with a good enough match wins — and the
others are what a track falls through to when YouTube has nothing convincing,
refuses, or hands over something that will not download. The search box and
the versions browser ask all of them too, and label each result with where it
came from, because choosing between two uploads of a song is partly choosing
between the places they live.

*Settings → Sources* has a switch per source. A switch changes where XPlay
*looks* — the matcher, the search box, the versions browser and the source
picker — and nothing else: a link pasted from a source that is off still
imports, and a track already matched to one still downloads. The Internet
Archive starts off, because answering a search means opening several uploads to
see what is inside them, which is slow to wait on for every song of a large
import and rarely turns up current music. Its links work regardless.

**Whole collections in one link.** A SoundCloud set, a profile's uploads or
everything it has liked; a Bandcamp album or an artist's entire discography;
an Audius playlist or profile; an Archive item — each imports in one paste,
already pointing at the upload it came from. Deezer links read like Spotify
ones — a track list, matched to audio as it downloads — but need no
credentials at all: a public Deezer playlist is readable straight from the
link, which makes it the easy route for moving a streaming library across.

The offline suite pins every one of these adapters to the shapes the services
answered with. Bandcamp is read off web pages rather than an API, and pages
change without notice, so there is a live suite for all of them:

```bash
flutter test test/manual/more_sources_live_test.dart --run-skipped
```

---

## Notable pieces

**Volume** uses a decibel curve rather than a linear one. At the halfway point
the slider sits at −30 dB, roughly a third of the perceived loudness of full
scale, so the whole travel is useful instead of just the top fifth.

**Shuffle** has four modes: off, plain random, a smart shuffle that keeps the
same artist apart, and a "rediscover" mode weighted toward tracks you have
played least.

**Effects** are realtime: a ten-band equaliser at the ISO frequencies, playback
speed, pitch in semitones, a reverb, and a loudness match. Speed and pitch are
independent — turn pitch preservation off and slowing a track lowers its key
like tape, which is what people usually want for slowed edits.

**Evening out track loudness** is off by default and lives with the effects. It
is `dynaudnorm` with a fifteen-second smoothing window either side, which moves
the whole track rather than pumping its quiet passages up to meet its chorus —
a level match, not a compressor. Like the reverb it needs a real libavfilter, so
it is a desktop feature and the switch says so on Android. A proper ReplayGain
scan, measuring each file once and storing one number, would be better and is
not something a realtime filter can do.

All of it is one libavfilter graph plus mpv's `speed` property, handed to
libmpv. XPlay owns that graph exclusively, because `media_kit`'s own
`setRate`/`setPitch` write the same property and would silently wipe the EQ.

*Windows bundles its own libmpv*, from the same build the official Windows mpv
ships, and that is why: the audio-only libmpv `media_kit` provides has exactly
one usable audio filter compiled in. It has no `rubberband`, so the best
stretcher available is `scaletempo2`, which warbles on dense music; and nothing
in it can delay a sample, which is the one thing a reverb cannot be built
without. The swap costs about 100 MB in the installed bundle. See
`app/windows/libmpv_full.cmake`.

**Changing speed** therefore goes down whichever of three paths fits, because
they are not interchangeable:

| What you asked for | How it is done | Why |
| --- | --- | --- |
| Speed, pitch preserved | `rubberband` | Phase-vocoded; no chopping |
| Speed *and* pitch together (tape) | Resampling | Exact — no stretcher runs at all |
| Pitch in semitones, tempo held | `rubberband`, same pass | One stage instead of two |

Android has no equivalent libmpv to drop in, so it falls back to `scaletempo2`
and hides the reverb; the app probes the backend at startup rather than
assuming. *Settings → Diagnostics* says which one it found.

**Reverb** is a convolution against an impulse response XPlay synthesises from
the settings — decay, size, damping, pre-delay and stereo width — rather than a
chain of echoes. Echo chains are what a filter graph makes easy, and they sound
like echoes; a room's impulse response is noise under an envelope, with early
reflections whose spacing is the size cue and a treble that dies before the
bass does. Generating it takes a few milliseconds and no audio files ship with
the app. The five presets are starting points, `Slowed` being the one the
feature exists for.

Moving a reverb slider rewrites the filter chain, which restarts the convolver,
so those changes are coalesced to a few a second rather than applied per frame.
mpv's `af-command` would avoid the rebuild, but it reports failure against this
build for every filter and command tried, and a control that silently does
nothing is worse than one that clicks.

**Playlists** are the sidebar. Every one you have is listed down the left under
*Library*, and settings, downloads and find-music sit as icons beside the
wordmark rather than as destinations of their own — a music library is made of
music, not of tools. Hovering a playlist turns its cover into a play button, so
one can be started without being opened, and opening one happens *inside* the
shell: the sidebar and the player bar stay exactly where they were. The
boundary between the sidebar and the tracks can be dragged, and stays where you
put it; double-clicking it goes back to the default.

**Artists and albums** are pages. Clicking an artist — in the player bar, in the
full player, or from any track's menu — opens what you have by them, in album
order, with everything a track list can normally do. An album opens the same
way. Both are scoped to your library: this shows what you *have*, not a
catalogue, because playing what you have not downloaded is a different feature.

**A track's details can be corrected.** *Edit details* on any track fixes the
title, the artist, the featured artists and the album, and offers to look the
cover and lyrics up again under the new name — which matters more than it
looks, because the title and artist are what the cover lookup, the lyrics
lookup and the source matcher all search on.

Imports write a playlist when you leave *Create a playlist* on, and you can make
your own, rename them, drag tracks into a different order, and add or remove
tracks from either the row menu or a selection. Deleting a playlist never
touches the tracks in it.

A playlist's cover is the thumbnail it was imported with, fetched once and
stored beside the music so it still draws offline. Without one — anything made
by hand — it is a mosaic of the first four *different* covers among its tracks:
different, because every chapter cut out of one video carries the same still,
and four copies of one image is not a preview of anything.

**Space** plays and pauses from anywhere, unless what has focus is a text box,
where a space is a space.

**Selecting several tracks** works in the library and inside a playlist: press
*Select tracks*, or long-press a row. Shift-click fills in the run between two
ticks. A selection can be deleted, downloaded again, added to or taken out of a
playlist, or sent back for another try at artwork and lyrics.

**Lyrics** come from LRCLIB, time-synced where available, and follow along as
the track plays. Scroll away and it stops fighting you for control.

Both the lyrics lookup and the cover-art lookup ask several times, with the
title loosened a step each time. This is not politeness: both services match on
the literal string, and both answer *nothing at all* for a title still carrying
a qualifier from its upload. `Never Gonna Give You Up [4K Remaster]` finds no
lyrics and no cover; `Never Gonna Give You Up` finds both. Video titles are full
of those, so an exact hit still costs one request and only a miss pays for the
fallbacks.

**Names are compared as text of any script, not as ASCII.** Everything that
matches a track against a search result — the source matcher, the cover-art
picker, the versions browser — reduces both names to a key first. That key used
to keep `[a-z0-9]`, which turns a Cyrillic, Greek or Japanese title into the
empty string, and an empty key compares *equal* to every other empty key: a
track called "Целуй меня" matched every candidate perfectly on both title and
artist, and was chosen — and given cover art — on duration alone. The key keeps
letters and digits of every script now, and both the matcher and the cover
picker refuse a comparison where either side reduced to nothing.

Searching your own library is Unicode-aware for the same reason and by a
different route: SQLite's `LIKE` and its `NOCASE` collation are both ASCII-only,
so the query calls a folding function registered from Dart instead. A search
also orders its results by relevance before the sort you chose — the artist you
typed first, then the title, and a hit that is only in the list of featured
artists last.

**Chapters** are windows onto one file, so playing one means starting libmpv
partway into a recording — and that start position has to travel *with* the
file, as mpv's own `start` option. A `seek` issued between opening a file and
playing it is silently discarded, and playback then begins at zero: every
chapter plays the first song in the compilation, with the position bar pinned
at zero until the playhead reaches where the track was meant to begin. Every
other length and offset in the player is in track coordinates rather than file
coordinates for the same reason.

**YouTube extraction** does not take the extractor's defaults, and the two
places it departs are both worth knowing about, because both fail in disguise.
The library fetches the ordinary watch page before resolving anything, and that
page now answers a plain HTTP client with a captcha and HTTP 429 — which the
library reads as rate limiting, so a fresh install reports being throttled
before it has downloaded a byte. XPlay skips the watch page and asks the
InnerTube player endpoint directly. Separately, the stream URLs handed to the
phone and tablet clients serve roughly the first megabyte and then answer 403
to every byte range past it; the headset client is the one whose URLs still
serve a whole file, and it only answers when the request carries a visitor id
fetched from `sw.js_data`. XPlay also walks the file in eight-megabyte ranges
itself rather than using the library's reader, whose recovery path for a
refused range goes back through the watch page.

**Download speed** comes from that ranged walk, and the numbers are worth
stating because they are counter-intuitive. A plain range-less `GET` of a
stream is served at roughly twice playback rate — one 3.27 MB track took 106
seconds — while the identical file read in ranged windows arrives at 2 to 4
MB/s. Ranging is not a workaround for the ten-megabyte ceiling so much as the
only full-speed way to read a YouTube stream at all. The request rate is not a
constraint in the way it looks: 480 InnerTube searches sent with no spacing,
240 of them across sixteen threads at 21.5 requests a second, were all answered
200, with no 429 at any rate reachable from one address. Bulk downloads are
therefore unpaced by default, and a thousand tracks take about half an hour
single-threaded rather than an afternoon.

The one thing that does get an install refused is **parallel ranges against a
single stream URL**. Eight at once finish that file roughly twice as fast and
burn the visitor id doing it — reproduced three times out of three, never once
by reading sequentially. The refusal lands on the *next* resolve as "sign in to
confirm you're not a bot", which is why it reads as an unrelated failure. It
attaches to the visitor id rather than to the address (a burnt id answered 0 of
5 player calls; ids minted seconds later from the same address answered 3 of
5) and it clears on its own within a couple of minutes, so XPlay answers it by
minting a new visitor id rather than by slowing down. Concurrency lives one
level up instead, across tracks: six at once, each walking its own file in
order, moved 62 MB in 14 seconds without a refusal.

All of the above is one address on one evening. The pacing machinery and its
settings entry are kept, switched off, as the dial to reach for if a long run
starts collecting refusals.

---

## Releasing

`.github/workflows/release.yml` builds everything and publishes a GitHub release
when a tag like `v0.2.0` is pushed. Started by hand from the Actions tab, it
builds the same files and leaves them on the run without publishing. The version
comes from the tag.

```bash
git tag v0.2.0
```

```bash
git push origin v0.2.0
```

| File                                | For                                   |
|-------------------------------------|---------------------------------------|
| `XPlay-<version>-windows.zip`       | Windows 10 and 11, extension included |
| `XPlay-<version>-android-arm64.apk` | Almost every phone                    |
| `XPlay-<version>-android-armv7.apk` | Old 32-bit phones                     |
| `XPlay-<version>-extension.zip`     | The browser extension by itself       |

Installed Windows copies find the release by themselves: they look at the latest
one every few hours, take its `-windows.zip` and check it against the SHA-256
GitHub publishes (`app/lib/update/app_updater.dart`,
`app/windows/runner/updater.cpp`). So the name of that file must not change, and a
broken release reaches everyone. Raise the version in `extension/manifest.json`
whenever the extension changes, or browsers keep the old one.

Android only installs an update signed with the same key as the version before
it. Create one key, once, and keep it somewhere safe:

```bash
keytool -genkeypair -v -keystore xplay.jks -alias xplay -keyalg RSA -keysize 4096 -validity 10000
```

Then add four repository secrets: `ANDROID_KEYSTORE_BASE64` (the file, in
base64), `ANDROID_KEYSTORE_PASSWORD`, `ANDROID_KEY_ALIAS` and
`ANDROID_KEY_PASSWORD`. Without them a release is published for Windows alone. For
local builds the same goes in `app/android/key.properties` (`storeFile`,
`storePassword`, `keyAlias`, `keyPassword`); without that file they are signed
with the debug key.

---

## Licensing and use

XPlay downloads from sources you point it at. Whether you may download a given
track depends on its licence and where you live; that judgment is yours. The
app has no built-in catalogue and ships no content.
