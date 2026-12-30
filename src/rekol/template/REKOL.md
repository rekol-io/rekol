# Memory Index (always-on)

<!-- rekol:read-first -->
> **Read first: this index may arrive cut off.** If the session-start output says it was truncated or "Output too large", Read this whole file before your first action, and again after every compaction. The parts you did not see still apply.
>
> **Always:**
> 1. Before saying you do not know or do not have something, run `rekol search "<phrase>" --top 5`.
<!-- Add your own must-never-miss rules above this line as "> 2. ...", one rule per line. Keep this block short: it has to survive when everything below it is lost. -->
>
> Scenario rules are in `when/`, facts are in `topics/`. Both are listed below.
<!-- /rekol:read-first -->

This file is re-injected into every Claude session. Pointers below are phrased as triggers — read the referenced file when the trigger matches the user's request.

Order matters: when this file is cut short, the end is lost first. Put the rules that must never be missed at the top, keep each trigger line to one rule, and put the detail in the linked file.

New here? Read the docs tour `docs/anatomy-of-good-memory.md` in the rekol repo once — it explains what each layer (`always/`/`when/`/`topics/`/`knowledge/`) is for and what makes a memory worth keeping. Each layer file in this pack also carries a short directive telling the assistant what to learn and record there.

## Before any activity

- **Before touching a repo** — [when/when-touching-repos.md](when/when-touching-repos.md)
- **Before scoping an ops task** — [when/when-touching-environments.md](when/when-touching-environments.md) (apply to all environments unless told otherwise)
- **When asked where a URL, config, or canonical value lives** — consult `topics/<noun>.md` first; run `rekol search` if unsure.

## Who I am

- [always/identity.md](always/identity.md)

## Understanding (read on demand)

- Reasoning behind durable decisions lives in `knowledge/` — e.g. [knowledge/why-we-chose-x.md](knowledge/why-we-chose-x.md). Surface it with `rekol search` when a "why did we…" question comes up.

## Protocol

- For any noun in the user's message matching a topic, read `topics/<noun>.md`.
- Fallback: `rekol search "user's phrasing" --top 5 --json`.
- When the user says "remember this" or corrects you, follow the capture protocol in the `rekol` skill (invoke `/rekol`, or `/memory` for the back-compat alias).

## Scope

Memory files may carry `scope: private` (the default) in their frontmatter.
This field is reserved for a future shared-team store; all values are accepted
but have no effect in v0.1.
