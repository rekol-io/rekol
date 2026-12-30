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

# The index shares its hook output with the bootstrap line printed before it, the
# truncation notices, and the session-confidence footer printed after it. Reserve
# 2,000 bytes for those so the whole output stays under the cap.
SESSION_INDEX_BUDGET_BYTES = 8_000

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

    def text(self) -> str:
        """The exact text to print: the body, framed by notices when truncated."""
        if not self.is_truncated:
            return self.body
        # A first line that alone exceeds the budget leaves nothing to show;
        # "Lines 1-0 follow" would read as a bug rather than as that fact.
        delivered = (
            f"Lines 1-{self.shown_lines} of {self.total_lines} follow."
            if self.shown_lines > 0
            else f"None of its {self.total_lines} lines fit, because line 1 alone is too long."
        )
        header = (
            f"[rekol] INDEX TRUNCATED: {self.index_path.name} is {self.total_bytes} bytes, "
            f"over the {self.budget_bytes}-byte session-start budget. {delivered} "
            f"Read {self.index_path} in full before acting.\n"
        )
        body = self.body if self.body.endswith("\n") or not self.body else self.body + "\n"
        footer = (
            f"[rekol] index truncated at line {self.shown_lines} of {self.total_lines}. "
            f"Read {self.index_path} for the rest.\n"
            if self.shown_lines > 0
            else f"[rekol] none of the index was shown. Read {self.index_path}.\n"
        )
        return header + body + footer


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


def render_session_index(index_path: Path, budget_bytes: int) -> SessionIndexRender:
    """Fit ``index_path`` into ``budget_bytes``, cutting only at a line boundary.

    Raises ``OSError`` when the file cannot be read; callers decide what that means
    (the hook falls back to ``cat``, doctor reports it).
    """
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
