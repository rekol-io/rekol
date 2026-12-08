"""Every writer command reports an index refusal as an error, not a traceback.

QA, 2026-11-11: on a model switch `rekol capture` refused correctly and then
died with about twenty lines of Python traceback, with the two remedies below
the stack. The refusal is new in #216 — before it, those commands could not
refuse at all — and the release notes advertise it, so the message is part of
the feature rather than a detail.
"""

from __future__ import annotations

import ast
from pathlib import Path

import pytest
from click.testing import CliRunner

from rekol.cli_common import index_refusals_reported
from rekol.safety import RealIndexClobberError
from rekol.store import IndexModelMismatchError

REAL_MODEL = "BAAI/bge-small-en-v1.5"
OTHER_REAL = "sentence-transformers/all-MiniLM-L6-v2"


def _refusals() -> list[Exception]:
    return [
        IndexModelMismatchError(Path("/x/index.db"), REAL_MODEL, 384, OTHER_REAL, 384),
        RealIndexClobberError(Path("/x/index.db"), REAL_MODEL, "test-hashing"),
    ]


@pytest.mark.parametrize("error", _refusals(), ids=["model-mismatch", "clobber"])
def test_the_helper_reports_and_exits_without_a_traceback(error: Exception) -> None:
    """Both refusal types, caught, printed, exit 1."""
    runner = CliRunner()

    import click

    @click.command()
    def victim() -> None:
        with index_refusals_reported():
            raise error

    result = runner.invoke(victim, [])
    assert result.exit_code == 1, result.output
    assert isinstance(result.exception, SystemExit), (
        f"a {type(result.exception).__name__} escaped to the user"
    )
    assert "error:" in result.output
    assert str(error).splitlines()[0][:40] in result.output


def test_the_helper_can_add_a_line_without_losing_the_remedy() -> None:
    """`capture`'s extra line must not displace the remedies."""
    runner = CliRunner()

    import click

    error = IndexModelMismatchError(Path("/x/index.db"), REAL_MODEL, 384, OTHER_REAL, 384)

    @click.command()
    def victim() -> None:
        with index_refusals_reported("Your memory was saved to /m/n.md but not indexed."):
            raise error

    result = runner.invoke(victim, [])
    assert result.exit_code == 1
    assert "Your memory was saved to /m/n.md but not indexed." in result.output
    assert "rekol index rebuild" in result.output, "the remedy was pushed out"
    assert f"set embedding_model back to {REAL_MODEL!r}" in result.output


# ---------------------------------------------------------------------------
# The enumeration is DERIVED, because the hand-written one gave a false pass
# ---------------------------------------------------------------------------
# The first version of this test iterated a hardcoded dict of three filenames.
# `cli_index.py` was not in it, so `index update` -- the command the background
# auto-reindex hook runs -- could raise `RealIndexClobberError` as a bare
# traceback and this test stayed green (review, 2026-11-23). It also matched the
# reporter by scanning an 8-line window above the call, which is a proximity
# guess rather than a scope.
#
# So: walk the real syntax tree of every CLI module, find every call to a
# guarded write, and require each one to be lexically INSIDE a
# `with index_refusals_reported(...)`. Adding a writer module now cannot pass
# without reporting, which is what the helper's docstring already promised.

REPORTER = "index_refusals_reported"

# `IndexStore`'s guarded write entry points, plus the two `Indexer` methods that
# reach them. Asserted against the real source below, not trusted from memory.
GUARDED_WRITES = frozenset(
    {
        "upsert_file",
        "delete_file",
        "replace_chunks_for_file",
        "replace_file_and_chunks",
        "reset_schema",
        "update",
        "rebuild",
    }
)


def _source_dir() -> Path:
    return Path(__file__).resolve().parent.parent / "src" / "rekol"


def _handler_names(handler: ast.ExceptHandler) -> set[str]:
    caught = handler.type
    if caught is None:
        return set()
    nodes = caught.elts if isinstance(caught, ast.Tuple) else [caught]
    names = set()
    for node in nodes:
        if isinstance(node, ast.Name):
            names.add(node.id)
        elif isinstance(node, ast.Attribute):
            names.add(node.attr)
    return names


class _WriteCallScan(ast.NodeVisitor):
    """Collect `(method, lineno, how_it_is_covered)` for guarded writes.

    Two mechanisms count, because the requirement is that the USER never sees a
    traceback, not that one particular helper is used:

    * ``reporter`` — lexically inside ``with index_refusals_reported(...)``.
    * ``except``   — lexically inside a ``try`` whose handlers name
      ``RealIndexClobberError``. `cli_common`'s auto-rebuild does this: it has to
      close the store and sits among sibling handlers for `IndexBusyError` and
      `OSError`, and a SEARCH must not be made to exit through a helper designed
      for writer commands.
    """

    def __init__(self) -> None:
        self.reporter_depth = 0
        self.handler_depth = 0
        self.sites: list[tuple[str, int, str]] = []

    def _is_reporter(self, item: ast.withitem) -> bool:
        call = item.context_expr
        if not isinstance(call, ast.Call):
            return False
        func = call.func
        name = func.id if isinstance(func, ast.Name) else getattr(func, "attr", None)
        return name == REPORTER

    def visit_With(self, node: ast.With) -> None:
        opened = sum(1 for item in node.items if self._is_reporter(item))
        for item in node.items:
            self.visit(item.context_expr)  # a write in the `with` header is not inside it
        self.reporter_depth += opened
        for statement in node.body:
            self.visit(statement)
        self.reporter_depth -= opened

    def visit_Try(self, node: ast.Try) -> None:
        catches = any("RealIndexClobberError" in _handler_names(h) for h in node.handlers)
        self.handler_depth += 1 if catches else 0
        for statement in node.body:  # only the body is protected
            self.visit(statement)
        self.handler_depth -= 1 if catches else 0
        for handler in node.handlers:
            self.generic_visit(handler)
        for statement in [*node.orelse, *node.finalbody]:
            self.visit(statement)

    def visit_Call(self, node: ast.Call) -> None:
        func = node.func
        # Only no-argument attribute calls: `idx.update()` and `store.reset_schema()`
        # look like this, while `some_dict.update(other)` and `warn(...)` do not.
        if (
            isinstance(func, ast.Attribute)
            and func.attr in GUARDED_WRITES
            and not node.args
            and not node.keywords
        ):
            if self.reporter_depth > 0:
                how = "reporter"
            elif self.handler_depth > 0:
                how = "except"
            else:
                how = ""
            self.sites.append((func.attr, node.lineno, how))
        self.generic_visit(node)


def _write_sites() -> dict[str, list[tuple[str, int, str]]]:
    found: dict[str, list[tuple[str, int, str]]] = {}
    for path in sorted(_source_dir().glob("cli_*.py")):
        scan = _WriteCallScan()
        scan.visit(ast.parse(path.read_text(encoding="utf-8")))
        if scan.sites:
            found[path.name] = scan.sites
    return found


def test_the_guarded_write_names_are_the_real_ones() -> None:
    """A scan for names that no longer exist would pass while seeing nothing."""
    store_source = (_source_dir() / "store.py").read_text(encoding="utf-8")
    guarded = {
        node.name
        for node in ast.walk(ast.parse(store_source))
        if isinstance(node, ast.FunctionDef)
        and any(
            isinstance(inner, ast.Call)
            and isinstance(inner.func, ast.Attribute)
            and inner.func.attr == "_assert_write_allowed"
            for inner in ast.walk(node)
        )
    }
    assert guarded, "found no method calling _assert_write_allowed — the scan has gone blind"
    assert guarded <= GUARDED_WRITES, (
        f"store.py guards write methods this test does not know about: {sorted(guarded - GUARDED_WRITES)}"
    )


def test_the_writer_set_is_derived_and_still_finds_the_known_writers() -> None:
    """Non-vacuity: zero findings and total blindness print the same green."""
    sites = _write_sites()
    assert {"cli_capture.py", "cli_confidence.py", "cli_invalidate.py", "cli_index.py"} <= set(
        sites
    ), f"the scan stopped seeing known writer modules; it found {sorted(sites)}"
    # Measured, not assumed: these two construct a store and only read through
    # it (recall, dedupe), so a refusal handler there would describe a path that
    # does not exist. If either starts writing, it appears here and the next
    # test requires it to report.
    assert "cli_bootstrap.py" not in sites
    assert "cli_propose.py" not in sites


def test_every_guarded_write_in_a_cli_reports_its_refusal() -> None:
    """NO WRITER MAY FORGET IT, which is why this is a scan and not a habit."""
    sites = _write_sites()
    violations = [
        f"{filename}:{lineno} calls .{method}() with no refusal handling"
        for filename, found in sites.items()
        for method, lineno, how in found
        if not how
    ]
    assert not violations, (
        "these writes can refuse but would reach the user as a traceback:\n  "
        + ("\n  ".join(violations))
    )
    # The helper itself must still be in use somewhere, or this test would pass
    # on a tree where every writer had quietly grown its own ad-hoc handler.
    mechanisms = {how for found in sites.values() for _, _, how in found}
    assert "reporter" in mechanisms, (
        f"no writer uses `{REPORTER}` any more; mechanisms seen: {sorted(mechanisms)}"
    )


def test_capture_says_the_memory_was_saved_when_indexing_is_refused(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """QA's case, end to end: the file is written BEFORE the index write.

    So "refused" must not read as "lost". `capture` writes the memory, the
    indexing is refused, and the message has to say which happened.
    """
    from rekol.cli_capture import main as capture_main

    home = tmp_path / "home"
    (home / "topics").mkdir(parents=True)
    (home / "rekol.config.yaml").write_text("embedding_model: test-hashing\n")
    monkeypatch.setenv("REKOL_HOME", str(home))
    for var in ("MEMORY_HOME", "REKOL_INDEX_DIR", "REKOL_ARCHIVE_DIR", "REKOL_TOOLS_HOME"):
        monkeypatch.delenv(var, raising=False)

    # Refuse at the chokepoint, the way a model switch does.
    from rekol.store import IndexStore

    def refuse(self: IndexStore) -> None:
        raise IndexModelMismatchError(self.db_path, REAL_MODEL, 384, "test-hashing", 384)

    monkeypatch.setattr(IndexStore, "_assert_write_allowed", refuse)

    result = CliRunner().invoke(
        capture_main,
        [
            "--layer",
            "topic",
            "--file",
            "note.md",
            "--name",
            "note",
            "--description",
            "a note",
            "--body",
            "some body text",
        ],
    )
    assert result.exit_code == 1, result.output
    assert isinstance(result.exception, SystemExit), (
        f"a {type(result.exception).__name__} escaped out of capture"
    )
    assert "was saved to" in result.output, result.output
    assert "not indexed" in result.output, result.output
    assert "rekol index rebuild" in result.output, result.output
    written = list((home / "topics").glob("*.md"))
    assert written, "capture refused AND lost the memory — the message would be a lie"


def test_index_update_refuses_without_a_traceback_on_an_unstamped_real_index(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """The 2026-08-18 shape, through the command the auto-reindex hook runs.

    `index update`'s pre-flight `check_model_identity` is SILENT when the index
    records no model at all — which is what `capture` produced before #216,
    because it passed no model. So the guard fires later, at the write, and
    before this fix that arrived as a bare traceback (review, 2026-11-23). The
    hardcoded enumeration never looked at `cli_index.py`, so nothing caught it.
    """
    import numpy as np

    from rekol.cli_index import main as index_main
    from rekol.embeddings import get_embedder
    from rekol.store import IndexStore

    home = tmp_path / "home"
    (home / "topics").mkdir(parents=True)
    (home / "rekol.config.yaml").write_text("embedding_model: test-hashing\n")
    (home / "topics" / "note.md").write_text("# note\n\nsomething to index\n")
    index_dir = tmp_path / "cache"
    monkeypatch.setenv("REKOL_HOME", str(home))
    monkeypatch.setenv("REKOL_INDEX_DIR", str(index_dir))
    monkeypatch.setenv("REKOL_ARCHIVE_DIR", str(tmp_path / "archive"))
    for var in ("MEMORY_HOME", "REKOL_TOOLS_HOME"):
        monkeypatch.delenv(var, raising=False)

    # SEAL THE PROBE before it runs: every path this command touches must be
    # inside tmp_path, or the test would write into the developer's real cache.
    from rekol.config import load_config

    cfg = load_config()
    assert tmp_path in cfg.index_db_path.parents, f"index escaped the tmp tree: {cfg.index_db_path}"
    assert tmp_path in cfg.memory_home.parents or cfg.memory_home == home, (
        f"memory home escaped the tmp tree: {cfg.memory_home}"
    )

    # A populated index on the CURRENT schema with no recorded model: it does
    # not need migration, so the command gets past the schema gate and reaches
    # the write, which is the path under test.
    dim = get_embedder("test-hashing").dim
    seed = IndexStore(db_path=cfg.index_db_path, dim=dim, embedding_model=REAL_MODEL)
    seed.init_schema()
    seed.replace_file_and_chunks(
        path=str(home / "topics" / "old.md"),
        mtime=1,
        content_hash="deadbeef",
        chunks=[
            {
                "text": "the user's real memory",
                "line_start": 1,
                "line_end": 1,
                "embedding": np.zeros(dim, dtype=np.float32),
            }
        ],
    )
    seed.conn.execute("DELETE FROM metadata WHERE key IN ('embedding_model','embedding_dim')")
    seed.conn.commit()
    assert not seed.needs_schema_migration(), (
        "the seed index needs migration, so this test would exit at the schema gate "
        "instead of reaching the guarded write"
    )
    seed.close()

    result = CliRunner().invoke(index_main, ["update"])

    assert result.exit_code == 1, result.output
    assert isinstance(result.exception, SystemExit), (
        f"a {type(result.exception).__name__} escaped out of `index update`"
    )
    assert "Traceback" not in result.output, result.output
    assert "error:" in result.output, result.output
    assert "schema is out of date" not in result.output, (
        "exited at the schema gate, so the guarded write was never reached"
    )


def test_index_update_reports_a_refusal_from_the_delete_path_too(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Codex's P2-3 probe, ported: the refusal can arrive from `delete_file`.

    The other `index update` test reaches the guard through a WRITE of a new
    file. Codex's fixture reaches it through a DELETION: an anonymous store with
    one indexed file, then an empty memory tree, so `update` tries to remove the
    row — and `delete_file` is guarded too. Same command, different entry point,
    and the pre-flight identity check is silent for both because the index
    records no model at all.

    Sealed deliberately: Codex's original set only REKOL_HOME, and with
    REKOL_INDEX_DIR unset the index resolves into `~/.cache/rekol/<hash>`.
    """
    from rekol.cli_index import main as index_main
    from rekol.config import load_config
    from rekol.store import IndexStore

    home = tmp_path / "memory"
    home.mkdir()
    (home / "rekol.config.yaml").write_text("embedding_model: test-hashing\n")
    monkeypatch.setenv("REKOL_HOME", str(home))
    monkeypatch.setenv("REKOL_INDEX_DIR", str(tmp_path / "cache"))
    monkeypatch.setenv("REKOL_ARCHIVE_DIR", str(tmp_path / "archive"))
    for var in ("MEMORY_HOME", "REKOL_TOOLS_HOME"):
        monkeypatch.delenv(var, raising=False)

    cfg = load_config()
    assert tmp_path in cfg.index_db_path.parents, f"index escaped tmp: {cfg.index_db_path}"

    store = IndexStore(db_path=cfg.index_db_path, dim=384, embedding_model=None)
    store.init_schema()
    store.upsert_file("/precious.md", 1, "old-hash")
    assert not store.needs_schema_migration(), "fixture would exit at the schema gate"
    store.close()

    result = CliRunner().invoke(index_main, ["update"])

    assert isinstance(result.exception, SystemExit), (
        f"a {type(result.exception).__name__} escaped out of `index update`"
    )
    assert result.exit_code == 1, result.output
    assert "error:" in result.output, result.output
