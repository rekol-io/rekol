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
# So: walk the real syntax tree of every CLI module, find every DIRECT call to a
# guarded write, and require each one to be lexically INSIDE a
# `with index_refusals_reported(...)` or a `try` that names the refusal.
#
# STATE THE SCOPE HONESTLY (product's ruling, 2026-12-07). This catches a new
# writer module added in the ordinary way — a direct `store.delete_file(path)`
# or `idx.update()` in a `cli_*.py` with no handling around it. It does not and
# cannot catch every way a refusal could reach a user as a traceback: a write
# reached through a variable or a non-literal `getattr`, a helper in a module
# this glob does not read, a `with` block that swallows the error. Those either
# fail closed (reported as uncovered, see `_WriteCallScan`) or are invisible,
# and an invisible one is not a passing grade — it is an untested path.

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

# The subset that takes NO parameters in the real source, measured below by
# `test_the_zero_argument_writes_really_take_no_arguments`.
#
# WHY THIS SET EXISTS (Codex re-review, 2026-12-07): the scanner used to require
# that a call have no arguments at all, which quietly excluded
# `delete_file(path)`, `upsert_file(path, ...)`, `replace_chunks_for_file(...)`
# and `replace_file_and_chunks(...)` — i.e. every guarded write that takes a
# path, which is the normal form of all four. It happened to miss nothing,
# because today every guarded write reached from a `cli_*.py` is a bare
# `idx.update()` / `idx.rebuild()`; the enumeration was one `store.delete_file(p)`
# away from passing while blind to it. The restriction only ever existed to
# avoid `some_dict.update(other)`, so it now applies to just the names where a
# builtin collides: an argument to one of THESE means it is not our method,
# while an argument to any other guarded write is expected.
_ZERO_ARG_WRITES = frozenset({"update", "rebuild", "reset_schema"})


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

    EXACTLY WHAT THIS ENFORCES, and nothing more (product's ruling,
    2026-12-07). This is a **bounded lexical convention**, not a call-graph. It
    decides coverage from the syntax immediately around a reference, so it can
    be read off the page and cannot quietly disagree with itself. It does NOT
    prove that a refusal is reported — only that each reference it can see sits
    inside one of the two constructs below. A CLI can still mishandle a refusal
    in ways this never examines: a `with` block that swallows the exception, a
    helper in another module, a write performed by something that is not a
    direct method call.

    What counts as covered:

    * ``reporter`` — lexically inside ``with index_refusals_reported(...)``.
    * ``except``   — lexically inside a ``try`` whose handlers name
      ``RealIndexClobberError``. `cli_common`'s auto-rebuild does this: it has to
      close the store and sits among sibling handlers for `IndexBusyError` and
      `OSError`, and a SEARCH must not be made to exit through a helper designed
      for writer commands.

    Where it FAILS CLOSED rather than guessing:

    * an attribute load of a guarded name that is **not** in call position
      (``remove = store.delete_file``) — the call happens somewhere this scan
      does not follow, so it is reported as uncovered;
    * ``getattr(store, "delete_file")`` with a literal name, for the same
      reason. A non-literal (``getattr(store, name)``) is invisible and this
      scan makes no claim about it;
    * a reference inside a **nested** ``def``, ``async def`` or ``lambda``,
      which starts from zero coverage however deep the enclosing ``with`` was:
      a deferred body does not run inside the context manager that lexically
      surrounds its definition.
    """

    def __init__(self) -> None:
        self.reporter_depth = 0
        self.handler_depth = 0
        self.sites: list[tuple[str, int, str]] = []

    def _how(self) -> str:
        if self.reporter_depth > 0:
            return "reporter"
        if self.handler_depth > 0:
            return "except"
        return ""

    def _enter_deferred_body(self, node: ast.AST) -> None:
        """A nested function/lambda body inherits NO coverage from its site."""
        saved_reporter, saved_handler = self.reporter_depth, self.handler_depth
        self.reporter_depth = 0
        self.handler_depth = 0
        self.generic_visit(node)
        self.reporter_depth, self.handler_depth = saved_reporter, saved_handler

    def visit_FunctionDef(self, node: ast.FunctionDef) -> None:
        self._enter_deferred_body(node)

    def visit_AsyncFunctionDef(self, node: ast.AsyncFunctionDef) -> None:
        self._enter_deferred_body(node)

    def visit_Lambda(self, node: ast.Lambda) -> None:
        self._enter_deferred_body(node)

    def visit_Attribute(self, node: ast.Attribute) -> None:
        # Reached only for attribute loads NOT in call position: `visit_Call`
        # consumes its own `func` and never hands it back here.
        if node.attr in GUARDED_WRITES:
            self.sites.append((node.attr, node.lineno, ""))
        self.generic_visit(node)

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
        consumed_func = False
        # An argument disqualifies a call ONLY for the zero-parameter names, where
        # a builtin collides (`some_dict.update(other)`). `store.delete_file(path)`
        # and the other path-taking writes must be seen — see `_ZERO_ARG_WRITES`.
        if isinstance(func, ast.Attribute) and func.attr in GUARDED_WRITES:
            if not (func.attr in _ZERO_ARG_WRITES and (node.args or node.keywords)):
                self.sites.append((func.attr, node.lineno, self._how()))
            # Either way this attribute was examined AS A CALL; do not let
            # `visit_Attribute` see it again and report it as an indirect load.
            consumed_func = True
        elif (
            isinstance(func, ast.Name)
            and func.id == "getattr"
            and len(node.args) >= 2
            and isinstance(node.args[1], ast.Constant)
            and node.args[1].value in GUARDED_WRITES
        ):
            # `getattr(store, "delete_file")` — a real reference the lexical rule
            # cannot follow, so it is uncovered by definition.
            self.sites.append((str(node.args[1].value), node.lineno, ""))

        if consumed_func and isinstance(func, ast.Attribute):
            self.visit(func.value)  # `build_store().delete_file(p)` still gets scanned
        elif func is not None:
            self.visit(func)
        for child in [*node.args, *node.keywords]:
            self.visit(child)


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


def test_the_zero_argument_writes_really_take_no_arguments() -> None:
    """`_ZERO_ARG_WRITES` is measured against the source, never assumed.

    The scanner drops an argument-bearing call only for these names. If one of
    them gained a parameter — or a path-taking write lost its parameters — the
    exclusion would start hiding real calls, which is exactly the blindness this
    replaced. So derive the real arity from the source and compare.
    """
    zero: set[str] = set()
    takes_arguments: set[str] = set()
    for module in ("store.py", "indexer.py"):
        tree = ast.parse((_source_dir() / module).read_text(encoding="utf-8"))
        for node in ast.walk(tree):
            if not isinstance(node, ast.FunctionDef) or node.name not in GUARDED_WRITES:
                continue
            spec = node.args
            named = [
                arg.arg
                for arg in (*spec.posonlyargs, *spec.args, *spec.kwonlyargs)
                if arg.arg != "self"
            ]
            # `*args`/`**kwargs` ACCEPT arguments even with no named parameter,
            # so a method that grew one must not read as zero-arity: the scanner
            # would then start dropping real calls to it (Codex, 2026-12-07).
            variadic = spec.vararg is not None or spec.kwarg is not None
            (zero if not named and not variadic else takes_arguments).add(node.name)

    assert zero | takes_arguments == set(GUARDED_WRITES), (
        "could not find every guarded write in the source, so this comparison is "
        f"partly vacuous; missing {sorted(set(GUARDED_WRITES) - (zero | takes_arguments))}"
    )
    assert zero == _ZERO_ARG_WRITES, (
        "the real zero-parameter writes are not the ones the scanner excludes "
        f"arguments for: source says {sorted(zero)}, _ZERO_ARG_WRITES says "
        f"{sorted(_ZERO_ARG_WRITES)}"
    )


@pytest.mark.parametrize(
    "expression",
    [
        "store.delete_file(path)",
        "store.upsert_file(path, 1, 'hash')",
        "store.replace_chunks_for_file(path, [])",
        "store.replace_file_and_chunks(path=path, mtime=1, content_hash='h', chunks=[])",
    ],
    ids=["delete", "upsert", "replace-chunks", "replace-both-kwargs"],
)
def test_the_scanner_sees_an_unguarded_write_that_takes_arguments(expression: str) -> None:
    """Codex's mutation probe, ported: positional AND keyword forms must be seen.

    This is the test the old scanner could not pass. Each of these is a real
    guarded write with no refusal handling around it, so the scanner must report
    it with empty coverage — if it returns nothing, the enumeration is blind
    again and `test_every_guarded_write_in_a_cli_reports_its_refusal` would pass
    on a CLI that hands the user a traceback.
    """
    scan = _WriteCallScan()
    scan.visit(ast.parse(f"def command(store, path):\n    {expression}\n"))
    assert scan.sites, f"the scanner did not see {expression}"
    assert [how for _, _, how in scan.sites] == [""], (
        f"the scanner saw {expression} but believes it is already covered: {scan.sites}"
    )


def test_the_scanner_still_recognises_coverage_on_an_argument_taking_write() -> None:
    """The other half of the mutation: covered must read as covered.

    A scanner that reported every argument-taking write as uncovered would fail
    loudly and get "fixed" by deleting the assertion. Same call, wrapped.
    """
    source = f"def command(store, path):\n    with {REPORTER}():\n        store.delete_file(path)\n"
    scan = _WriteCallScan()
    scan.visit(ast.parse(source))
    assert [how for _, _, how in scan.sites] == ["reporter"], scan.sites


@pytest.mark.parametrize(
    "source",
    [
        "def command(store, path):\n    remove = store.delete_file\n    remove(path)\n",
        'def command(store, path):\n    getattr(store, "delete_file")(path)\n',
        (
            "def command(store, path):\n"
            f"    with {REPORTER}():\n"
            "        def remove():\n"
            "            store.delete_file(path)\n"
            "    remove()\n"
        ),
    ],
    ids=["aliased-attribute", "getattr-literal", "deferred-nested-def"],
)
def test_an_indirect_or_deferred_write_is_never_reported_as_covered(source: str) -> None:
    """Codex's round-3 probes: the lexical rule must fail CLOSED, not silently.

    Each of these reaches a guarded write by a route the convention cannot
    follow. The aliased attribute and the literal `getattr` are calls this scan
    never sees in call position; the nested `def` is defined inside the reporter
    but RUNS AFTER the `with` block has exited, so the coverage its position
    suggests is not real. Reporting any of them as covered would be worse than
    not seeing them, because the enumeration's whole claim is about the ones it
    does see.
    """
    scan = _WriteCallScan()
    scan.visit(ast.parse(source))
    assert scan.sites, "the scanner saw no reference at all, so it cannot fail closed"
    assert any(not how for _, _, how in scan.sites), (
        f"an indirect or deferred write was reported as covered: {scan.sites}"
    )


def test_the_scanner_ignores_a_builtin_update_that_takes_arguments() -> None:
    """`seen.update(other)` is a set, not the indexer — the one real collision.

    This is why `_ZERO_ARG_WRITES` is a subset rather than the whole set: without
    it, every `dict`/`set` update in a CLI would be reported as an unguarded
    write and the enumeration would be unusable.
    """
    scan = _WriteCallScan()
    scan.visit(ast.parse("def command(seen, other):\n    seen.update(other)\n"))
    assert not scan.sites, f"a set/dict update was mistaken for an indexer write: {scan.sites}"


def test_a_variadic_signature_is_not_mistaken_for_a_zero_argument_write(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """Codex's round-3 arity probe, ported against a COPY of the real source.

    `_ZERO_ARG_WRITES` is what lets the scanner drop `seen.update(other)`. If
    `Indexer.update` ever grew `*options`, calls passing one would be real and
    would start being dropped — so a variadic signature must break the derivation
    loudly rather than read as zero-arity.
    """
    import test_cli_refusals as checks

    real = _source_dir()
    for name in ("store.py", "indexer.py"):
        text = (real / name).read_text(encoding="utf-8")
        if name == "indexer.py":
            assert "def update(self)" in text, "the probe's anchor moved; update this test"
            text = text.replace("def update(self)", "def update(self, *options)")
        (tmp_path / name).write_text(text, encoding="utf-8")
    monkeypatch.setattr(checks, "_source_dir", lambda: tmp_path)

    with pytest.raises(AssertionError, match="zero-parameter"):
        checks.test_the_zero_argument_writes_really_take_no_arguments()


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

    THE INSERTION PATH, and it has to be made to be (Codex re-review,
    2026-12-07). `note.md` originally had no frontmatter, so `parse_file` raised
    `ValidationError` before any write and, with the file not previously indexed,
    `update` skipped it without touching the store (`indexer.py:400-409`). The
    refusal then came from the deletion loop below it (`:415`) removing the
    seeded `old.md` — making this a duplicate of the delete-path test that
    follows, while claiming to cover the insertion. Valid frontmatter makes
    `_index_one` reach `replace_file_and_chunks`, and the spy below asserts the
    refusal arrives from there and NOT from a deletion.
    """
    import numpy as np

    from rekol.cli_index import main as index_main
    from rekol.embeddings import get_embedder
    from rekol.store import IndexStore

    home = tmp_path / "home"
    (home / "topics").mkdir(parents=True)
    (home / "rekol.config.yaml").write_text("embedding_model: test-hashing\n")
    # Valid frontmatter, or `update` skips the file and the refusal comes from
    # the deletion loop instead — see the docstring.
    (home / "topics" / "note.md").write_text(
        "---\n"
        "name: note\n"
        "description: a file the insertion path must actually try to index\n"
        "type: topic\n"
        "---\n"
        "\nsomething to index\n"
    )
    index_dir = tmp_path / "cache"
    monkeypatch.setenv("REKOL_HOME", str(home))
    monkeypatch.setenv("REKOL_INDEX_DIR", str(index_dir))
    monkeypatch.setenv("REKOL_ARCHIVE_DIR", str(tmp_path / "archive"))
    for var in ("MEMORY_HOME", "REKOL_TOOLS_HOME"):
        monkeypatch.delenv(var, raising=False)

    # SEAL THE PROBE before it runs: every path this command touches must be
    # inside tmp_path. NOT the last line of defence — conftest's autouse
    # `_isolate_index_cache` already points XDG_CACHE_HOME and the archive at
    # throwaway dirs for every test in this suite, so a pytest-run probe does not
    # reach the real `~/.cache` even with REKOL_INDEX_DIR unset. These asserts
    # make the intent local and fail loudly if that fixture ever stops covering
    # this path; the escape they describe is one a HAND-RUN shell probe can make,
    # which is where it actually happened (2026-11-07, into the real archive).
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

    # Which guarded write refused is the whole point of this test, and the exit
    # code cannot tell us: record the attempts and delegate.
    attempts: list[str] = []
    original_replace = IndexStore.replace_file_and_chunks
    original_delete = IndexStore.delete_file

    def spy_replace(self: IndexStore, *args: object, **kwargs: object) -> None:
        attempts.append("replace")
        return original_replace(self, *args, **kwargs)  # type: ignore[arg-type]

    def spy_delete(self: IndexStore, *args: object, **kwargs: object) -> None:
        attempts.append("delete")
        return original_delete(self, *args, **kwargs)  # type: ignore[arg-type]

    monkeypatch.setattr(IndexStore, "replace_file_and_chunks", spy_replace)
    monkeypatch.setattr(IndexStore, "delete_file", spy_delete)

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
    assert attempts == ["replace"], (
        "the refusal did not come from the INSERTION path. Attempts recorded: "
        f"{attempts}. A leading 'delete' means `note.md` was skipped (frontmatter?) "
        "and the deletion loop refused instead, which the test below already covers; "
        "an empty list means no guarded write was reached at all."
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
    REKOL_INDEX_DIR unset `resolve_index_dir` falls back to
    `${XDG_CACHE_HOME:-~/.cache}/rekol/<hash>`. Inside this suite that still
    lands in a tmp dir, because conftest's autouse `_isolate_index_cache`
    redirects XDG_CACHE_HOME — so the November probes did NOT escape into the
    real cache, and this pinning is belt-and-braces rather than the thing that
    prevented it. It earns its place by making the test readable on its own and
    by failing if that fixture's coverage ever narrows.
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
