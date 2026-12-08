"""SQLite-backed curated index store.

Search is a full numpy-cosine scan over the curated chunks (small corpus); the
vec0 KNN path is intentionally NOT wired here yet — tracked in #90. (SessionStore,
in sessions/store.py, does use vec0 KNN.)
"""

from __future__ import annotations

import json
import sqlite3
from pathlib import Path
from typing import Any

import numpy as np

from rekol.safety import assert_not_clobbering_real_index

# 1 = original schema
# 2 = with curated timestamp columns (created/updated/valid_from/invalidated_at)
# 3 = with the `metadata` identity table (embedding_model/embedding_dim/schema_version).
#     Bumped here because an index built by version 2 has no recorded provenance —
#     we cannot tell which embedding model produced its vectors, so it cannot be
#     trusted for a model-identity check and must be rebuilt (see Migration below).
# 4 = with the `files.name` column (the file's frontmatter `name`). INDEX.md is
#     now derived from the store (C5) instead of a second filesystem walk, so the
#     display name must live in the index. A version-3 index has no `name` column,
#     so it is rebuilt rather than read with a missing field.
# 5 = with the confidence columns (last_confirmed/suspected_at/suspect_reason, #87).
#     A version-4 index has no confidence columns, so it is rebuilt rather than read
#     with missing fields (the index is a disposable local cache — a rebuild is cheap).
CURATED_SCHEMA_VERSION = 5


class CuratedSchemaOutdatedError(RuntimeError):
    """Curated index predates the timestamp columns; a rebuild is required."""


class IndexModelMismatchError(RuntimeError):
    """Raised when the curated index was built by a different embedding model/dim.

    Mirrors :class:`rekol.sessions.store.SessionStoreDimMismatchError`. Carries
    the conflicting identities so callers can render an actionable rebuild
    message instead of returning confidently-wrong results from a mixed-model
    index — the silent-WRONG failure the #22 emptiness backstop cannot catch
    (a query against vectors from another model still returns *some* nearest
    neighbours, just meaningless ones).
    """

    def __init__(
        self,
        db_path: Path,
        stored_model: str | None,
        stored_dim: int | None,
        wanted_model: str,
        wanted_dim: int,
    ) -> None:
        self.db_path = db_path
        self.stored_model = stored_model
        self.stored_dim = stored_dim
        self.wanted_model = wanted_model
        self.wanted_dim = wanted_dim
        stored_desc = (
            f"{stored_model!r} ({stored_dim}-dim)"
            if stored_model is not None
            else "an unknown embedding model"
        )
        # THE REMEDY NAMES THE VALUES, because this is now reachable by an
        # ordinary supported action -- editing `embedding_model` and then
        # running any command that writes (product, 2026-11-11). The previous
        # wording said "restore the previous embedding_model" without saying
        # what it was, so a reader who scanned to the remedy had to go back up
        # the paragraph to find it. Both ways out are spelled, in the order a
        # user most likely wants them.
        restore = (
            f"set embedding_model back to {stored_model!r} in rekol.config.yaml"
            if stored_model is not None
            else "set embedding_model back to whatever built this index"
        )
        super().__init__(
            f"curated index at {db_path} was built with {stored_desc}, but the "
            f"configured model is {wanted_model!r} ({wanted_dim}-dim). Searching a "
            f"mixed-model index returns confidently-wrong results.\n"
            f"Two ways out:\n"
            f"  * re-embed everything with the model you configured:\n"
            f"      rekol index rebuild\n"
            f"  * or keep the index you have: {restore}"
        )


SCHEMA_FILES = """
CREATE TABLE IF NOT EXISTS files (
    path          TEXT PRIMARY KEY,
    mtime         INTEGER NOT NULL,
    content_hash  TEXT NOT NULL,
    name          TEXT NOT NULL DEFAULT '',
    indexed_at    INTEGER NOT NULL DEFAULT (strftime('%s', 'now'))
);
"""

SCHEMA_CHUNKS = """
CREATE TABLE IF NOT EXISTS chunks (
    id           INTEGER PRIMARY KEY AUTOINCREMENT,
    file_path    TEXT NOT NULL REFERENCES files(path) ON DELETE CASCADE,
    heading      TEXT,
    line_start   INTEGER NOT NULL,
    line_end     INTEGER NOT NULL,
    text         TEXT NOT NULL,
    tags_json    TEXT NOT NULL DEFAULT '[]',
    aliases_json TEXT NOT NULL DEFAULT '[]',
    created        TEXT,
    updated        TEXT,
    valid_from     TEXT,
    invalidated_at TEXT,
    last_confirmed TEXT,
    suspected_at   TEXT,
    suspect_reason TEXT,
    embedding    BLOB NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_chunks_file ON chunks(file_path);
"""

# Index identity (C4): records WHICH embedding model + schema version produced
# the on-disk vectors, so a later run with a different model is caught loudly
# instead of silently mixing incompatible vectors into one index.
SCHEMA_METADATA = """
CREATE TABLE IF NOT EXISTS metadata (
    key   TEXT PRIMARY KEY,
    value TEXT
);
"""


class IndexStore:
    """SQLite-backed curated index. Search is a full numpy-cosine scan (see ``search``).

    The curated corpus is small, so a full scan is correct and fast; wiring vec0
    KNN here (as ``SessionStore`` does) is tracked in #90, to be done if ``include``
    grows the curated set large enough to matter. No vec extension is loaded here.
    """

    def __init__(
        self,
        db_path: Path,
        dim: int = 384,
        use_sqlite_vec: bool = True,
        embedding_model: str | None = None,
    ) -> None:
        # ``embedding_model`` is the configured model name (from the embedder/
        # config building this index). It is stamped into ``metadata`` on init
        # so a later open with a different model can be caught. Callers that only
        # read may pass None; the identity check below still detects a mismatch
        # because they instead supply the configured model to ``check_model_identity``.
        self.db_path = Path(db_path)
        self.dim = dim
        self.embedding_model = embedding_model
        # ``use_sqlite_vec`` is accepted for constructor symmetry with SessionStore
        # and reserved for the curated vec0 KNN wiring (#90); the curated store does
        # NOT load a vec extension today — search is a full numpy scan. Kept as an
        # attribute so indexer.rebuild can pass the same value to its temp store.
        self.use_sqlite_vec = use_sqlite_vec
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self.conn = sqlite3.connect(self.db_path)
        try:
            self.conn.row_factory = sqlite3.Row
            # WAL + busy_timeout (C3): the PostToolUse auto-reindex writer runs
            # in the background while a `search` reader may be live on the same
            # index. WAL lets readers proceed during a write; busy_timeout makes
            # a writer wait out a transient lock instead of crashing with
            # "database is locked". Mirrors SessionStore.
            self.conn.execute("PRAGMA journal_mode = WAL;")
            self.conn.execute("PRAGMA busy_timeout = 30000;")
            self.conn.execute("PRAGMA foreign_keys = ON;")
        except Exception:
            self.conn.close()
            raise

    def reopen(self) -> None:
        """Close and re-open the connection against the current ``db_path``.

        Used after an atomic rebuild ``os.replace``-swaps a freshly-built DB over
        ``db_path``: the old file handle points at the now-unlinked inode, so the
        caller's live store must re-attach to the swapped-in file to see the new
        content. Mirrors the connection setup in ``__init__``.
        """
        self.conn.close()
        self.conn = sqlite3.connect(self.db_path)
        try:
            self.conn.row_factory = sqlite3.Row
            # Re-apply the concurrency pragmas (C3): journal_mode is persisted on
            # the file, but busy_timeout is per-connection, so a fresh connection
            # after the atomic-rebuild swap needs it set again.
            self.conn.execute("PRAGMA journal_mode = WAL;")
            self.conn.execute("PRAGMA busy_timeout = 30000;")
            self.conn.execute("PRAGMA foreign_keys = ON;")
        except Exception:
            self.conn.close()
            raise

    def init_schema(self) -> None:
        """Create the files, chunks, and metadata tables if they do not yet exist.

        The version + identity stamp is written ONLY when the schema is being
        created fresh (no ``files`` table yet). Opening an existing — possibly
        older — DB must NOT re-stamp ``user_version``: doing so would overwrite a
        stale-but-truthful version with the current one, so
        :meth:`needs_schema_migration` would report a confusing "stored=N,
        current=N" while the column backstop still (correctly) forces a rebuild,
        and the file's recorded version would be silently wrong. A genuine upgrade
        happens via :meth:`rebuild` (a fresh temp DB), never in place here.

        For the same reason the embedding identity is stamped only on a fresh DB:
        overwriting an existing identity would erase the evidence
        :meth:`check_model_identity` relies on to detect a model swap, turning a
        loud mismatch into a silent-wrong index. The write path
        (:meth:`replace_file_and_chunks`) keeps the identity *current* once a
        (re)build actually produces new vectors.
        """
        tables = self.list_tables()
        is_fresh = "files" not in tables
        # THE `metadata` TABLE IS NOT CREATED ON AN EXISTING INDEX THAT LACKS IT
        # (QA, 2026-11-11). Its absence is the LAST BACKSTOP in
        # `needs_schema_migration`: a pre-versioning index carrying
        # `user_version == 0` and the timestamp columns is identified as
        # unknown-provenance by exactly one fact, `"metadata" not in
        # list_tables()`. Creating the table here erased that fact before the
        # caller asked -- and every read path calls this method on open, so a
        # single `rekol search` was enough to make a legacy index look migrated
        # and be "blindly trusted", which is the outcome that function's own
        # comment says it exists to prevent.
        #
        # Reads do not need the table: `get_metadata` already returns None when
        # it is absent, by design, "so callers can treat a pre-C4 index as no
        # recorded identity". Writers that stamp create it themselves, the way
        # the sessions store does.
        schema = SCHEMA_FILES + SCHEMA_CHUNKS
        if is_fresh or "metadata" in tables:
            schema += SCHEMA_METADATA
        self.conn.executescript(schema)
        if is_fresh:
            self.conn.execute(f"PRAGMA user_version = {CURATED_SCHEMA_VERSION}")
            self._set_metadata_no_commit("schema_version", str(CURATED_SCHEMA_VERSION))
            if self.embedding_model is not None and self.get_metadata("embedding_model") is None:
                # A STAMP IS A CLAIM OF PROVENANCE, so it goes through the same
                # refusal as a write (product, 2026-11-08). Now that every
                # caller passes its model -- including the read paths, which
                # create and initialise the DB on first run -- a leaked
                # test-embedder `search` over a POPULATED, UNSTAMPED legacy index
                # could stamp it "test-built", after which the guard reads that
                # stamp as "already a sandbox index" and waves every later test
                # write through. That is #217's takeover arriving through a read.
                #
                # `is_fresh` already prevents it for the ordinary legacy shape,
                # because an index with a `files` table is not fresh. It does NOT
                # prevent the pre-`files` schema generation, where a populated
                # index looks fresh to the line above -- which is the case this
                # check exists for.
                if not self._holds_content_without_identity():
                    self.stamp_identity_no_commit(self.embedding_model, self.dim)
        self.conn.commit()

    def _assert_write_allowed(self) -> None:
        """Refuse a write that would put foreign data into someone's real index.

        THE INVARIANT LIVES WHERE THE DESTRUCTION HAPPENS (#216). The same check
        was already called before the rebuild-and-swap, and only there, so six
        commands reached a destructive write through a different door and were
        never inspected -- `capture`, `confirm`, `invalidate`, `flag-suspect`,
        and (unnamed in the issue) `bootstrap` and `propose`. Calling it per
        write rather than per caller means the next writer added cannot miss it.

        TWO REFUSALS, because this PR made the second one necessary:

        1. test-built (or unnamed) data over a real index -- the clobber guard;
        2. a write whose model DISAGREES with the stamp. Every writer now
           declares its model, and `replace_file_and_chunks` keeps the stamp
           current, so without this a user who switches `embedding_model` and
           runs `capture` would have the old identity quietly overwritten and
           their mixed-model index would then pass every later check. Before
           this PR those writers stamped nothing, so the evidence survived and
           the next `search` failed loudly. Re-stamping instead of refusing
           would have been a regression introduced by the fix.

        NO MEMO. An earlier version cached the verdict per store, keyed on the
        DB file's `(st_dev, st_ino, st_size, st_mtime_ns)`. Review measured that
        this is unsound here: the connection runs in WAL mode, so a committed
        write lives in `-wal` and leaves the main file's size and mtime
        unchanged -- including another connection stamping a real identity,
        after which the cached "allowed" answer let a test embedder write into a
        now-real index. Keying on the `-wal` file as well would patch that one
        path; dropping the cache removes the entire class. The cost was measured
        rather than assumed: the guard returns before any I/O for a known real
        model, so only a test or unnamed writer reads the DB at all, and the
        suite's runtime was unchanged within noise.
        """
        assert_not_clobbering_real_index(self.db_path, self.embedding_model)
        if self.embedding_model is not None:
            # Raises IndexModelMismatchError when the stamp names a different
            # model; silent when nothing is stamped, which is what lets a real
            # model adopt a legacy index.
            self.check_model_identity(self.embedding_model, self.dim)

    def _holds_content_without_identity(self) -> bool:
        """True when this DB already holds chunks but records no embedding model.

        The precious state: an index written before identity stamping existed.
        Read through this connection (the schema has just been created, so the
        tables are guaranteed to exist) rather than by reopening the file.
        """
        if self.get_metadata("embedding_model") is not None:
            return False
        try:
            row = self.conn.execute("SELECT 1 FROM chunks LIMIT 1").fetchone()
        except sqlite3.Error:
            return True  # cannot tell: treat as precious rather than as empty
        return row is not None

    def list_tables(self) -> list[str]:
        """Return the names of all tables in the database."""
        rows = self.conn.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()
        return [r["name"] for r in rows]

    def needs_schema_migration(self) -> bool:
        """True when the on-disk curated index is older than the current schema.

        Primary signal is ``PRAGMA user_version`` vs :data:`CURATED_SCHEMA_VERSION`
        — a stamped version below the current one means the schema (now including
        the ``metadata`` identity table) is outdated and the index must be rebuilt.

        The original column-presence check is kept as a backstop for indexes built
        *before* versioning existed (those carry ``user_version == 0`` but may still
        have the timestamp columns). Critically, a version-2 index — timestamp
        columns present but NO ``metadata`` table, so unknown embedding provenance —
        is now caught by the version comparison and treated as needing a rebuild,
        rather than being silently trusted.
        """
        user_version = int(self.conn.execute("PRAGMA user_version").fetchone()[0])
        if user_version != 0 and user_version < CURATED_SCHEMA_VERSION:
            return True
        cols = {r["name"] for r in self.conn.execute("PRAGMA table_info(chunks)")}
        if "created" not in cols:
            return True
        # The `files.name` column carries the display name INDEX.md derives (C5).
        # A pre-versioning index without it cannot produce a faithful INDEX.md, so
        # it needs a rebuild even when the metadata table happens to be present.
        file_cols = {r["name"] for r in self.conn.execute("PRAGMA table_info(files)")}
        if "name" not in file_cols:
            return True
        # Pre-versioning index (user_version == 0) that nonetheless has the
        # timestamp columns: the absence of the metadata table means unknown
        # provenance, so it still needs a rebuild rather than a blind trust.
        return "metadata" not in self.list_tables()

    def reset_schema(self) -> None:
        """Drop and recreate the curated tables so a rebuild picks up schema changes."""
        self._assert_write_allowed()
        self.conn.executescript(
            "DROP TABLE IF EXISTS chunks; DROP TABLE IF EXISTS files; "
            "DROP TABLE IF EXISTS metadata;"
        )
        self.conn.commit()
        self.init_schema()

    # ------------------------- metadata / index identity -------------------------

    def _set_metadata_no_commit(self, key: str, value: str) -> None:
        """Upsert a single ``metadata`` row WITHOUT committing.

        CALLERS MUST ENSURE THE TABLE EXISTS. This issues a bare ``INSERT INTO
        metadata`` with no guard of its own, and since `init_schema` stopped
        creating that table on an existing index that lacks it (its absence is
        the migration backstop), "the table is there" is no longer something a
        caller can assume. The two callers both satisfy it: `init_schema`'s
        `schema_version` write runs only in the branch that just created the
        schema, and `stamp_identity_no_commit` creates the table first.

        Deferred commit so identity stamping can ride along with the surrounding
        write transaction (e.g. ``replace_file_and_chunks``) instead of forcing an
        extra fsync per file.
        """
        self.conn.execute(
            "INSERT INTO metadata(key, value) VALUES(?, ?) "
            "ON CONFLICT(key) DO UPDATE SET value=excluded.value",
            (key, value),
        )

    def get_metadata(self, key: str) -> str | None:
        """Return the ``metadata`` value for ``key``, or None if unset/absent.

        Returns None (rather than raising) when the ``metadata`` table itself is
        missing, so callers can treat a pre-C4 index as "no recorded identity".
        """
        if "metadata" not in self.list_tables():
            return None
        row = self.conn.execute("SELECT value FROM metadata WHERE key=?", (key,)).fetchone()
        return row["value"] if row else None

    def stamp_identity_no_commit(self, embedding_model: str, dim: int) -> None:
        """Record the embedding model + dimension that produced this index (no commit).

        Called on init and kept current on every write so the recorded identity
        always reflects the model actually used. Bundled into the caller's
        transaction; the caller commits.
        """
        # CREATE DEFENSIVELY, mirroring `SessionStore._stamp_embedding_model`:
        # `init_schema` no longer creates this table on a legacy index that
        # lacks it (it is the migration backstop), so the first writer to claim
        # provenance is the one that needs it to exist. Stamping must not be the
        # thing that crashes.
        #
        # `execute`, NOT `executescript` (review, 2026-11-23). `executescript`
        # issues an implicit COMMIT before it runs, which ENDS THE CALLER'S
        # TRANSACTION half way through a write: the chunks would be committed
        # separately from the identity that describes them, and a crash in the
        # window left behind would leave `metadata` present but EMPTY on an
        # index whose `user_version` is still 0 -- precisely the shape
        # `needs_schema_migration` reads as "already migrated, trust it". That
        # is the laundering this guard exists to prevent, so the fix must not
        # open a path back to it. The constant is a single statement, so one
        # `execute` is equivalent and stays inside the caller's transaction.
        self.conn.execute(SCHEMA_METADATA)
        self._set_metadata_no_commit("embedding_model", embedding_model)
        self._set_metadata_no_commit("embedding_dim", str(dim))

    def check_model_identity(self, embedding_model: str, dim: int) -> None:
        """Verify the configured model/dim matches what built the index, or fail loudly.

        Raises :class:`IndexModelMismatchError` when the index already records a
        DIFFERENT embedding model or dimension. An index with NO recorded
        identity (no ``metadata`` rows) is NOT decided here — that "unknown
        provenance" case is handled as a needs-rebuild by
        :meth:`needs_schema_migration` (the ``metadata`` table is absent on any
        pre-C4 index). An empty index that simply hasn't been stamped yet (e.g.
        a freshly created DB about to be populated by the same model) passes.
        """
        stored_model = self.get_metadata("embedding_model")
        stored_dim_str = self.get_metadata("embedding_dim")
        if stored_model is None and stored_dim_str is None:
            return
        stored_dim = int(stored_dim_str) if stored_dim_str is not None else None
        if stored_model != embedding_model or stored_dim != dim:
            raise IndexModelMismatchError(
                self.db_path, stored_model, stored_dim, embedding_model, dim
            )

    def distinct_file_timestamps(self) -> list[dict[str, Any]]:
        """One row per indexed file: ``{file_path, updated, created, last_confirmed}``.

        ``last_confirmed`` (#87) lets review/overdue key off confirmation age rather
        than edit age — a recently *confirmed* memory is not overdue even if it was
        last *edited* long ago.
        """
        rows = self.conn.execute(
            "SELECT file_path, MAX(updated) AS updated, MAX(created) AS created, "
            "MAX(last_confirmed) AS last_confirmed FROM chunks GROUP BY file_path"
        ).fetchall()
        return [
            dict(
                file_path=r["file_path"],
                updated=r["updated"],
                created=r["created"],
                last_confirmed=r["last_confirmed"],
            )
            for r in rows
        ]

    def _upsert_file_no_commit(
        self, path: str, mtime: int, content_hash: str, *, name: str = ""
    ) -> None:
        """Insert/update a file row WITHOUT committing.

        The commit is deferred so the caller can bundle the files-row write with
        the chunk writes into one transaction (see ``replace_file_and_chunks``).
        The invariant that depends on this: ``content_hash`` must not be visible
        to a future incremental run until the matching chunks have also landed.

        ``name`` is the file's frontmatter display name, recorded so INDEX.md can
        be derived from the store rather than a second filesystem walk (C5).
        """
        self.conn.execute(
            "INSERT INTO files(path, mtime, content_hash, name) VALUES(?,?,?,?) "
            "ON CONFLICT(path) DO UPDATE SET mtime=excluded.mtime, "
            "content_hash=excluded.content_hash, name=excluded.name, "
            "indexed_at=strftime('%s','now')",
            (path, mtime, content_hash, name),
        )

    def upsert_file(self, path: str, mtime: int, content_hash: str, *, name: str = "") -> None:
        """Insert or update a file's mtime, content hash, name, and indexed timestamp.

        Standalone committing wrapper. The indexing path does NOT use this — it
        goes through ``replace_file_and_chunks`` so the hash and chunks commit
        together. Kept for callers (and tests) that write a files row directly.
        """
        self._assert_write_allowed()
        self._upsert_file_no_commit(path, mtime, content_hash, name=name)
        self.conn.commit()

    def get_file(self, path: str) -> dict[str, Any] | None:
        """Return the file row for ``path``, or None if it is not indexed."""
        row = self.conn.execute(
            "SELECT path, mtime, content_hash, name, indexed_at FROM files WHERE path=?",
            (path,),
        ).fetchone()
        return dict(row) if row else None

    def all_files(self) -> list[dict[str, Any]]:
        """Return every indexed file's path, mtime, content hash, and name."""
        rows = self.conn.execute("SELECT path, mtime, content_hash, name FROM files").fetchall()
        return [dict(r) for r in rows]

    def all_files_for_index_md(self) -> list[dict[str, Any]]:
        """Return one record per indexed file for deriving INDEX.md (C5).

        Each record carries ``path``, ``name`` (frontmatter display name), and the
        file's ``tags`` / ``aliases`` (decoded from any one of its chunks — they
        are identical across a file's chunks). Deriving INDEX.md from this instead
        of re-walking and re-``parse_file``-ing the disk closes the TOCTOU window
        where INDEX.md could disagree with the index it is supposed to describe:
        a file the indexer skipped (bad frontmatter) is absent from the store, so
        it is absent from INDEX.md too — by construction, not by a second guess.

        A file whose chunks somehow carry no tag/alias rows still appears (with
        empty lists), so it is never silently dropped from the listing.
        """
        rows = self.conn.execute(
            "SELECT f.path AS path, f.name AS name, "
            "       (SELECT c.tags_json FROM chunks c WHERE c.file_path = f.path LIMIT 1) "
            "         AS tags_json, "
            "       (SELECT c.aliases_json FROM chunks c WHERE c.file_path = f.path LIMIT 1) "
            "         AS aliases_json "
            "FROM files f "
            "ORDER BY f.path"
        ).fetchall()
        out: list[dict[str, Any]] = []
        for r in rows:
            out.append(
                dict(
                    path=r["path"],
                    name=r["name"],
                    tags=json.loads(r["tags_json"]) if r["tags_json"] else [],
                    aliases=json.loads(r["aliases_json"]) if r["aliases_json"] else [],
                )
            )
        return out

    def delete_file(self, path: str) -> None:
        """Delete a file row; its chunks are removed via ON DELETE CASCADE."""
        # Guarded like any other write: the 2026-08-18 shape removes a real
        # user's files as readily as it overwrites their chunks, because an
        # incremental run deletes every indexed path the sandbox cannot see.
        self._assert_write_allowed()
        # ON DELETE CASCADE (enforced via PRAGMA foreign_keys=ON) removes associated chunks
        self.conn.execute("DELETE FROM files WHERE path=?", (path,))
        self.conn.commit()

    def _replace_chunks_no_commit(
        self,
        file_path: str,
        chunks: list[dict[str, Any]],
        *,
        created: str | None = None,
        updated: str | None = None,
        valid_from: str | None = None,
        invalidated_at: str | None = None,
        last_confirmed: str | None = None,
        suspected_at: str | None = None,
        suspect_reason: str | None = None,
    ) -> None:
        """Delete-and-reinsert a file's chunks WITHOUT committing.

        The commit is deferred so the caller can bundle this with the files-row
        upsert into one transaction (see ``replace_file_and_chunks``). If the
        inserts fail partway, the enclosing ``with conn:`` rolls the whole thing
        back — the old chunks AND the old hash survive intact.
        """
        cur = self.conn.cursor()
        cur.execute("DELETE FROM chunks WHERE file_path=?", (file_path,))
        for c in chunks:
            emb: np.ndarray = c["embedding"]
            if emb.dtype != np.float32:
                emb = emb.astype(np.float32)
            cur.execute(
                "INSERT INTO chunks(file_path, heading, line_start, line_end, "
                "text, tags_json, aliases_json, created, updated, valid_from, "
                "invalidated_at, last_confirmed, suspected_at, suspect_reason, "
                "embedding) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)",
                (
                    file_path,
                    c.get("heading"),
                    int(c["line_start"]),
                    int(c["line_end"]),
                    c["text"],
                    json.dumps(c.get("tags", [])),
                    json.dumps(c.get("aliases", [])),
                    created,
                    updated,
                    valid_from,
                    invalidated_at,
                    last_confirmed,
                    suspected_at,
                    suspect_reason,
                    emb.tobytes(),
                ),
            )

    def replace_chunks_for_file(
        self,
        file_path: str,
        chunks: list[dict[str, Any]],
        *,
        created: str | None = None,
        updated: str | None = None,
        valid_from: str | None = None,
        invalidated_at: str | None = None,
        last_confirmed: str | None = None,
        suspected_at: str | None = None,
        suspect_reason: str | None = None,
    ) -> None:
        """Replace a file's chunks; the file-level timestamps go on each row.

        Standalone committing wrapper. The indexing path does NOT use this — it
        goes through ``replace_file_and_chunks`` so chunks commit together with
        the files-row hash. Kept for callers (and tests) that already hold a
        files row and only want to (re)write its chunks.
        """
        self._assert_write_allowed()
        self._replace_chunks_no_commit(
            file_path,
            chunks,
            created=created,
            updated=updated,
            valid_from=valid_from,
            invalidated_at=invalidated_at,
            last_confirmed=last_confirmed,
            suspected_at=suspected_at,
            suspect_reason=suspect_reason,
        )
        self.conn.commit()

    def replace_file_and_chunks(
        self,
        path: str,
        mtime: int,
        content_hash: str,
        chunks: list[dict[str, Any]],
        *,
        name: str = "",
        created: str | None = None,
        updated: str | None = None,
        valid_from: str | None = None,
        invalidated_at: str | None = None,
        last_confirmed: str | None = None,
        suspected_at: str | None = None,
        suspect_reason: str | None = None,
    ) -> None:
        """Atomically (re)write a file's identity row AND its chunks in ONE txn.

        This is the single write path the indexer uses per file. The files-row
        UPSERT, the chunk DELETE, and the chunk INSERTs all run inside one
        ``with self.conn:`` block, so they commit together or not at all.

        Why this matters (the #18 root cause): ``content_hash`` is the marker an
        incremental ``update()`` uses to decide "unchanged → skip". If the hash
        were committed before the chunks landed, a crash/kill in between would
        leave a files row advertising the NEW hash but with STALE or MISSING
        chunks — and the next run would skip it forever (silent corruption).
        Bundling them means a mid-write crash rolls back to the OLD hash + OLD
        chunks, which the next run sees as "changed" and cleanly re-indexes.

        Mirrors ``sessions/ingest.py::ingest_file``, which already records the
        file-seen marker only after the messages+embeddings commit.
        """
        self._assert_write_allowed()
        with self.conn:
            self._upsert_file_no_commit(path, mtime, content_hash, name=name)
            self._replace_chunks_no_commit(
                path,
                chunks,
                created=created,
                updated=updated,
                valid_from=valid_from,
                invalidated_at=invalidated_at,
                last_confirmed=last_confirmed,
                suspected_at=suspected_at,
                suspect_reason=suspect_reason,
            )
            # Keep the recorded identity current with every write, so it always
            # names the model that actually produced the on-disk vectors. Stamped
            # inside the same transaction as the chunks it describes, so the
            # identity can never drift ahead of (or behind) the data.
            if self.embedding_model is not None:
                self.stamp_identity_no_commit(self.embedding_model, self.dim)

    def all_chunks_for_file(self, file_path: str) -> list[dict[str, Any]]:
        """Return all chunks for a file, with tags and aliases decoded from JSON."""
        rows = self.conn.execute(
            "SELECT id, heading, line_start, line_end, text, tags_json, aliases_json "
            "FROM chunks WHERE file_path=?",
            (file_path,),
        ).fetchall()
        return [
            dict(
                id=r["id"],
                heading=r["heading"],
                line_start=r["line_start"],
                line_end=r["line_end"],
                text=r["text"],
                tags=json.loads(r["tags_json"]),
                aliases=json.loads(r["aliases_json"]),
            )
            for r in rows
        ]

    def search(self, query_vec: np.ndarray, top_k: int = 5) -> list[dict[str, Any]]:
        """Return the ``top_k`` chunks most similar to ``query_vec`` by cosine similarity.

        Deliberate full scan: every chunk's embedding is loaded and scored in numpy.
        Correct and fast for the curated corpus (hundreds–low-thousands of chunks).
        If ``include`` ever grows the curated set into the tens of thousands, swap
        this for a vec0 KNN path (the extension load + KNN query SessionStore already
        uses) — tracked in #90. Until then a full scan is the honest, simplest choice.
        """
        if query_vec.dtype != np.float32:
            query_vec = query_vec.astype(np.float32)
        rows = self.conn.execute(
            "SELECT id, file_path, heading, line_start, line_end, text, "
            "tags_json, aliases_json, created, updated, valid_from, "
            "invalidated_at, last_confirmed, suspected_at, suspect_reason, "
            "embedding FROM chunks"
        ).fetchall()
        if not rows:
            return []
        vecs = np.vstack([np.frombuffer(r["embedding"], dtype=np.float32) for r in rows])
        # Cosine similarity: dot(v, q) / (||v|| * ||q||); small epsilon avoids division by zero
        norms = np.linalg.norm(vecs, axis=1) + 1e-12
        qnorm = float(np.linalg.norm(query_vec)) + 1e-12
        scores = (vecs @ query_vec) / (norms * qnorm)
        idx = np.argsort(-scores)[:top_k]
        out: list[dict[str, Any]] = []
        for i in idx:
            r = rows[i]
            out.append(
                dict(
                    id=r["id"],
                    file_path=r["file_path"],
                    heading=r["heading"],
                    line_start=r["line_start"],
                    line_end=r["line_end"],
                    text=r["text"],
                    tags=json.loads(r["tags_json"]),
                    aliases=json.loads(r["aliases_json"]),
                    created=r["created"],
                    updated=r["updated"],
                    valid_from=r["valid_from"],
                    invalidated_at=r["invalidated_at"],
                    last_confirmed=r["last_confirmed"],
                    suspected_at=r["suspected_at"],
                    suspect_reason=r["suspect_reason"],
                    cosine_score=float(scores[i]),
                    score=float(scores[i]),  # back-compat alias (= cosine; pre-ranking readers)
                )
            )
        return out

    def __enter__(self) -> IndexStore:
        return self

    def __exit__(self, exc_type, exc_val, exc_tb) -> None:
        self.close()

    def close(self) -> None:
        """Close the underlying SQLite connection. Always call when done."""
        self.conn.close()
