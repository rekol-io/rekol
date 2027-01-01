"""#274: the always-on index is cut by rekol, visibly, instead of by the harness, silently."""

from __future__ import annotations

import json
import shutil
import subprocess
import sys
from pathlib import Path

import pytest
from click.testing import CliRunner

from rekol.cli_doctor import Status, _check_session_start_budget
from rekol.cli_hooks import emit_index
from rekol.session_index import (
    BOOTSTRAP_LINE_FIXED_BYTES,
    BOOTSTRAP_LINE_PREFIX,
    BOOTSTRAP_LINE_SUFFIX,
    BUDGET_ENV_VAR,
    CONFIDENCE_FOOTER_MAX_BYTES,
    HOOK_OUTPUT_CAP_BYTES,
    SESSION_INDEX_BUDGET_BYTES,
    TRUNCATION_NOTICES_FIXED_BYTES,
    SessionIndexRender,
    bootstrap_line_bytes,
    effective_budget_bytes,
    render_session_index,
    resolve_budget_bytes,
)

REPO_ROOT = Path(__file__).resolve().parents[1]
SNIPPET = REPO_ROOT / "hooks" / "sessionstart-snippet.json"
SCAFFOLD_INDEX = REPO_ROOT / "src" / "rekol" / "template" / "REKOL.md"


def _write_index(directory: Path, line_count: int, name: str = "REKOL.md") -> Path:
    """An index of ``line_count`` distinct 40-byte lines, so offsets are predictable."""
    index_path = directory / name
    lines = [
        f"- rule {line_number:04d} ".ljust(39, "x") + "\n" for line_number in range(line_count)
    ]
    assert all(len(line.encode("utf-8")) == 40 for line in lines)
    index_path.write_text("".join(lines), encoding="utf-8")
    return index_path


# ---- renderer -------------------------------------------------------------


def test_index_within_budget_is_emitted_unchanged(tmp_path: Path) -> None:
    index_path = _write_index(tmp_path, line_count=10)
    render = render_session_index(index_path, budget_bytes=400)
    assert not render.is_truncated
    assert render.text() == index_path.read_text(encoding="utf-8")
    assert render.first_dropped_line is None


def test_index_over_budget_is_cut_at_a_line_boundary_and_says_so(tmp_path: Path) -> None:
    index_path = _write_index(tmp_path, line_count=10)
    # 130 bytes holds three whole 40-byte lines; the fourth must not be split.
    render = render_session_index(index_path, budget_bytes=130)

    assert render.is_truncated
    assert (render.shown_lines, render.total_lines, render.total_bytes) == (3, 10, 400)
    assert render.first_dropped_line is not None
    assert render.first_dropped_line.startswith("- rule 0003")

    output_lines = render.text().splitlines()
    assert output_lines[0].startswith("[rekol] INDEX TRUNCATED")
    assert "400 bytes" in output_lines[0] and "130-byte" in output_lines[0]
    assert str(index_path) in output_lines[0]
    assert output_lines[1:4] == index_path.read_text(encoding="utf-8").splitlines()[:3]
    assert output_lines[-1] == (
        f"[rekol] index truncated at line 3 of 10. Read {index_path} for the rest."
    )
    assert len(output_lines) == 5, "nothing but header, three index lines and footer"


def test_a_first_line_larger_than_the_budget_still_reports_truncation(tmp_path: Path) -> None:
    index_path = tmp_path / "REKOL.md"
    index_path.write_text("x" * 500 + "\nsecond\n", encoding="utf-8")
    render = render_session_index(index_path, budget_bytes=100)
    assert render.is_truncated and render.shown_lines == 0
    assert render.text().startswith("[rekol] INDEX TRUNCATED")
    # "Lines 1-0 follow" read as a bug (QA, #275); say plainly that nothing fits.
    assert "Lines 1-0" not in render.text()
    assert "None of its 2 lines fit" in render.text()
    assert render.text().endswith(f"[rekol] none of the index was shown. Read {index_path}.\n")


def test_only_real_newlines_count_as_line_breaks(tmp_path: Path) -> None:
    # str.splitlines also breaks on U+2028 and form feed, which an editor and
    # `wc -l` show inside one line: the count doubled and the cut fell mid-line.
    index_path = tmp_path / "REKOL.md"
    one_line = "- rule \u2028 continued \x0c still the same line\n"
    index_path.write_text(one_line * 40, encoding="utf-8")
    render = render_session_index(index_path, budget_bytes=len(one_line.encode("utf-8")) * 10)
    assert render.total_lines == 40
    assert render.shown_lines == 10
    assert render.body == one_line * 10


def test_crlf_lines_are_kept_whole(tmp_path: Path) -> None:
    index_path = tmp_path / "REKOL.md"
    index_path.write_bytes(b"first\r\nsecond\r\nthird")
    render = render_session_index(index_path, budget_bytes=15)
    assert render.total_lines == 3
    assert render.body == "first\r\nsecond\r\n"


def test_budget_counts_bytes_not_characters(tmp_path: Path) -> None:
    index_path = tmp_path / "REKOL.md"
    # Each line is 4 characters but 7 bytes: three 2-byte letters and a newline.
    line = "\u00e9\u00e9\u00e9\n"
    assert (len(line), len(line.encode("utf-8"))) == (4, 7)
    index_path.write_text(line * 10, encoding="utf-8")
    # 30 would hold 7 lines if characters were counted; it holds 4 lines of bytes.
    render = render_session_index(index_path, budget_bytes=30)
    assert render.shown_lines == 4


def test_invalid_utf8_does_not_cost_the_whole_index(tmp_path: Path) -> None:
    index_path = tmp_path / "REKOL.md"
    index_path.write_bytes(b"good line\n\xff\xfe broken\nlast\n")
    render = render_session_index(index_path, budget_bytes=1_000)
    assert "good line" in render.text() and "last" in render.text()


@pytest.mark.parametrize("raw_value", ["", "  ", "abc", "0", "-5"])
def test_bad_budget_override_falls_back_to_default(
    raw_value: str, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv(BUDGET_ENV_VAR, raw_value)
    assert resolve_budget_bytes() == SESSION_INDEX_BUDGET_BYTES


def test_budget_override_is_honoured(monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv(BUDGET_ENV_VAR, "1234")
    assert resolve_budget_bytes() == 1234


def test_default_budget_is_not_lowered_for_an_ordinary_path() -> None:
    ordinary_path = Path("/Users/someone/Documents/notes/memory/REKOL.md")
    assert (
        effective_budget_bytes(ordinary_path, SESSION_INDEX_BUDGET_BYTES)
        == SESSION_INDEX_BUDGET_BYTES
    )


def test_a_long_path_lowers_the_budget_instead_of_breaking_the_cap(tmp_path: Path) -> None:
    deep_home = tmp_path / ("d" * 200) / ("e" * 200)
    deep_home.mkdir(parents=True)
    index_path = _write_index(deep_home, line_count=400)
    render = render_session_index(index_path, SESSION_INDEX_BUDGET_BYTES)
    assert render.budget_bytes < SESSION_INDEX_BUDGET_BYTES
    assert render.is_truncated
    assert _whole_hook_output_bytes(render) <= HOOK_OUTPUT_CAP_BYTES


def test_an_override_above_the_cap_is_lowered(tmp_path: Path) -> None:
    index_path = _write_index(tmp_path, line_count=2000)
    render = render_session_index(index_path, budget_bytes=50_000)
    assert render.is_truncated
    assert _whole_hook_output_bytes(render) <= HOOK_OUTPUT_CAP_BYTES


def test_truncation_notices_stay_inside_their_reserve(tmp_path: Path) -> None:
    index_path = _write_index(tmp_path, line_count=99_999)
    render = render_session_index(index_path, SESSION_INDEX_BUDGET_BYTES)
    notice_bytes = len(render.text().encode("utf-8")) - len(render.body.encode("utf-8"))
    path_bytes = len(str(index_path).encode("utf-8"))
    name_bytes = len(index_path.name.encode("utf-8"))
    assert notice_bytes - 2 * path_bytes - name_bytes <= TRUNCATION_NOTICES_FIXED_BYTES


def _whole_hook_output_bytes(render: SessionIndexRender) -> int:
    """The worst-case size of everything the loader prints around ``render``."""
    return (
        BOOTSTRAP_LINE_FIXED_BYTES
        + len(str(render.index_path).encode("utf-8"))
        + len(render.text().encode("utf-8"))
        + CONFIDENCE_FOOTER_MAX_BYTES
    )


def test_scaffold_index_fits_the_budget_with_headroom() -> None:
    """A fresh install must never start out truncated."""
    scaffold_bytes = len(SCAFFOLD_INDEX.read_bytes())
    assert scaffold_bytes > 0, "scaffold index not found — this test would be vacuous"
    assert scaffold_bytes <= SESSION_INDEX_BUDGET_BYTES // 2


# ---- hook command ---------------------------------------------------------


def test_hook_command_prints_the_rendered_index(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    index_path = _write_index(tmp_path, line_count=10)
    monkeypatch.setenv(BUDGET_ENV_VAR, "130")
    result = CliRunner().invoke(emit_index, [str(index_path)])
    assert result.exit_code == 0
    assert result.output == render_session_index(index_path, 130).text()
    assert result.output.startswith("[rekol] INDEX TRUNCATED")


def test_hook_command_fails_empty_so_the_shell_fallback_can_cat(tmp_path: Path) -> None:
    """A partial print followed by a failure would make `|| cat` print the index twice."""
    result = CliRunner().invoke(emit_index, [str(tmp_path / "missing.md")])
    assert result.exit_code != 0
    assert result.output == ""


# ---- the installed SessionStart command, end to end -----------------------


def _loader_command() -> str:
    data = json.loads(SNIPPET.read_text(encoding="utf-8"))
    commands = [
        handler["command"]
        for block in data["hooks"]["SessionStart"]
        for handler in block["hooks"]
        if "REKOL.md" in handler["command"]
    ]
    assert len(commands) == 1, f"expected one memory-loader command, got {len(commands)}"
    return commands[0]


def _rekol_executable() -> Path:
    candidate = Path(sys.executable).parent / "rekol"
    if candidate.exists():
        return candidate
    found = shutil.which("rekol")
    if found is None:
        pytest.skip("no rekol console script available to render @REKOL@ against")
    return Path(found)


def _run_loader(home: Path, rekol_path: str, budget: str | None = None) -> str:
    environment = {"REKOL_HOME": str(home), "PATH": "/usr/bin:/bin"}
    if budget is not None:
        environment[BUDGET_ENV_VAR] = budget
    result = subprocess.run(
        ["bash", "-c", _loader_command().replace("@REKOL@", rekol_path)],
        env=environment,
        capture_output=True,
        text=True,
        check=False,
    )
    assert result.returncode == 0, result.stderr
    return result.stdout


def test_loader_keeps_the_markers_the_installer_upgrades_by() -> None:
    """install.sh finds the loader by these two substrings and rewrites it in place."""
    command = _loader_command()
    assert "REKOL.md" in command and "REKOL_HOME:-" in command


def test_loader_first_line_is_the_bootstrap_line(tmp_path: Path) -> None:
    index_path = _write_index(tmp_path, line_count=3)
    first_line = _run_loader(tmp_path, str(_rekol_executable())).splitlines()[0]
    assert first_line.startswith(f"[rekol] memory index: {index_path} ")
    assert "If this output is cut off, Read that file in full now" in first_line
    assert "after every compaction" in first_line
    assert "run rekol search" in first_line
    # The path appears once, so the line's own cost is fixed however deep the home is.
    assert first_line.count(str(index_path)) == 1
    fixed_bytes = len(first_line.encode("utf-8")) - len(str(index_path).encode("utf-8"))
    assert fixed_bytes < 300, "the bootstrap line must fit any preview"


def test_loader_under_budget_prints_the_index_once_and_whole(tmp_path: Path) -> None:
    index_path = _write_index(tmp_path, line_count=3)
    output = _run_loader(tmp_path, str(_rekol_executable()))
    assert output.count("- rule 0000") == 1
    assert index_path.read_text(encoding="utf-8") in output
    assert "TRUNCATED" not in output


def test_loader_over_budget_announces_truncation_right_after_the_bootstrap_line(
    tmp_path: Path,
) -> None:
    index_path = _write_index(tmp_path, line_count=10)
    output_lines = _run_loader(tmp_path, str(_rekol_executable()), budget="130").splitlines()
    assert output_lines[0].startswith("[rekol] memory index:")
    assert output_lines[1].startswith("[rekol] INDEX TRUNCATED")
    assert f"[rekol] index truncated at line 3 of 10. Read {index_path} for the rest." in (
        output_lines
    )
    assert not any(line.startswith("- rule 0003") for line in output_lines)


def test_bootstrap_wording_is_the_line_the_loader_prints(tmp_path: Path) -> None:
    # #277: doctor places the read-first block using this wording, so it has to
    # be the shipped text and not a copy that drifts.
    echo_line = _loader_command().split("echo ", 1)[1].split(";", 1)[0]
    assert echo_line == f'"{BOOTSTRAP_LINE_PREFIX}$IDX{BOOTSTRAP_LINE_SUFFIX}"'

    index_path = _write_index(tmp_path, line_count=3)
    loader_output = _run_loader(tmp_path, str(_rekol_executable())).encode("utf-8")
    first_line_bytes = loader_output.index(b"\n") + 1
    assert bootstrap_line_bytes(str(index_path)) == first_line_bytes


def test_loader_first_line_fits_its_reserve() -> None:
    echo_line = _loader_command().split("echo ", 1)[1].split(";", 1)[0]
    assert len(echo_line.replace("$IDX", "").encode("utf-8")) < BOOTSTRAP_LINE_FIXED_BYTES


def test_loader_stays_under_the_cap_with_a_huge_confidence_footer(tmp_path: Path) -> None:
    """Codex, #275: an index at the budget plus one long suspect reason was 12,090 bytes.

    Runs the shipped loader command end to end, with real always-on memories, so
    the index, both notices and the footer are all the real thing.
    """
    (tmp_path / "rekol.config.yaml").write_text("embedding_model: test-hashing\n")
    always_dir = tmp_path / "always"
    always_dir.mkdir()
    for memory_number in range(9):
        (always_dir / f"fact{memory_number}.md").write_text(
            f"---\nname: fact{memory_number}\ndescription: d\ntype: always\n"
            "suspected_at: 2026-06-01T10:00:00-07:00\n"
            f"suspect_reason: {'evidence ' * 400}\n---\n\nbody\n",
            encoding="utf-8",
        )
    index_path = tmp_path / "REKOL.md"
    index_path.write_text("- rule\n" * 3000, encoding="utf-8")

    output = _run_loader(tmp_path, str(_rekol_executable()))

    assert "rekol confidence" in output, "footer missing: this test would be vacuous"
    assert "INDEX TRUNCATED" in output
    assert len(output.encode("utf-8")) <= HOOK_OUTPUT_CAP_BYTES


def test_loader_stays_under_the_cap_when_the_home_is_written_redundantly(tmp_path: Path) -> None:
    """Codex, #275 re-review: 420 "./" parts in REKOL_HOME printed 10,387 bytes.

    The loader echoes the raw path; Path() shortens it. The budget must count
    the string that was printed.
    """
    (tmp_path / "rekol.config.yaml").write_text("embedding_model: test-hashing\n")
    always_dir = tmp_path / "always"
    always_dir.mkdir()
    for memory_number in range(7):
        (always_dir / f"fact{memory_number}.md").write_text(
            f"---\nname: fact{memory_number}\ndescription: d\ntype: always\n"
            "suspected_at: 2026-06-01T10:00:00-07:00\n"
            f"suspect_reason: {'evidence ' * 400}\n---\n\nbody\n",
            encoding="utf-8",
        )
    (tmp_path / "REKOL.md").write_text("- rule\n" * 4000, encoding="utf-8")
    redundant_home = str(tmp_path) + "/" + "./" * 420

    environment = {"REKOL_HOME": redundant_home, "PATH": "/usr/bin:/bin"}
    result = subprocess.run(
        ["bash", "-c", _loader_command().replace("@REKOL@", str(_rekol_executable()))],
        env=environment,
        capture_output=True,
        text=True,
        check=False,
    )

    assert result.returncode == 0, result.stderr
    assert "INDEX TRUNCATED" in result.stdout, "fell back to cat: this test would be vacuous"
    assert "rekol confidence" in result.stdout
    assert redundant_home in result.stdout.splitlines()[0]
    assert len(result.stdout.encode("utf-8")) <= HOOK_OUTPUT_CAP_BYTES


def test_loader_falls_back_to_cat_when_rekol_cannot_run(tmp_path: Path) -> None:
    """A broken or older rekol binary must never cost the user their index."""
    index_path = _write_index(tmp_path, line_count=10)
    output = _run_loader(tmp_path, "/nonexistent/rekol", budget="130")
    assert output.splitlines()[0].startswith("[rekol] memory index:")
    assert output.count("- rule 0000") == 1
    assert index_path.read_text(encoding="utf-8") in output


# ---- doctor ---------------------------------------------------------------


def test_doctor_is_silent_without_an_index(tmp_path: Path) -> None:
    assert _check_session_start_budget(tmp_path) == []


def test_doctor_reports_ok_within_budget(tmp_path: Path) -> None:
    _write_index(tmp_path, line_count=3)
    (finding,) = _check_session_start_budget(tmp_path)
    assert finding.status is Status.OK
    assert "120 bytes" in finding.detail


def test_doctor_fails_over_budget_naming_size_and_first_dropped_line(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _write_index(tmp_path, line_count=10)
    monkeypatch.setenv(BUDGET_ENV_VAR, "130")
    (finding,) = _check_session_start_budget(tmp_path)
    assert finding.status is Status.PROBLEM
    assert "400 bytes" in finding.detail and "130-byte" in finding.detail
    assert "lines 1-3 of 10" in finding.detail
    assert "- rule 0003" in finding.detail
    assert finding.remedy is not None


def test_doctor_reads_the_same_file_as_the_hook(
    tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    """REKOL.md wins over MEMORY.md, as in the SessionStart command."""
    _write_index(tmp_path, line_count=10, name="MEMORY.md")
    _write_index(tmp_path, line_count=2, name="REKOL.md")
    monkeypatch.setenv(BUDGET_ENV_VAR, "130")
    (finding,) = _check_session_start_budget(tmp_path)
    assert finding.status is Status.OK and "REKOL.md" in finding.detail


def test_loader_does_not_look_like_the_session_end_indexer() -> None:
    """The installer counts and dedupes the SessionEnd indexer by `session-index`.

    The first name for this subcommand was `_hook session-index`, and the upgrade
    path then counted two indexers (test_install.bats, #236). Any name containing
    that substring would put the memory loader within reach of that dedupe.
    """
    assert "session-index" not in _loader_command()
