"""`rekol read-first`: offer the read-first block to an existing index (#274).

The index is the user's own file, so this command only ever proposes. It prints
the exact change as a diff and writes on an explicit yes, after copying the
original beside it.
"""

from __future__ import annotations

import datetime as _dt
import difflib
import shutil
import sys
from pathlib import Path

import click

from rekol.atomic_write import AtomicWriteError, write_text_atomically
from rekol.config import load_config
from rekol.read_first import (
    MalformedReadFirstBlockError,
    locate_read_first_block,
    split_lines_keeping_endings,
    with_read_first_block,
)
from rekol.session_index import resolve_index_path


def _backup_path_for(index_path: Path) -> Path:
    """A timestamped sibling of ``index_path`` that is not itself a memory file.

    The name does not end in ``.md``, so the indexer never picks the copy up as a
    second index.
    """
    timestamp = _dt.datetime.now().strftime("%Y%m%d-%H%M%S")
    return index_path.with_name(f"{index_path.name}.bak-read-first-{timestamp}")


def _read_without_newline_translation(index_path: Path) -> str:
    """The file's text with its line endings as they are on disk.

    ``newline=""`` is the point: without it a CRLF index reads as LF, the diff
    shows nothing wrong, and the write changes every line of the user's file.
    """
    with index_path.open(encoding="utf-8", newline="") as index_file:
        return index_file.read()


@click.command(name="read-first")
@click.option(
    "--yes",
    is_flag=True,
    help="Write the block without asking. The diff is still printed.",
)
@click.option(
    "--check",
    is_flag=True,
    help="Only report whether the index has the block: exit 0 if it does, 1 if not.",
)
def main(yes: bool, check: bool) -> None:
    """Add the read-first block to the top of your always-on index.

    The block holds the few rules that must reach the model even when the rest of
    the index is cut off. Nothing already in the file is changed. You are shown
    the diff first, and nothing is written unless you say yes.
    """
    cfg = load_config()
    index_path = resolve_index_path(cfg.memory_home)
    if index_path is None:
        click.echo(
            f"No REKOL.md or MEMORY.md in {cfg.memory_home}. Run `rekol init` to create one.",
            err=True,
        )
        sys.exit(1)

    try:
        original_text = _read_without_newline_translation(index_path)
        existing_block = locate_read_first_block(original_text)
    except (OSError, UnicodeDecodeError) as error:
        click.echo(f"{index_path} could not be read: {error}", err=True)
        sys.exit(1)
    except MalformedReadFirstBlockError as error:
        click.echo(
            f"{index_path} has a damaged read-first block ({error}). "
            "Fix or remove the markers by hand, then run this again. Nothing was changed.",
            err=True,
        )
        sys.exit(1)

    if existing_block is not None:
        click.echo(f"{index_path} already has a read-first block. Nothing to do.")
        sys.exit(0)
    if check:
        click.echo(f"{index_path} has no read-first block. Run `rekol read-first` to add one.")
        sys.exit(1)

    proposed_text = with_read_first_block(original_text)
    diff_lines = difflib.unified_diff(
        split_lines_keeping_endings(original_text),
        split_lines_keeping_endings(proposed_text),
        fromfile=f"{index_path.name} (now)",
        tofile=f"{index_path.name} (with the read-first block)",
    )
    click.echo("".join(diff_lines), nl=False)
    click.echo("")

    if not yes and not click.confirm(f"Write this change to {index_path}?", default=False):
        click.echo("Nothing was changed.")
        sys.exit(0)

    # The prompt can sit open for any length of time, and a memory home is often
    # synced or shared with other sessions. Writing the proposal computed BEFORE
    # the prompt would silently undo whatever was added to the file meanwhile,
    # and no such removal was in the diff the user approved (Codex, #276).
    try:
        text_after_prompt = _read_without_newline_translation(index_path)
    except (OSError, UnicodeDecodeError) as error:
        click.echo(f"{index_path} could not be re-read: {error}. Nothing was changed.", err=True)
        sys.exit(1)
    if text_after_prompt != original_text:
        click.echo(
            f"{index_path} changed while this was waiting, so the diff above no longer "
            "matches it. Nothing was changed. Run `rekol read-first` again.",
            err=True,
        )
        sys.exit(1)

    backup_path = _backup_path_for(index_path)
    try:
        shutil.copy2(index_path, backup_path)
        write_text_atomically(index_path, proposed_text)
    except (OSError, AtomicWriteError) as error:
        click.echo(f"Could not write {index_path}: {error}. Nothing was changed.", err=True)
        sys.exit(1)
    click.echo(
        f"Added the read-first block to {index_path}. The original is at {backup_path}. "
        "Add your own must-never-miss rules to the block, one per line."
    )
