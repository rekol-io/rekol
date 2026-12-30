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

    Raises :class:`MalformedReadFirstBlockError` unless the markers are exactly
    one opening followed by one closing.
    """
    open_count = index_text.count(OPEN_MARKER)
    close_count = index_text.count(CLOSE_MARKER)
    if open_count == 0 and close_count == 0:
        return None
    open_offset = index_text.find(OPEN_MARKER)
    close_offset = index_text.find(CLOSE_MARKER)
    # Exactly one of each, in order. Taking the first pair and ignoring a second
    # opening marker reported a half-written second block as healthy (Codex, #276).
    if open_count != 1 or close_count != 1 or close_offset < open_offset:
        raise MalformedReadFirstBlockError(
            f"expected one {OPEN_MARKER} followed by one {CLOSE_MARKER}, found "
            f"{open_count} opening and {close_count} closing"
            + (", closing first" if 0 <= close_offset < open_offset else "")
        )
    end_offset = close_offset + len(CLOSE_MARKER)
    return ReadFirstBlock(
        start_byte=len(index_text[:open_offset].encode("utf-8")),
        end_byte=len(index_text[:end_offset].encode("utf-8")),
    )


def split_lines_keeping_endings(text: str) -> list[str]:
    """Split ``text`` after each line feed only, keeping the line endings.

    ``str.splitlines`` also breaks on form feed, U+2028 and other separators that
    sit inside what the user sees as one line. Joining the result always gives
    back ``text`` exactly, CRLF endings included.
    """
    pieces = text.split("\n")
    lines = [piece + "\n" for piece in pieces[:-1]]
    if pieces[-1]:
        lines.append(pieces[-1])
    return lines


def _front_matter_line_count(lines: list[str]) -> int:
    """How many leading lines are YAML front matter, counting both fences; else 0.

    Front matter must stay the first thing in the file or the tools that read it
    (note apps, static site builders) stop recognising it. An opening fence that
    is never closed is not front matter, just a rule line.
    """
    if not lines or lines[0].rstrip("\r\n") != "---":
        return 0
    for line_number, line in enumerate(lines[1:], start=1):
        if line.rstrip("\r\n") in ("---", "..."):
            return line_number + 1
    return 0


def with_read_first_block(index_text: str) -> str:
    """Return ``index_text`` with the read-first block added near the top.

    The block goes below YAML front matter and a leading ``# title`` line when
    the file has them, and at the very top otherwise. This only ever ADDS lines:
    every original line keeps its bytes, its line ending and its order, and the
    block is written with the file's own line ending. (The one exception is a
    title that is the file's last line and has no newline: it gains one, since
    nothing can follow it otherwise.) A text that already has the block is
    returned as it is, which makes the operation safe to repeat.

    ``index_text`` must have been read without newline translation, or a CRLF
    file would be judged, and then rewritten, as LF.
    """
    if locate_read_first_block(index_text) is not None:
        return index_text

    line_ending = "\r\n" if "\r\n" in index_text else "\n"
    block = READ_FIRST_BLOCK.replace("\n", line_ending)
    lines = split_lines_keeping_endings(index_text)

    insert_at = _front_matter_line_count(lines)
    title_candidate = insert_at
    if insert_at > 0:
        # Blank lines between the front matter and the title are common.
        while title_candidate < len(lines) and lines[title_candidate].strip() == "":
            title_candidate += 1
    if title_candidate < len(lines) and lines[title_candidate].startswith("# "):
        insert_at = title_candidate + 1

    lines_before = "".join(lines[:insert_at])
    lines_after = lines[insert_at:]
    if lines_before and not lines_before.endswith("\n"):
        lines_before += line_ending
    blank_before_block = line_ending if lines_before else ""
    next_line_is_blank = bool(lines_after) and lines_after[0].strip() == ""
    blank_after_block = line_ending if lines_after and not next_line_is_blank else ""
    return f"{lines_before}{blank_before_block}{block}{blank_after_block}{''.join(lines_after)}"
