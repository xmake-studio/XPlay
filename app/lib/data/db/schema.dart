/// Database migrations, as an ordered list of statement batches.
///
/// Rules for changing this file:
///  * Never edit an existing migration once it has shipped. Append a new one.
///  * Each entry is applied inside a transaction; a failure rolls the whole
///    step back and leaves `user_version` untouched, so a broken migration
///    cannot leave the database half-upgraded.
///  * `user_version` equals the number of migrations applied.
abstract final class Schema {
  /// The version the code expects. Derived, so it can never drift.
  static int get targetVersion => migrations.length;

  static const List<List<String>> migrations = [
    // ---- v1: initial schema -------------------------------------------
    [
      '''
      CREATE TABLE tracks (
        id                  TEXT PRIMARY KEY,
        title               TEXT NOT NULL,
        artist              TEXT NOT NULL,
        additional_artists  TEXT NOT NULL DEFAULT '',
        album               TEXT,
        track_number        INTEGER,
        year                INTEGER,
        duration_ms         INTEGER NOT NULL DEFAULT 0,
        variant             TEXT NOT NULL DEFAULT 'original',
        parent_track_id     TEXT,
        source_provider     TEXT,
        source_id           TEXT,
        source_url          TEXT,
        audio_path          TEXT,
        audio_codec         TEXT,
        audio_bitrate       INTEGER,
        audio_size          INTEGER,
        audio_quality       TEXT,
        audio_sample_rate   INTEGER,
        audio_channels      INTEGER,
        audio_downloaded_at TEXT,
        artwork_path        TEXT,
        artwork_url         TEXT,
        favorite            INTEGER NOT NULL DEFAULT 0,
        play_count          INTEGER NOT NULL DEFAULT 0,
        last_played_at      TEXT,
        added_at            TEXT NOT NULL,
        updated_at          TEXT NOT NULL,
        deleted             INTEGER NOT NULL DEFAULT 0,
        dirty               INTEGER NOT NULL DEFAULT 1
      )
      ''',
      // Sorting and filtering hit these constantly.
      'CREATE INDEX idx_tracks_artist ON tracks (artist COLLATE NOCASE)',
      'CREATE INDEX idx_tracks_album ON tracks (album COLLATE NOCASE)',
      'CREATE INDEX idx_tracks_added ON tracks (added_at DESC)',
      'CREATE INDEX idx_tracks_played ON tracks (last_played_at DESC)',
      // Partial index: the sync pusher only ever asks for dirty rows, and this
      // keeps that index tiny even with a large library.
      'CREATE INDEX idx_tracks_dirty ON tracks (updated_at) WHERE dirty = 1',
      'CREATE INDEX idx_tracks_live ON tracks (deleted) WHERE deleted = 0',
      'CREATE INDEX idx_tracks_parent ON tracks (parent_track_id)',
      '''
      CREATE UNIQUE INDEX idx_tracks_source
        ON tracks (source_provider, source_id)
        WHERE source_provider IS NOT NULL AND source_id IS NOT NULL
      ''',

      // Genres and moods share one table: they behave identically and this
      // avoids two near-duplicate schemas plus two near-duplicate queries.
      '''
      CREATE TABLE track_tags (
        track_id TEXT NOT NULL REFERENCES tracks (id) ON DELETE CASCADE,
        kind     TEXT NOT NULL,
        value    TEXT NOT NULL,
        PRIMARY KEY (track_id, kind, value)
      )
      ''',
      'CREATE INDEX idx_tags_lookup ON track_tags (kind, value COLLATE NOCASE)',

      '''
      CREATE TABLE playlists (
        id           TEXT PRIMARY KEY,
        name         TEXT NOT NULL,
        description  TEXT,
        origin       TEXT NOT NULL DEFAULT 'manual',
        source_url   TEXT,
        artwork_path TEXT,
        artwork_url  TEXT,
        created_at   TEXT NOT NULL,
        updated_at   TEXT NOT NULL,
        deleted      INTEGER NOT NULL DEFAULT 0,
        dirty        INTEGER NOT NULL DEFAULT 1
      )
      ''',
      'CREATE INDEX idx_playlists_dirty ON playlists (updated_at) WHERE dirty = 1',

      // position makes the ordering explicit rather than relying on rowid.
      '''
      CREATE TABLE playlist_tracks (
        playlist_id TEXT NOT NULL REFERENCES playlists (id) ON DELETE CASCADE,
        position    INTEGER NOT NULL,
        track_id    TEXT NOT NULL,
        PRIMARY KEY (playlist_id, position)
      )
      ''',
      'CREATE INDEX idx_playlist_tracks_track ON playlist_tracks (track_id)',

      '''
      CREATE TABLE lyrics (
        track_id   TEXT PRIMARY KEY REFERENCES tracks (id) ON DELETE CASCADE,
        source     TEXT NOT NULL,
        plain_text TEXT,
        synced_lrc TEXT,
        offset_ms  INTEGER NOT NULL DEFAULT 0,
        fetched_at TEXT NOT NULL
      )
      ''',

      // The download queue survives restarts, so an interrupted batch resumes
      // instead of being lost.
      '''
      CREATE TABLE downloads (
        id            TEXT PRIMARY KEY,
        track_id      TEXT NOT NULL,
        quality       TEXT NOT NULL,
        state         TEXT NOT NULL,
        priority      INTEGER NOT NULL DEFAULT 0,
        bytes_total   INTEGER NOT NULL DEFAULT 0,
        bytes_done    INTEGER NOT NULL DEFAULT 0,
        attempts      INTEGER NOT NULL DEFAULT 0,
        error_code    TEXT,
        error_message TEXT,
        error_hint    TEXT,
        created_at    TEXT NOT NULL,
        updated_at    TEXT NOT NULL
      )
      ''',
      'CREATE INDEX idx_downloads_state ON downloads (state, priority DESC, created_at)',
      'CREATE UNIQUE INDEX idx_downloads_track ON downloads (track_id)',

      // Simple key/value stores. Kept separate so wiping sync state cannot
      // touch user settings.
      'CREATE TABLE sync_state (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
      'CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
    ],

    // ---- v2: tracks cut out of a single long recording ------------------
    // A compilation video is downloaded once; each song points at the same
    // file with its own start and end offsets.
    [
      'ALTER TABLE tracks ADD COLUMN audio_clip_start_ms INTEGER',
      'ALTER TABLE tracks ADD COLUMN audio_clip_end_ms INTEGER',
      // Finding the siblings that share a downloaded file.
      'CREATE INDEX idx_tracks_audio_path ON tracks (audio_path) '
          'WHERE audio_path IS NOT NULL',

      // The source index was unique in v1. It cannot stay that way: when a
      // Spotify entry is matched to a downloadable source, it adopts that
      // source's id, which may already belong to another row. Duplicate
      // imports are prevented in code by looking the source up first, so
      // enforcing it here only turns a handled case into a crash.
      'DROP INDEX IF EXISTS idx_tracks_source',
      'CREATE INDEX idx_tracks_source ON tracks (source_provider, source_id)',
    ],

    // ---- v3: a user-chosen order for the playlists themselves -----------
    // Local only: this is how *this* person likes their sidebar arranged, so
    // it deliberately stays out of the sync payload.
    [
      'ALTER TABLE playlists ADD COLUMN sort_order INTEGER NOT NULL DEFAULT 0',
      // Seed with the alphabetical order that was previously implicit, so the
      // first render after upgrading looks exactly like the last one before.
      '''
      UPDATE playlists SET sort_order = (
        SELECT COUNT(*) FROM playlists AS other
        WHERE other.name COLLATE NOCASE < playlists.name COLLATE NOCASE
      )
      ''',
    ],

    // ---- v4: Liked Songs becomes the app's own playlist -------------------
    // Starring a track is what puts it in here and unstarring is what takes it
    // out, exactly as on Spotify. It therefore has a fixed id — the same one in
    // every library — and it is never dirty: the membership is derived from
    // `tracks.favorite`, which already syncs, so pushing the list as well would
    // be sending the same fact twice and inviting the two copies to disagree.
    //
    // The awkward part is the libraries that already imported Liked Songs from
    // a Spotify export, where those songs are in an ordinary playlist and not
    // one of them is starred. This migration is what carries them across: every
    // track in such a playlist gets its star, the membership moves over in the
    // order it was in, and the imported copy becomes a tombstone so the change
    // reaches the other devices rather than the playlist coming straight back.
    [
      '''
      INSERT INTO playlists (
        id, name, description, origin, source_url,
        artwork_path, artwork_url, created_at, updated_at,
        deleted, dirty, sort_order
      )
      SELECT
        'liked-songs',
        'Liked Songs',
        NULL,
        'liked',
        NULL,
        NULL,
        NULL,
        strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
        strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
        0,
        0,
        -1
      WHERE NOT EXISTS (SELECT 1 FROM playlists WHERE id = 'liked-songs')
      ''',

      // Every playlist that came out of a Spotify export under the name Liked
      // Songs. Matched on the name because that is all the export gives it, and
      // restricted to imported ones so a hand-made playlist somebody happened
      // to call the same thing is left alone.
      '''
      CREATE TEMP TABLE imported_liked AS
      SELECT id FROM playlists
      WHERE deleted = 0
        AND origin = 'spotify'
        AND name = 'Liked Songs'
      ''',

      // The stars. `dirty = 1` so every one of them is offered to the server:
      // this is a real change to the tracks, not a local rearrangement.
      '''
      UPDATE tracks
      SET favorite = 1,
          updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
          dirty = 1
      WHERE deleted = 0
        AND favorite = 0
        AND id IN (
          SELECT track_id FROM playlist_tracks
          WHERE playlist_id IN (SELECT id FROM imported_liked)
        )
      ''',

      // The membership. Two sources in one statement: the imported playlist,
      // which keeps the order it was in, and anything that was already starred
      // without being in it, which follows in the order it was added. Written
      // as one insert because positions are numbered by the statement itself,
      // and a second insert that had to read the highest position back while
      // writing to the same table is exactly the sort of thing that ends in
      // two rows claiming position 906.
      //
      // The playlist was created empty a few statements ago, so numbering from
      // zero cannot collide with anything.
      '''
      INSERT INTO playlist_tracks (playlist_id, position, track_id)
      SELECT
        'liked-songs',
        ROW_NUMBER() OVER (ORDER BY source, ordinal, track_id) - 1,
        track_id
      FROM (
        SELECT track_id, MIN(source) AS source, MIN(ordinal) AS ordinal
        FROM (
          SELECT pt.track_id AS track_id, 0 AS source, pt.position AS ordinal
          FROM playlist_tracks AS pt
          WHERE pt.playlist_id IN (SELECT id FROM imported_liked)
            AND pt.track_id IN (SELECT id FROM tracks WHERE deleted = 0)

          UNION ALL

          -- Anything starred that was never in the imported playlist. There is
          -- nothing of the sort today, since nothing kept the two in step, but
          -- the invariant is "starred means in here" and this is where it
          -- starts holding.
          --
          -- Explicitly *not* in the playlist, because by now the statement
          -- above has starred everything that is: without this the two branches
          -- would both describe the same track, and grouping them would take
          -- the lowest position from one and the lowest ordinal from the other,
          -- which is how nine hundred songs end up in an order nobody chose.
          SELECT t.id, 1, 0
          FROM tracks AS t
          WHERE t.deleted = 0
            AND t.favorite = 1
            AND t.id NOT IN (
              SELECT track_id FROM playlist_tracks
              WHERE playlist_id IN (SELECT id FROM imported_liked)
            )
        )
        GROUP BY track_id
      )
      ''',

      // The imported copy goes. A tombstone rather than a delete, so the other
      // devices lose it too instead of syncing it back on the next pull.
      '''
      UPDATE playlists
      SET deleted = 1,
          dirty = 1,
          updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
      WHERE id IN (SELECT id FROM imported_liked)
      ''',
      'DELETE FROM playlist_tracks WHERE playlist_id IN '
          '(SELECT id FROM imported_liked)',

      'DROP TABLE imported_liked',
    ],

    // ---- v5: every source a track has ever had, and one row per song --------
    //
    // A track imported from a Spotify export is stored with its `spotify:<id>`
    // ref and no audio. The download queue then finds the song on YouTube or
    // SoundCloud and writes *that* ref over the top of it, because that is the
    // source the file came from. The Spotify id is then gone, and with it the
    // only thing that recognised the song the next time the same export was
    // imported: every liked song came back as a second track row, was starred
    // again, and was downloaded again.
    //
    // `track_sources` is the fix. It records every ref a track has ever been
    // known by, so being re-sourced adds a name rather than replacing one, and
    // a lookup by the original Spotify id still lands on the track that was
    // imported under it.
    [
      '''
      CREATE TABLE track_sources (
        provider TEXT NOT NULL,
        id       TEXT NOT NULL,
        track_id TEXT NOT NULL REFERENCES tracks (id) ON DELETE CASCADE,
        PRIMARY KEY (provider, id)
      )
      ''',
      'CREATE INDEX idx_track_sources_track ON track_sources (track_id)',

      // Backfill from the refs the rows hold today. Live rows claim first and
      // the oldest of them wins, so a ref two rows both claim — which is
      // exactly what a duplicated import leaves behind — belongs to the one
      // that had it first. `local` is left out on purpose: every local file
      // shares the one ref, so it identifies nothing.
      '''
      INSERT OR IGNORE INTO track_sources (provider, id, track_id)
      SELECT source_provider, source_id, id
      FROM tracks
      WHERE source_provider IS NOT NULL
        AND source_id IS NOT NULL
        AND source_provider != 'local'
        AND deleted = 0
      ORDER BY added_at, id
      ''',
      '''
      INSERT OR IGNORE INTO track_sources (provider, id, track_id)
      SELECT source_provider, source_id, id
      FROM tracks
      WHERE source_provider IS NOT NULL
        AND source_id IS NOT NULL
        AND source_provider != 'local'
      ''',

      // ---- and the clean-up ------------------------------------------------
      //
      // The libraries that already imported an export twice have two rows for
      // every song, both starred, both queued. Their Spotify ids cannot tell
      // them apart any more — that is the bug — so the name is all there is to
      // match on, which is the same key the export reader itself de-duplicates
      // with. Variants are excluded: a slowed edit is a different song, and it
      // is a different title anyway, but `variant` is part of the key so that
      // no rule change upstream can quietly start merging them.
      //
      // The row that keeps the file wins, then the older of them; the loser
      // hands over its stars, its plays, its cover and its aliases and becomes
      // a tombstone, so the merge reaches the other devices instead of being
      // undone by the next pull.
      '''
      CREATE TEMP TABLE dup_merge AS
      WITH ranked AS (
        SELECT
          id,
          lower(trim(artist)) || char(31) || lower(trim(title)) || char(31)
            || variant AS name_key,
          ROW_NUMBER() OVER (
            PARTITION BY
              lower(trim(artist)) || char(31) || lower(trim(title)) || char(31)
                || variant
            ORDER BY (audio_path IS NULL), added_at, id
          ) AS rank
        FROM tracks
        WHERE deleted = 0 AND parent_track_id IS NULL
      )
      SELECT loser.id AS loser, keeper.id AS winner
      FROM ranked AS loser
      JOIN ranked AS keeper
        ON keeper.name_key = loser.name_key AND keeper.rank = 1
      WHERE loser.rank > 1
      ''',

      // What the loser knew that the winner may not.
      '''
      UPDATE tracks SET
        favorite = CASE
          WHEN EXISTS (
            SELECT 1 FROM dup_merge AS m JOIN tracks AS l ON l.id = m.loser
            WHERE m.winner = tracks.id AND l.favorite = 1
          ) THEN 1 ELSE favorite END,
        artwork_path = COALESCE(artwork_path, (
          SELECT l.artwork_path FROM dup_merge AS m JOIN tracks AS l
            ON l.id = m.loser
          WHERE m.winner = tracks.id AND l.artwork_path IS NOT NULL LIMIT 1
        )),
        artwork_url = COALESCE(artwork_url, (
          SELECT l.artwork_url FROM dup_merge AS m JOIN tracks AS l
            ON l.id = m.loser
          WHERE m.winner = tracks.id AND l.artwork_url IS NOT NULL LIMIT 1
        )),
        play_count = play_count + COALESCE((
          SELECT SUM(l.play_count) FROM dup_merge AS m JOIN tracks AS l
            ON l.id = m.loser
          WHERE m.winner = tracks.id
        ), 0),
        updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
        dirty = 1
      WHERE id IN (SELECT winner FROM dup_merge)
      ''',

      // The aliases move across, which is how the winner gets back the Spotify
      // id it lost when it was re-sourced: the loser is holding it.
      '''
      UPDATE OR IGNORE track_sources
      SET track_id = (
        SELECT winner FROM dup_merge WHERE loser = track_sources.track_id
      )
      WHERE track_id IN (SELECT loser FROM dup_merge)
      ''',
      // Whatever the winner already claimed for itself the update above left
      // where it was, and a stale alias pointing at a row that is about to
      // become a tombstone would resolve to the wrong track.
      'DELETE FROM track_sources WHERE track_id IN (SELECT loser FROM dup_merge)',

      // Membership follows, and then the doubled rows a playlist that held
      // both copies now has. The earliest position is the one kept: it is
      // where the song was before the second import arrived.
      '''
      UPDATE OR IGNORE playlist_tracks
      SET track_id = (
        SELECT winner FROM dup_merge WHERE loser = playlist_tracks.track_id
      )
      WHERE track_id IN (SELECT loser FROM dup_merge)
      ''',
      '''
      DELETE FROM playlist_tracks
      WHERE track_id IN (SELECT winner FROM dup_merge)
        AND position > (
          SELECT MIN(other.position) FROM playlist_tracks AS other
          WHERE other.playlist_id = playlist_tracks.playlist_id
            AND other.track_id = playlist_tracks.track_id
        )
      ''',

      // The second copy's download is not wanted: the queue is holding a job
      // to fetch a song the library already has.
      'DELETE FROM downloads WHERE track_id IN (SELECT loser FROM dup_merge)',

      // The row goes. `audio_path` is cleared with it so that a file only the
      // loser referenced is left unreferenced, and the startup sweep can
      // reclaim it — a file the winner shares stays referenced and stays put.
      '''
      UPDATE tracks
      SET deleted = 1,
          dirty = 1,
          favorite = 0,
          audio_path = NULL,
          audio_size = NULL,
          updated_at = strftime('%Y-%m-%dT%H:%M:%fZ', 'now')
      WHERE id IN (SELECT loser FROM dup_merge)
      ''',

      'DROP TABLE dup_merge',
    ],

    // ---- v6: playlists order themselves by when they were last played ------
    //
    // Replaces the hand-arranged order added in v3. A library of forty
    // playlists is not one somebody keeps tidy by hand, and the one they want
    // is almost always the one they were listening to yesterday — so the list
    // arranges itself: last played first, and a playlist never played yet sits
    // by when it arrived.
    //
    // Local only, like `sort_order` was: this is how *this* device has been
    // listened to, and it stays out of the sync payload.
    //
    // `sort_order` itself is left in place. Dropping a column rewrites the
    // table, and it costs nothing to leave a number nobody reads.
    [
      'ALTER TABLE playlists ADD COLUMN last_played_at TEXT',
      'CREATE INDEX idx_playlists_played ON playlists (last_played_at DESC)',
    ],

    // ---- v7: how loud each downloaded file actually is ----------------------
    //
    // ReplayGain, kept per file: the integrated loudness in LUFS and the
    // highest sample, both measured once by decoding the file and then never
    // again. See `Loudness` for what they are turned into, and
    // `LoudnessScanner` for how they are read.
    //
    // Local, like everything else prefixed `audio_`: they describe the file on
    // this disk, and another device downloads its own copy and measures that.
    // Null means "not measured yet", which is every row the moment this runs
    // and is what the scanner looks for.
    [
      'ALTER TABLE tracks ADD COLUMN audio_loudness_lufs REAL',
      'ALTER TABLE tracks ADD COLUMN audio_peak REAL',
      // The scanner's own query: downloaded, not yet measured. Partial, so it
      // stays empty once the library has been through — which is the state it
      // spends nearly all its life in.
      '''
      CREATE INDEX idx_tracks_unmeasured ON tracks (id)
        WHERE audio_path IS NOT NULL AND audio_loudness_lufs IS NULL
      ''',
    ],

    // ---- v8: what the matcher actually picked, and whether it was right ----
    //
    // A track imported from Spotify is a name; the matcher turns it into an
    // upload. When it gets that wrong the library holds the right title over
    // the wrong recording, and nothing anywhere records the disagreement —
    // the only thing that ever notices is a person listening. On one real
    // library of 907 matched tracks, sampling 120 of them found roughly one
    // in seven pointing at the wrong recording: an original where a slowed
    // edit was asked for, a metal cover of Just Dance, and — for a song
    // called "Прованс" — a twenty-three second news clip about the singer.
    //
    // This is where a verdict on that is kept. One row per track, naming the
    // ref it is about so that re-matching invalidates it, holding what the
    // upload turned out to be called and which rules it broke. `issues` empty
    // means the check passed.
    //
    // Local, like everything `audio_`: it describes what this device
    // downloaded, and it is a judgement that can be re-made at any time, so
    // there is nothing here worth sending to another device.
    [
      '''
      CREATE TABLE track_audit (
        track_id           TEXT PRIMARY KEY REFERENCES tracks (id) ON DELETE CASCADE,
        source_provider    TEXT NOT NULL,
        source_id          TEXT NOT NULL,
        upload_title       TEXT,
        upload_artist      TEXT,
        upload_uploader    TEXT,
        upload_duration_ms INTEGER,
        score              INTEGER NOT NULL DEFAULT 0,
        issues             TEXT NOT NULL DEFAULT '',
        accepted           INTEGER NOT NULL DEFAULT 0,
        checked_at         TEXT NOT NULL
      )
      ''',
      // The review list's own query: everything still open. Partial, because
      // a library that has been through and had its handful of wrong matches
      // dealt with keeps this index nearly empty, which is the state it
      // spends nearly all its life in.
      '''
      CREATE INDEX idx_track_audit_open ON track_audit (track_id)
        WHERE issues != '' AND accepted = 0
      ''',
    ],

    // ---- v9: what each source has already said about each track ------------
    //
    // The queue learns a lot in a run and used to forget all of it. Everything
    // that remembered a refusal — the failed-recording map, the health ladder,
    // the rejected matches — is per-process and bounded, so "retry all failed"
    // on a library that has had a bad afternoon asks every source about every
    // track again from nothing. On a real queue that was 52 tracks × 2 sources
    // × up to 3 queries, against providers that were refusing precisely
    // because they had been asked too much; with four sources registered the
    // same button is twice the traffic for the same known answers.
    //
    // One row per track per source, holding what that source said. Two things
    // read it:
    //
    //  * the matcher, which is not offered a source that has already said this
    //    song is not in its catalogue — see `SourceAttempt.permanent` for
    //    which answers count as that, and which expire instead;
    //  * the downloads screen, which can finally say *why* a track failed
    //    everywhere rather than "Nothing found".
    //
    // Local, and deliberately outside the sync payload: it describes what this
    // device's connection was told, on this device's afternoon. Another device
    // on another address gets different answers and should ask for itself.
    [
      '''
      CREATE TABLE source_attempts (
        track_id  TEXT NOT NULL REFERENCES tracks (id) ON DELETE CASCADE,
        provider  TEXT NOT NULL,
        label     TEXT NOT NULL,
        code      TEXT NOT NULL,
        message   TEXT NOT NULL DEFAULT '',
        permanent INTEGER NOT NULL DEFAULT 0,
        at        TEXT NOT NULL,
        PRIMARY KEY (track_id, provider)
      )
      ''',
      // The matcher's own question — "which sources are written off for this
      // track" — asked once per track being matched. Partial, because a
      // permanent verdict is the minority of the rows and the only kind this
      // index is consulted for.
      '''
      CREATE INDEX idx_source_attempts_written_off
        ON source_attempts (track_id) WHERE permanent = 1
      ''',
    ],

    // ---- v10: automatic syncing over the local network --------------------
    //
    // Two XPlay instances on the same network exchange library changes
    // directly, with no server in between. That needs somewhere to keep what
    // each peer has already been given and what it still owes, which the
    // library tables cannot hold: the `dirty` flag belongs to the server sync,
    // and a second device's changes must not mark this device's rows dirty.
    //
    // The journal mirrors the server's own journal: one row per track or
    // playlist, holding the full sync payload plus a monotonically increasing
    // `seq`. A peer sends its cursor (the highest seq it has consumed); this
    // device answers with every journal row above it. Rows are journalled only
    // when they actually change, so a peer re-sending an unchanged row never
    // triggers a broadcast back — which is what keeps the exchange from
    // echoing between devices forever.
    //
    // No foreign keys to `tracks`/`playlists`: the journal deliberately
    // outlives the rows it describes, because tombstones have to reach peers
    // even after this device has purged the row.
    //
    // Local, like everything else prefixed `lan_`: the journal, the peer
    // cursors and the counters are this device's record of the exchanges it
    // has had, and a fresh install starts empty and rebuilds from its peers.
    [
      '''
      CREATE TABLE lan_journal_tracks (
        id         TEXT PRIMARY KEY,
        payload    TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        seq        INTEGER NOT NULL
      )
      ''',
      // Every pull asks for "everything above seq N", in order.
      'CREATE INDEX idx_lan_journal_tracks_seq ON lan_journal_tracks (seq)',
      '''
      CREATE TABLE lan_journal_playlists (
        id         TEXT PRIMARY KEY,
        payload    TEXT NOT NULL,
        updated_at TEXT NOT NULL,
        seq        INTEGER NOT NULL
      )
      ''',
      'CREATE INDEX idx_lan_journal_playlists_seq ON lan_journal_playlists (seq)',
      // One shared counter, so a track and a playlist journaled in the same
      // exchange come out in one ordered stream a single cursor can page
      // through.
      '''
      CREATE TABLE lan_counter (
        id  INTEGER PRIMARY KEY CHECK (id = 1),
        seq INTEGER NOT NULL DEFAULT 0
      )
      ''',
      // Per peer: where their journal left off for us (synced_seq), the point
      // up to which we have already handed them our changes (pushed_before),
      // and what the last exchange said. Persisted, because a device that
      // restarts should not re-send its whole library to a peer it has
      // already synced with.
      '''
      CREATE TABLE lan_peer_state (
        device_id      TEXT PRIMARY KEY,
        device_name    TEXT NOT NULL DEFAULT '',
        synced_seq     INTEGER NOT NULL DEFAULT 0,
        pushed_before  TEXT,
        last_synced_at TEXT,
        last_error     TEXT NOT NULL DEFAULT ''
      )
      ''',
    ],
    // v11: stars have their own clock, independent of plays and downloads.
    [
      'ALTER TABLE tracks ADD COLUMN favorite_changed_at TEXT',
    ],
    // v12: independent imports can give one recording different UUIDs.
    [
      'CREATE TABLE lan_track_aliases (remote_id TEXT PRIMARY KEY, '
      'local_id TEXT NOT NULL)',
    ],
    // v13: LAN sync only talks to devices paired with a code. The secret is
    // what the pairing agreed on; every request between the two is signed
    // with it. Devices that used to sync automatically start out unpaired.
    [
      '''
      CREATE TABLE lan_paired_devices (
        device_id   TEXT PRIMARY KEY,
        device_name TEXT NOT NULL DEFAULT '',
        secret      TEXT NOT NULL,
        paired_at   TEXT NOT NULL
      )
      ''',
    ],
    // v14: when each track was put in its playlist. Unknown for what is
    // already there, except stars, which have carried their own date since v11.
    [
      'ALTER TABLE playlist_tracks ADD COLUMN added_at TEXT',
      '''
      UPDATE playlist_tracks SET added_at = (
        SELECT favorite_changed_at FROM tracks WHERE id = track_id
      ) WHERE playlist_id = 'liked-songs'
      ''',
    ],
  ];
}
