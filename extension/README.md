# Save to XPlay — browser extension

Keeps YouTube downloads working on a connection YouTube refuses — a VPN exit,
most often, and takes lists of songs from streaming services. It does three
things:

- adds a **Save to XPlay** button beside Like on YouTube and YouTube Music;
- fetches, in a background tab, any YouTube video XPlay's download queue cannot
  get on its own;
- adds a button on Spotify, Deezer, Yandex Music and Zvuk that sends the open
  track, album or playlist to XPlay.

Installing it is described in Russian in the [main README](../README.md).

## Installing

1. In XPlay: **Settings → Browser extension → Install in Chrome**. That copies
   the extension to a fixed folder, copies the folder's path to the clipboard,
   and opens Chrome's extensions page.
2. In Chrome, switch on **Developer mode** (top right).
3. Click **Load unpacked**, paste the path into the folder box (Ctrl+V) and
   press **Select Folder**.

That is all. The extension connects to XPlay by itself — no token to copy — and
XPlay's settings card says *A browser is connected*. Reload any YouTube tab that
was open before.

Works in Chrome, Edge, Brave and other Chromium browsers. When XPlay is updated,
the installed copy is refreshed and the browser picks it up the next time it
starts.

## Streaming services

Spotify, Deezer, Yandex Music and Zvuk serve their audio encrypted, and the
extension does not touch it. The button reads which songs a page holds — names,
artists, lengths — and XPlay finds each on a source that does offer it, as it
does for a pasted Spotify link.

On Spotify every row of a list has a small button of its own, shown on hover, and
so does the song playing. Rows with no song to send — local files, songs Spotify
has removed — are skipped, and the button says how many.

| Service | Where the list comes from |
|---------|---------------------------|
| Spotify | Its embed page, up to 100 songs. Longer and private playlists and Liked Songs are read by scrolling the page, so the tab has to stay in front. |
| Deezer | XPlay reads the link itself. Public playlists only. |
| Yandex Music | Its catalogue, asked from the worker without signing in. Public playlists only. |
| Zvuk | The site's own catalogue, asked from the page. |

## How it works

YouTube's web player no longer gets file URLs. It fetches audio and video in
segments through a protocol of its own (SABR), each request tied to the browser
session that made it. From an address YouTube has decided about, every other
route is refused: the stream URLs other clients are given fail at the first
byte, and the player's requests cannot be replayed from anywhere else.

What is never refused is the player itself, in the browser you watch YouTube
in. Whatever it plays, it has to download — so `page.js` watches its responses,
keeps the audio pieces, and files each at the byte offset its header gives.
Those pieces are byte ranges of the original file, so once every range is
present the result is the file itself, byte for byte.

It does not need real-time playback. The player fetches ahead of wherever it is
positioned, so seeking to the first missing byte, over and over, pulls a
three-minute song in under ten seconds. The player is muted and dropped to the
lowest picture quality while this happens, and put back where it was afterwards.

| File | Does |
|------|------|
| `page.js` | Runs in the page. Collects the audio the player downloads, and drives the player to fetch the rest. |
| `content.js` | Draws the button, and relays between the page and the worker. |
| `spotify-page.js` | Keeps the exact dates songs were added, out of the lists Spotify's page downloads for itself. |
| `services.js` | The button on the streaming services, and reading their lists. |
| `background.js` | Pairs with XPlay, hands files over, and works through XPlay's queue in a background tab. |
| `popup.html` | The window under the toolbar icon: connection status, saving the open page, and the port behind the gear. |
| `smoke.mjs` | Checks the scripts outside the browser, including a whole simulated collection. |

The app side is `app/lib/imports/browser_bridge.dart`.

## Talking to XPlay

Everything goes to `127.0.0.1:47713` from the extension's worker, never from the
page. The only other address it calls is `api.music.yandex.net`, for the page
whose button was pressed.

| Endpoint | For |
|----------|-----|
| `GET /hello` | Is XPlay there, and does it accept this token. |
| `POST /pair`, `GET /pair/<id>` | Getting the token. Answered at once for this extension's own id (fixed by the key in `manifest.json`); any other extension waits for *Allow* in XPlay's settings. Web pages are refused. |
| `GET /library?videoId=` | Whether the button should say *In XPlay*. |
| `POST /offer`, `POST /audio/<id>` | The button's save. |
| `POST /import` | A list of songs, or a Deezer link. |
| `GET /jobs` | Videos the queue wants from the browser. Polled every 30 seconds. |
| `POST /jobs/<id>/progress`, `/audio`, `/failed` | Working on one of them. |
| `GET /searches`, `POST /searches/<id>` | YouTube searches refused to XPlay, answered from YouTube's results page. Signed out first; with your account only if that fails. |

## Checking a change

There is no build step. Before reloading the extension, run:

```bash
node extension/smoke.mjs
```

## Updating

Chrome does not update an extension loaded from a folder. XPlay replaces the
files in the folder it set up, and the extension, which looks at its own
`manifest.json` every half minute, restarts itself when the version there is a
new one and nothing is being fetched. Pages that were already open need a reload.
A folder loaded from somewhere else is not touched by XPlay.

## When it does not work

**The button says "Connect XPlay"** — XPlay is not running, or the bridge is off
under *Advanced* in its settings. Click the extension's icon,
which says which.

**"The player never started fetching this video"** — the video does not play in
this browser either: it is private, region-blocked or needs a sign-in. Try
playing it by hand.

**"YouTube stopped sending this video after N%"** — try again. If it keeps
happening, the video probably does not play to the end in this browser either.

**The button does not appear** — reload the tab. If it is still missing,
YouTube has renamed the toolbar again; the selectors are `HOSTS` in
`content.js`.

## Limits

- Live streams are refused: there is no finished file.
- The audio is the stream the player chose — almost always Opus at about
  130–160 kbps, which is YouTube's best.
- Queue downloads need the browser open. XPlay waits about a minute for one to
  connect before giving up on a video.
