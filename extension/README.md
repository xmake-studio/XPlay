# Save to XPlay — browser extension

Adds a **Save to XPlay** button next to Like on YouTube and YouTube Music. The
browser fetches the audio using your own signed-in session and hands it to the
running XPlay app, which files it as an ordinary track — already downloaded,
with the video recorded as its source.

## The more useful half: lending the playback session

Fetching one track through the browser moves one track. Handing over a
**playback session** lets XPlay fetch anything itself.

YouTube serves a refused address exactly 1,048,576 bytes of any given video and
declines the rest — per video, per address, and nothing a client can do resets
it: not smaller ranges, not a fresh URL for every window, not a newly minted
visitor id. The one request that is not refused is the one YouTube's own player
makes, because its body carries a proof of origin minted by attestation code
only a real browser runs.

That proof cannot be forged in the app, and it cannot be moved between sessions
— but it can be lent. `page.js` captures it from the player's own request, pairs
it with the playback URL and ustreamer config for whichever video the app is
waiting on, and `content.js` hands the three over the bridge. XPlay does the
rest in its own process, at full speed: a seventy-minute upload arrives in about
forty seconds.

So one open YouTube tab drains a download queue of any length. The app publishes
what it is missing at `GET /wanted`; the tab answers each one with
`POST /playback`; the app fetches every file itself. Nothing large travels
through the browser on this path — only a few hundred bytes of session per
video.

Press play on any video once after opening the tab: the proof of origin is
captured from a real playback request, so a tab that has never played anything
has nothing to lend.

## Why it exists

YouTube's refusals are a decision about a *network address*, not about a
program. Once a connection is on the wrong side of that decision, every route
into the media closes for XPlay at once: the clients that hand out whole-file
URLs answer "sign in to confirm you're not a bot", the one that still answers
gives URLs that serve their first megabyte and refuse the rest, and a valid
proof-of-origin token changes none of it.

The browser on the same connection is not refused, because it is signed in and
holds a session YouTube issued itself, and because it is asking for exactly the
bytes it is already playing. This extension makes that browser the downloader
and leaves everything else — naming, artwork, lyrics, storage, sync — to XPlay.

The track that lands carries the real YouTube ref, so another device syncing the
same library downloads it the ordinary way instead of searching for it again.

## Installing

1. In XPlay: **Settings → Browser extension**. Leave it switched on and copy the
   pairing token.
2. In Chrome: open `chrome://extensions`, switch on **Developer mode**, choose
   **Load unpacked** and pick this `extension` folder.
3. Open the extension's **Options** (the puzzle-piece menu, or click its
   toolbar icon) and paste the token. Press **Test connection** — it should say
   it is paired.
4. Reload any YouTube tab that was already open.

Works in any Chromium browser with MV3: Chrome, Edge, Brave, Opera, Vivaldi.

## Using it

Open a video and press **Save to XPlay**. The button shows the percentage while
the audio is fetched, then *In XPlay* when the track is in the library. Pressing
it again on something already saved fetches it a second time and replaces the
file — that is the way to upgrade a copy that came down at a lower quality.

The button also reads the library when a page loads, so a song you already have
says so before you click.

## What it sends where

| To | What |
|----|------|
| `googlevideo.com` | The same ranged media requests the player makes, with your session. |
| `127.0.0.1:47713` | The video's title, channel, length, cover URL and the audio bytes. |

Nothing else leaves the browser. There is no server in the middle, no analytics,
and no code fetched at runtime.

It asks for two permissions beyond storage, both for the same reason. Chrome
describes `webRequest` as reading your browsing history: it is used for one
listener, restricted to `https://*.googlevideo.com/videoplayback*`, which exists
to see the proof-of-origin token the player is using. `declarativeNetRequest`
rewrites the User-Agent on requests this extension marks with an `xplayua`
parameter, and touches nothing else — `fetch` is forbidden from setting that
header itself, and googlevideo refuses a TV or Android client's URL fetched by
something calling itself desktop Chrome.

## How it works

| File | Does |
|------|------|
| `page.js` | Runs in the page's own world. Reads `movie_player.getPlayerResponse()` for the video's details and its audio stream list; watches `fetch`/`XMLHttpRequest` for the signed media URLs the player resolves for itself; and, when the page's own response carries no URLs at all, re-asks YouTube's player API as the embedded and TV clients, which are still handed files. |
| `content.js` | Draws the button, keeps it in place across YouTube's in-page navigation, and relays what the page knows to the worker. |
| `background.js` | Watches the tab's own media requests (through `webRequest`, which sees the ones the page cannot hook because the player makes them from a worker), chooses the stream, fetches it in 8 MB slices, and hands the result to XPlay over loopback. |
| `options.js` | The port and the pairing token. |
| `smoke.mjs` | Loads the worker outside Chrome and checks its wiring. |

There is no build step; the folder is loaded as it is. Before reloading it in
Chrome, run the check — a name deleted by an edit is invisible to `node --check`
and only surfaces as a failed save:

```bash
node extension/smoke.mjs
```

The app side is `app/lib/imports/browser_bridge.dart`, which explains the
protocol and why it is a loopback socket rather than a native-messaging host.
It listens on `127.0.0.1` only and refuses anything that does not carry the
token.

## When it does not work

**"YouTube gave this session N audio streams and a URL for none of them."** —
the page was handed server-driven playback: its player asks for segments through
a protocol of its own, so there is no file to copy and pressing play changes
nothing. The extension answers this by asking the player API again as
`TVHTML5_SIMPLY_EMBEDDED_PLAYER`, `ANDROID_VR`, `WEB_EMBEDDED_PLAYER` and
`MWEB`, which are still served ordinary URLs. When you see this message anyway,
it lists what each of those clients said — that list is the thing to report,
because which clients still work moves around and the fix is usually one more
entry in `CLIENTS` at the top of `page.js`.

**"This video hands out its audio in a locked form."** — the streams came as a
`signatureCipher` rather than as URLs. Undoing that means running deciphering
code out of YouTube's player bundle, which MV3 forbids and which breaks every
few weeks anyway. Press play for a second: the player resolves the URL itself,
the extension catches it, and the button then works.

**"YouTube served this one through its player protocol rather than as a file."**
— the stream was handed out for YouTube's own segmented protocol, which is not a
file that can be copied. Pressing play once usually produces an ordinary URL as
above.

**"No stream on this page would serve its bytes … HTTP 403."** — the URLs are
real and googlevideo is refusing them. Three things cause that, and one click
now tries all combinations of them: the session the URL was issued to (signed in
or not), the proof-of-origin token (which only the page can mint, so the
extension reuses the one it sees the player using), and the User-Agent, which
must match the client named in the URL's `c=` parameter. The full list of
attempts is in the service worker console under `[XPlay] every attempt refused`,
along with a line naming what each client answered — that pair is what to report.

**"XPlay is not answering on port 47713."** — the app is not running, the bridge
is switched off in its settings, or something else took the port. The settings
card says which.

**The button does not appear.** — the tab was open before the extension was
installed. Reload it. If it is still missing, YouTube has renamed the toolbar
container again; the selectors are the `HOSTS` list at the top of `content.js`.

## Limits

- One video at a time per tab, whole videos only — the chapter splitting XPlay
  does for compilations is not offered here yet; import the link in the app if
  you want a long video cut into tracks.
- Live streams are refused: there is no finished file to fetch.
- Playlists are not handled. This is the button for the video you are looking
  at; a playlist is what the app's own import is for.
