"""The marked read-first block at the top of the always-on index (#274).

The index is user data, and it is delivered to the model from its first byte.
Whatever cuts it short (a harness cap, a compaction, a model that stops reading)
takes the end first, so the few rules that must never be missed belong at the
top, in a block rekol can recognise without guessing at the user's prose.

This module finds that block, and builds the text of an index that has one. It
never writes: the caller shows the change to the user and writes only on a yes.
"""

from __future__ import annotations

from dataclasses import dataclass

OPEN_MARKER = "<!-- rekol:read-first -->"
CLOSE_MARKER = "<!-- /rekol:read-first -->"

# One block for both a new scaffold and an existing index. It carries no example
# rule of the user's: anything written in a memory body is read as truth, so the
# slot for their own rules is a comment the model does not see as a rule.
_READ_FIRST_LINES = (
    OPEN_MARKER,
    "> **Read first: this index may arrive cut off.** If the session-start output says it was "
    'truncated or "Output too large", Read this whole file before your first action, and again '
    "after every compaction. The parts you did not see still apply.",
    ">",
    "> **Always:**",
    "> 1. Before saying you do not know or do not have something, run "
    '`rekol search "<phrase>" --top 5`.',
    '<!-- Add your own must-never-miss rules above this line as "> 2. ...", one rule per line. '
    "Keep this block short: it has to survive when everything below it is lost. -->",
    ">",
    "> Scenario rules are in `when/`, facts are in `topics/`. Both are listed below.",
    CLOSE_MARKER,
)
READ_FIRST_BLOCK = "\n".join(_READ_FIRST_LINES) + "\n"


class MalformedReadFirstBlockError(Exception):
    """The index has one read-first marker without its partner.

    Raised rather than repaired: the half-block is inside the user's file, and
    only they know whether the missing marker was deleted on purpose.
    """


@dataclass(frozen=True)
class ReadFirstBlock:
    """Where the read-first block sits in an index, in bytes of its UTF-8 text."""

    start_byte: int
    end_byte: int


def locate_read_first_block(index_text: str) -> ReadFirstBlock | None:
    """Find the marked block in ``index_text``; ``None`` when it has none.

    Raises :class:`MalformedReadFirstBlockError` when only one of the two markers
    is present, or the closing marker comes first.
    """
    open_offset = index_text.find(OPEN_MARKER)
    close_offset = index_text.find(CLOSE_MARKER)
    if open_offset == -1 and close_offset == -1:
        return None
    if open_offset == -1 or close_offset == -1 or close_offset < open_offset:
        raise MalformedReadFirstBlockError(
            f"expected {OPEN_MARKER} followed by {CLOSE_MARKER}, found "
            f"{'no' if open_offset == -1 else 'an'} opening marker and "
            f"{'no' if close_offset == -1 else 'a'} closing marker"
            + (" before it" if close_offset != -1 and close_offset < open_offset else "")
        )
    end_offset = close_offset + len(CLOSE_MARKER)
    return ReadFirstBlock(
        start_byte=len(index_text[:open_offset].encode("utf-8")),
        end_byte=len(index_text[:end_offset].encode("utf-8")),
    )


def with_read_first_block(index_text: str) -> str:
    """Return ``index_text`` with the read-first block added near the top.

    The block goes directly under a leading ``# title`` line when there is one,
    so the file still opens with its own heading, and at the very top otherwise.
    Nothing already in the file is changed or reordered. A text that already has
    the block is returned as it is, which makes the operation safe to repeat.
    """
    if locate_read_first_block(index_text) is not None:
        return index_text

    lines = index_text.splitlines(keepends=True)
    if lines and lines[0].startswith("# "):
        title_line = lines[0] if lines[0].endswith("\n") else lines[0] + "\n"
        remaining_lines = lines[1:]
        # Reuse the blank line under the title instead of stacking a second one.
        if remaining_lines and remaining_lines[0].strip() == "":
            remaining_lines = remaining_lines[1:]
        remainder = "".join(remaining_lines)
        separator = "\n" if remainder else ""
        return f"{title_line}\n{READ_FIRST_BLOCK}{separator}{remainder}"

    separator = "\n" if index_text else ""
    return f"{READ_FIRST_BLOCK}{separator}{index_text}"
