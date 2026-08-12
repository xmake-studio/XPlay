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
  ];
}
