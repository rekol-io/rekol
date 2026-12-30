"""The read-first block: finding it, offering it, and judging where it sits (#274)."""

from __future__ import annotations

from pathlib import Path

import pytest
from click.testing import CliRunner

from rekol.cli_doctor import (
    _BOOTSTRAP_LINE_FIXED_BYTES,
    Status,
    _check_read_first_block,
)
from rekol.cli_read_first import main as read_first_command
from rekol.read_first import (
    CLOSE_MARKER,
    OPEN_MARKER,
    READ_FIRST_BLOCK,
    MalformedReadFirstBlockError,
    locate_read_first_block,
    with_read_first_block,
)
from rekol.session_index import HARNESS_PREVIEW_BYTES, resolve_index_path

REPO_ROOT = Path(__file__).resolve().parents[1]
SCAFFOLD_INDEX = REPO_ROOT / "src" / "rekol" / "template" / "REKOL.md"

EXISTING_INDEX = (
    "# Memory Index\n\n## Before any activity\n\n- **Before a deploy** — check the freeze\n"
)


@pytest.fixture
def memory_home(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> Path:
    """A sealed memory home: every rekol path resolves inside ``tmp_path``."""
    home = tmp_path / "memory"
    home.mkdir()
    monkeypatch.setenv("REKOL_HOME", str(home))
    monkeypatch.delenv("MEMORY_HOME", raising=False)
    monkeypatch.setenv("REKOL_INDEX_DIR", str(tmp_path / "index"))
    monkeypatch.setenv("REKOL_ARCHIVE_DIR", str(tmp_path / "archive"))
    return home


# --- the block text ------------------------------------------------------------


def test_block_is_short_enough_to_sit_inside_the_preview() -> None:
    assert len(READ_FIRST_BLOCK.encode("utf-8")) < HARNESS_PREVIEW_BYTES // 2


def test_block_carries_the_two_instructions_that_must_survive() -> None:
    assert "Read this whole file" in READ_FIRST_BLOCK
    assert "after every compaction" in READ_FIRST_BLOCK
    assert "rekol search" in READ_FIRST_BLOCK


def test_block_holds_no_example_rule_of_the_users() -> None:
    # A placeholder written as a rule would be read as a rule. The slot for the
    # user's own rules must be a comment.
    numbered_rules = [line for line in READ_FIRST_BLOCK.splitlines() if line.startswith("> 2.")]
    assert numbered_rules == []


# --- locating ------------------------------------------------------------------


def test_no_markers_means_no_block() -> None:
    assert locate_read_first_block(EXISTING_INDEX) is None


def test_block_offsets_are_bytes_not_characters() -> None:
    index_text = "# Índice — memória\n\n" + READ_FIRST_BLOCK + "rest\n"
    block = locate_read_first_block(index_text)
    assert block is not None
    prefix_bytes = len("# Índice — memória\n\n".encode())
    assert block.start_byte == prefix_bytes
    assert block.end_byte == prefix_bytes + len(READ_FIRST_BLOCK.rstrip("\n").encode("utf-8"))


@pytest.mark.parametrize(
    "damaged_text",
    [
        f"# Index\n\n{OPEN_MARKER}\n> rule\n",
        f"# Index\n\n> rule\n{CLOSE_MARKER}\n",
        f"# Index\n\n{CLOSE_MARKER}\n> rule\n{OPEN_MARKER}\n",
    ],
)
def test_one_marker_without_its_partner_is_refused(damaged_text: str) -> None:
    with pytest.raises(MalformedReadFirstBlockError):
        locate_read_first_block(damaged_text)


# --- inserting -----------------------------------------------------------------


def test_block_goes_under_the_title_and_keeps_every_original_line() -> None:
    proposed_text = with_read_first_block(EXISTING_INDEX)
    proposed_lines = proposed_text.splitlines()
    assert proposed_lines[0] == "# Memory Index"
    assert proposed_lines[2] == OPEN_MARKER
    without_block = proposed_text.replace(READ_FIRST_BLOCK + "\n", "")
    assert without_block == EXISTING_INDEX


def test_block_goes_first_when_the_index_has_no_title() -> None:
    untitled_index = "- **Before a deploy** — check the freeze\n"
    proposed_text = with_read_first_block(untitled_index)
    assert proposed_text.startswith(OPEN_MARKER)
    assert proposed_text.endswith(untitled_index)


def test_empty_index_becomes_just_the_block() -> None:
    assert with_read_first_block("") == READ_FIRST_BLOCK


def test_title_without_a_trailing_newline_is_not_glued_to_the_block() -> None:
    proposed_text = with_read_first_block("# Memory Index")
    assert proposed_text.startswith("# Memory Index\n\n" + OPEN_MARKER)


def test_inserting_twice_changes_nothing_the_second_time() -> None:
    once = with_read_first_block(EXISTING_INDEX)
    assert with_read_first_block(once) == once


def test_inserted_block_lands_inside_the_preview() -> None:
    block = locate_read_first_block(with_read_first_block(EXISTING_INDEX))
    assert block is not None
    assert block.end_byte + _BOOTSTRAP_LINE_FIXED_BYTES + 200 < HARNESS_PREVIEW_BYTES


# --- the scaffold --------------------------------------------------------------


def test_scaffold_index_opens_with_the_block() -> None:
    scaffold_text = SCAFFOLD_INDEX.read_text(encoding="utf-8")
    block = locate_read_first_block(scaffold_text)
    assert block is not None
    assert scaffold_text[block.start_byte :].startswith(READ_FIRST_BLOCK)
    assert block.end_byte + _BOOTSTRAP_LINE_FIXED_BYTES + 200 < HARNESS_PREVIEW_BYTES


def test_scaffold_index_states_the_ordering_rule() -> None:
    scaffold_text = SCAFFOLD_INDEX.read_text(encoding="utf-8")
    assert "must never be missed at the top" in scaffold_text


# --- the command ---------------------------------------------------------------


def test_command_shows_the_diff_and_writes_nothing_on_no(memory_home: Path) -> None:
    index_path = memory_home / "REKOL.md"
    index_path.write_text(EXISTING_INDEX, encoding="utf-8")

    result = CliRunner().invoke(read_first_command, [], input="n\n")

    assert result.exit_code == 0
    assert f"+{OPEN_MARKER}" in result.output
    assert "Nothing was changed." in result.output
    assert index_path.read_text(encoding="utf-8") == EXISTING_INDEX
    assert sorted(path.name for path in memory_home.iterdir()) == ["REKOL.md"]


def test_command_default_answer_is_no(memory_home: Path) -> None:
    index_path = memory_home / "REKOL.md"
    index_path.write_text(EXISTING_INDEX, encoding="utf-8")

    result = CliRunner().invoke(read_first_command, [], input="\n")

    assert result.exit_code == 0
    assert index_path.read_text(encoding="utf-8") == EXISTING_INDEX


def test_command_writes_on_yes_and_keeps_the_original_beside_it(memory_home: Path) -> None:
    index_path = memory_home / "REKOL.md"
    index_path.write_text(EXISTING_INDEX, encoding="utf-8")

    result = CliRunner().invoke(read_first_command, [], input="y\n")

    assert result.exit_code == 0, result.output
    assert index_path.read_text(encoding="utf-8") == with_read_first_block(EXISTING_INDEX)
    backups = [path for path in memory_home.iterdir() if path.name != "REKOL.md"]
    assert len(backups) == 1
    assert backups[0].name.startswith("REKOL.md.bak-read-first-")
    assert not backups[0].name.endswith(".md")
    assert backups[0].read_text(encoding="utf-8") == EXISTING_INDEX


def test_command_yes_flag_writes_without_a_prompt(memory_home: Path) -> None:
    index_path = memory_home / "MEMORY.md"
    index_path.write_text(EXISTING_INDEX, encoding="utf-8")

    result = CliRunner().invoke(read_first_command, ["--yes"])

    assert result.exit_code == 0, result.output
    assert f"+{OPEN_MARKER}" in result.output
    assert locate_read_first_block(index_path.read_text(encoding="utf-8")) is not None


def test_command_is_a_no_op_when_the_block_is_already_there(memory_home: Path) -> None:
    index_path = memory_home / "REKOL.md"
    already_has_block = with_read_first_block(EXISTING_INDEX)
    index_path.write_text(already_has_block, encoding="utf-8")

    result = CliRunner().invoke(read_first_command, ["--yes"])

    assert result.exit_code == 0
    assert "already has a read-first block" in result.output
    assert index_path.read_text(encoding="utf-8") == already_has_block
    assert sorted(path.name for path in memory_home.iterdir()) == ["REKOL.md"]


def test_command_check_reports_without_writing(memory_home: Path) -> None:
    index_path = memory_home / "REKOL.md"
    index_path.write_text(EXISTING_INDEX, encoding="utf-8")

    missing = CliRunner().invoke(read_first_command, ["--check"])
    assert missing.exit_code == 1
    assert index_path.read_text(encoding="utf-8") == EXISTING_INDEX

    index_path.write_text(with_read_first_block(EXISTING_INDEX), encoding="utf-8")
    present = CliRunner().invoke(read_first_command, ["--check"])
    assert present.exit_code == 0


def test_command_refuses_a_damaged_block_and_leaves_the_file(memory_home: Path) -> None:
    index_path = memory_home / "REKOL.md"
    damaged_text = f"# Index\n\n{OPEN_MARKER}\n> rule\n"
    index_path.write_text(damaged_text, encoding="utf-8")

    result = CliRunner().invoke(read_first_command, ["--yes"])

    assert result.exit_code == 1
    assert "damaged read-first block" in result.output
    assert index_path.read_text(encoding="utf-8") == damaged_text


def test_command_fails_plainly_without_an_index(memory_home: Path) -> None:
    result = CliRunner().invoke(read_first_command, ["--yes"])
    assert result.exit_code == 1
    assert "rekol init" in result.output
    assert list(memory_home.iterdir()) == []


def test_command_edits_the_file_the_hook_loads(memory_home: Path) -> None:
    (memory_home / "REKOL.md").write_text(EXISTING_INDEX, encoding="utf-8")
    (memory_home / "MEMORY.md").write_text("# Old index\n", encoding="utf-8")

    result = CliRunner().invoke(read_first_command, ["--yes"])

    assert result.exit_code == 0, result.output
    assert resolve_index_path(memory_home) == memory_home / "REKOL.md"
    assert (memory_home / "MEMORY.md").read_text(encoding="utf-8") == "# Old index\n"


# --- doctor --------------------------------------------------------------------


def test_doctor_is_silent_without_an_index(tmp_path: Path) -> None:
    assert _check_read_first_block(tmp_path) == []


def test_doctor_names_the_command_when_the_block_is_missing(tmp_path: Path) -> None:
    (tmp_path / "REKOL.md").write_text(EXISTING_INDEX, encoding="utf-8")
    (finding,) = _check_read_first_block(tmp_path)
    assert finding.status is Status.INFO
    assert "rekol read-first" in finding.detail


def test_doctor_is_ok_when_the_block_is_at_the_top(tmp_path: Path) -> None:
    (tmp_path / "REKOL.md").write_text(with_read_first_block(EXISTING_INDEX), encoding="utf-8")
    (finding,) = _check_read_first_block(tmp_path)
    assert finding.status is Status.OK


def test_doctor_says_so_when_the_block_sits_past_the_preview(tmp_path: Path) -> None:
    padding = "- a rule that pushes the block down the file\n" * 60
    (tmp_path / "REKOL.md").write_text(
        "# Memory Index\n\n" + padding + READ_FIRST_BLOCK, encoding="utf-8"
    )
    (finding,) = _check_read_first_block(tmp_path)
    assert finding.status is Status.INFO
    assert "past the" in finding.detail
    assert "Move it to the top" in finding.detail


def test_doctor_reports_a_damaged_block_without_failing(tmp_path: Path) -> None:
    (tmp_path / "REKOL.md").write_text(f"# Index\n\n{OPEN_MARKER}\n", encoding="utf-8")
    (finding,) = _check_read_first_block(tmp_path)
    assert finding.status is Status.INFO
    assert "damaged" in finding.detail


def test_doctor_never_fails_the_report_over_the_block(tmp_path: Path) -> None:
    for index_text in (EXISTING_INDEX, f"# Index\n\n{OPEN_MARKER}\n"):
        (tmp_path / "REKOL.md").write_text(index_text, encoding="utf-8")
        assert all(
            finding.status is not Status.PROBLEM for finding in _check_read_first_block(tmp_path)
        )


# --- the installer only names the command --------------------------------------


def test_installer_marker_matches_the_one_the_code_looks_for() -> None:
    # install.sh greps for the marker as a literal; if the two drift apart the
    # installer would offer the block to every index that already has it.
    install_script = (REPO_ROOT / "install.sh").read_text(encoding="utf-8")
    assert f"grep -qF '{OPEN_MARKER}'" in install_script
    assert "rekol read-first" in install_script


def test_bootstrap_line_bound_holds_for_the_shipped_hook() -> None:
    import json

    snippet = json.loads((REPO_ROOT / "hooks" / "sessionstart-snippet.json").read_text())
    loader_commands = [
        hook["command"]
        for entry in snippet["hooks"]["SessionStart"]
        for hook in entry["hooks"]
        if "REKOL.md" in hook["command"]
    ]
    assert len(loader_commands) == 1
    echo_line = loader_commands[0].split("echo ", 1)[1].split(";", 1)[0]
    fixed_wording = echo_line.replace("$IDX", "")
    assert len(fixed_wording.encode("utf-8")) < _BOOTSTRAP_LINE_FIXED_BYTES


def test_command_is_registered_on_the_top_level_cli() -> None:
    from rekol.cli import main as rekol_cli

    result = CliRunner().invoke(rekol_cli, ["read-first", "--help"])
    assert result.exit_code == 0, result.output
    assert "read-first block" in result.output
