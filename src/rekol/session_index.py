"""Render the always-on index for the SessionStart hook within a size budget (#274).

Claude Code caps the inline output of a hook. Past the cap it replaces the output
with a short preview and a path, and the rest never enters the model's context.
An index that outgrew the cap was therefore mostly not delivered, with nothing in
rekol saying so: the hook exited 0 and ``doctor`` was green.

This module is the single place that decides what part of the index is emitted,
so the hook and ``rekol doctor`` cannot disagree about whether an index fits.
"""

from __future__ import annotations

import os
from dataclasses import dataclass
from pathlib import Path

# Measured, not documented: a 10,047-byte SessionStart output was delivered whole
# and an 11.0 KB one was cut to a ~2 KB preview, so the harness limit sits near
# 10,000 per hook. Whether it counts characters or bytes is unconfirmed; a byte
# budget is the safe reading, because bytes >= characters in UTF-8.
HOOK_OUTPUT_CAP_BYTES = 10_000

# The most the index body gets by default. It is a ceiling, not a promise: the
# body shares its hook output with the parts below, and ``effective_budget_bytes``
# lowers it when those leave less room (a long memory-home path, mostly).
SESSION_INDEX_BUDGET_BYTES = 8_000

# Everything else the same hook command prints, each with an ENFORCED bound, so
# the sum is a real limit on the whole output and not an estimate (Codex, #275:
# an unbounded confidence footer took an 8,000-byte index to 12,090 bytes).
#
# The loader's own first line, without the index path it interpolates.
BOOTSTRAP_LINE_FIXED_BYTES = 300
# That first line's real wording, around the path. The budget uses the reserve
# above so a reworded line cannot push the output past the cap; doctor uses this
# exact text, because a rounded-up position told users to move a block that was
# already inside the preview (#277). A test holds it equal to the shipped loader.
BOOTSTRAP_LINE_PREFIX = "[rekol] memory index: "
BOOTSTRAP_LINE_SUFFIX = (
    " (details in when/ and topics/ beside it). If this output is cut off, Read that "
    "file in full now, and again after every compaction. Before saying you do not know "
    "something, run rekol search."
)
# Both truncation notices together, without the paths and file name in them.
TRUNCATION_NOTICES_FIXED_BYTES = 300
# The session-confidence footer; ``rekol _hook session-confidence`` clips to this.
CONFIDENCE_FOOTER_MAX_BYTES = 1_000

# What the harness shows when it cuts an output. Rules placed after this offset
# are lost first, so doctor names it when judging a read-first block.
HARNESS_PREVIEW_BYTES = 2_000

BUDGET_ENV_VAR = "REKOL_SESSION_INDEX_BUDGET"


@dataclass(frozen=True)
class SessionIndexRender:
    """What the SessionStart hook will emit for one index file."""

    index_path: Path
    total_bytes: int
    total_lines: int
    shown_lines: int
    budget_bytes: int
    body: str
    first_dropped_line: str | None

    @property
    def is_truncated(self) -> bool:
        """True when part of the index was left out to stay within the budget."""
        return self.shown_lines < self.total_lines

    def _leading_notice(self) -> str:
        """The line printed before the body when the index was cut; else empty."""
        if not self.is_truncated:
            return ""
        # A first line that alone exceeds the budget leaves nothing to show;
        # "Lines 1-0 follow" would read as a bug rather than as that fact.
        delivered = (
            f"Lines 1-{self.shown_lines} of {self.total_lines} follow."
            if self.shown_lines > 0
            else f"None of its {self.total_lines} lines fit, because line 1 alone is too long."
        )
        return (
            f"[rekol] INDEX TRUNCATED: {self.index_path.name} is {self.total_bytes} bytes, "
            f"over the {self.budget_bytes}-byte session-start budget. {delivered} "
            f"Read {self.index_path} in full before acting.\n"
        )

    def bytes_before_body(self) -> int:
        """How many bytes of ``text()`` come before the index's own first byte.

        Doctor needs it to say where in the hook output a part of the file lands:
        a truncated index is pushed down by the notice in front of it.
        """
        return len(self._leading_notice().encode("utf-8"))

    def text(self) -> str:
        """The exact text to print: the body, framed by notices when truncated."""
        if not self.is_truncated:
            return self.body
        body = self.body if self.body.endswith("\n") or not self.body else self.body + "\n"
        footer = (
            f"[rekol] index truncated at line {self.shown_lines} of {self.total_lines}. "
            f"Read {self.index_path} for the rest.\n"
            if self.shown_lines > 0
            else f"[rekol] none of the index was shown. Read {self.index_path}.\n"
        )
        return self._leading_notice() + body + footer


def resolve_index_path(memory_home: Path) -> Path | None:
    """The index file the SessionStart hook loads from ``memory_home``, if any.

    ``REKOL.md`` wins and ``MEMORY.md`` is the fallback, the same order the hook
    uses, so every caller judges the file the model is actually given.
    """
    for index_name in ("REKOL.md", "MEMORY.md"):
        candidate = memory_home / index_name
        if candidate.is_file():
            return candidate
    return None


def resolve_budget_bytes() -> int:
    """The index budget: ``REKOL_SESSION_INDEX_BUDGET`` when valid, else the default.

    An unparsable or non-positive override falls back to the default rather than
    raising: this runs inside a hook, where an error would cost the whole index.
    """
    raw_value = os.environ.get(BUDGET_ENV_VAR, "").strip()
    if not raw_value:
        return SESSION_INDEX_BUDGET_BYTES
    try:
        parsed_budget = int(raw_value)
    except ValueError:
        return SESSION_INDEX_BUDGET_BYTES
    return parsed_budget if parsed_budget > 0 else SESSION_INDEX_BUDGET_BYTES


def echoed_index_path(index_path: Path) -> str:
    """The index path as the loader's first line prints it, when that is knowable.

    The loader echoes the shell's raw ``$IDX``, built from ``REKOL_HOME`` (else
    ``MEMORY_HOME``) exactly as the user wrote it. ``Path`` drops redundant ``./``
    and repeated slashes, so the echoed string can be longer than
    ``str(index_path)``, and budgeting the shorter one let the output past the cap
    (Codex, #275). Returns whichever of the two is longer, so the reserve is never
    too small.
    """
    normalised_path = str(index_path)
    raw_home = os.environ.get("REKOL_HOME") or os.environ.get("MEMORY_HOME") or ""
    raw_path = f"{raw_home}/{index_path.name}" if raw_home else normalised_path
    return max(raw_path, normalised_path, key=lambda text: len(text.encode("utf-8")))


def bootstrap_line_bytes(echoed_path: str) -> int:
    """Bytes the loader's first line takes in the hook output, newline included."""
    bootstrap_line = f"{BOOTSTRAP_LINE_PREFIX}{echoed_path}{BOOTSTRAP_LINE_SUFFIX}\n"
    return len(bootstrap_line.encode("utf-8"))


def effective_budget_bytes(
    index_path: Path, requested_budget_bytes: int, echoed_path: str | None = None
) -> int:
    """The index body's real budget: the requested one, lowered to fit the cap.

    The whole SessionStart output has to stay under ``HOOK_OUTPUT_CAP_BYTES``, and
    the body is the only part free to shrink. The bootstrap line and both notices
    carry the index path, so a long path leaves the body less room; an override
    larger than the cap allows is lowered the same way instead of being obeyed
    into the very truncation this exists to prevent.
    """
    path_bytes = len(str(index_path).encode("utf-8"))
    echoed_path_bytes = len((echoed_path or echoed_index_path(index_path)).encode("utf-8"))
    name_bytes = len(index_path.name.encode("utf-8"))
    reserved_bytes = (
        BOOTSTRAP_LINE_FIXED_BYTES
        + max(echoed_path_bytes, path_bytes)
        + TRUNCATION_NOTICES_FIXED_BYTES
        + 2 * path_bytes
        + name_bytes
        + CONFIDENCE_FOOTER_MAX_BYTES
    )
    return max(0, min(requested_budget_bytes, HOOK_OUTPUT_CAP_BYTES - reserved_bytes))


def render_session_index(
    index_path: Path, budget_bytes: int, echoed_path: str | None = None
) -> SessionIndexRender:
    """Fit ``index_path`` into the budget, cutting only at a line boundary.

    ``budget_bytes`` is what the caller asks for; the render uses
    :func:`effective_budget_bytes`, and reports that figure, so the notice and
    doctor name the limit that was actually applied. ``echoed_path`` is the path
    string the loader printed in front, when the caller has it verbatim.

    Raises ``OSError`` when the file cannot be read; callers decide what that means
    (the hook falls back to ``cat``, doctor reports it).
    """
    budget_bytes = effective_budget_bytes(index_path, budget_bytes, echoed_path)
    raw_bytes = index_path.read_bytes()
    # Split the BYTES, not the decoded text: ``str.splitlines`` also breaks on
    # form feed, U+2028 and other separators an editor shows inside one line,
    # which made "line N of M" disagree with the file and cut mid-line (QA, #275).
    # ``errors="replace"`` so a stray invalid byte does not cost the whole index.
    lines = [
        raw_line.decode("utf-8", errors="replace")
        for raw_line in raw_bytes.splitlines(keepends=True)
    ]

    shown: list[str] = []
    used_bytes = 0
    for line in lines:
        line_bytes = len(line.encode("utf-8"))
        if used_bytes + line_bytes > budget_bytes:
            break
        shown.append(line)
        used_bytes += line_bytes

    first_dropped_line = lines[len(shown)].rstrip("\r\n") if len(shown) < len(lines) else None
    return SessionIndexRender(
        index_path=index_path,
        total_bytes=len(raw_bytes),
        total_lines=len(lines),
        shown_lines=len(shown),
        budget_bytes=budget_bytes,
        body="".join(shown),
        first_dropped_line=first_dropped_line,
    )
