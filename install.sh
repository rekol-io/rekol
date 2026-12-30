#!/usr/bin/env bash
# rekol installer — idempotent; safe to rerun on an already-bootstrapped machine.
#
# Required environment variable:
#   REKOL_HOME — path to the memory root directory (local; sync it however you like)
#                (MEMORY_HOME is accepted as a fallback for existing installs)
#
# Optional flags:
#   --dry-run       print actions without executing them
#   --no-hook       skip SessionStart hook installation (settings.json only)
#   --no-skill      skip Claude skill installation
#   --no-shellrc    skip shell-rc edits (~/.zshrc or ~/.bashrc: PATH + REKOL_HOME)
#   --test-mode     shorthand for --no-hook --no-skill --no-shellrc (use in tests)
#   --tools-home P  override default ~/.local/share/rekol
#   --bin-dir P     override default ~/bin
#   --migrate       opt in to importing legacy ~/.claude/projects/*/memory/ content
#   --no-archive    disable the durable transcript archive (seeds archive_enabled:false)
#   --archive-dir P set the durable archive location (default ~/.local/share/rekol/archive)
#   --help          print this usage block and exit
#
# Per Bash standard: using [[ ]] for conditionals, printf instead of echo -e,
# local for function-scoped vars, SCREAMING_SNAKE_CASE for constants.
# Note: set -euo pipefail used here per explicit installer design requirement.
set -euo pipefail

# bash 5.2 added `patsub_replacement`, ON by default, which expands `&` in the
# replacement string of ${var//pattern/replacement} to the text the pattern
# matched. Every snippet placeholder here is filled that way with a PATH, so a
# tools dir or bin dir containing `&` silently produced `@REKOL@@REKOL@` instead
# of the path — the placeholder survived and the guard below refused the install.
# That is how an `&&` in the rendered invocation broke every hook-wiring test on
# ubuntu (bash 5.2) while passing on macOS (bash 3.2, no such option).
#
# Turning it off restores the literal behaviour this script was written against.
# Verified on both: bash 5.2.21 goes from "placeholder remains" to intact for `&`
# and `&&` paths, and on bash 3.2.57 the option does not exist, so this is a
# clean no-op (rc=0 via the guard). Backslash in a path is unaffected either way.
shopt -u patsub_replacement 2>/dev/null || true

# Resolve installer's own directory so it works from any working directory
COMPONENT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" &>/dev/null && pwd)"
readonly COMPONENT_DIR

# Defaults — overridable via flags.
# Install location reads REKOL_TOOLS_HOME first, then MEMORY_TOOLS_HOME as a
# fallback so an existing install dir is still found, else the rekol default.
TOOLS_HOME_DEFAULT="${REKOL_TOOLS_HOME:-${MEMORY_TOOLS_HOME:-$HOME/.local/share/rekol}}"
BIN_DIR_DEFAULT="$HOME/bin"
# Claude Code's config tree, honouring CLAUDE_CONFIG_DIR (#176). Both of these
# hardcoded $HOME/.claude, so a user who relocated the tree got hooks written
# into a settings.json Claude Code never reads, and skills installed where
# nothing looks — with the install reporting success both times, because the
# files were written. It just wrote them somewhere nothing loads from.
#
# Mirrors config.resolve_claude_config_dir(). Duplicating the rule in bash is
# deliberate: uninstall must resolve it with the venv already deleted, and
# SETTINGS_JSON is needed long before the venv exists. A test asserts the shell
# rule and the Python one agree, so the two cannot drift.
#
# Blank-but-set is treated as unset, matching the Python `.strip()`: an empty
# CLAUDE_CONFIG_DIR must fall back, not resolve to "/skills".
if [[ -z "${CLAUDE_CONFIG_DIR:-}" || -z "${CLAUDE_CONFIG_DIR//[[:space:]]/}" ]]; then
  CLAUDE_CONFIG_HOME="$HOME/.claude"
else
  CLAUDE_CONFIG_HOME="${CLAUDE_CONFIG_DIR}"
fi
readonly CLAUDE_CONFIG_HOME
readonly SETTINGS_JSON="${CLAUDE_CONFIG_HOME}/settings.json"
readonly SKILL_BASE="${CLAUDE_CONFIG_HOME}/skills"

# The interactive shell rc where we add the PATH + REKOL_HOME exports. Detected
# from the user's login shell ($SHELL) so bash users get a working CLI too, not
# just zsh. Defaults to ~/.zshrc (macOS default) when $SHELL is unset/unrecognized.
detect_shell_rc() {
  case "$(basename "${SHELL:-zsh}")" in
    bash)
      # bash login shells read ~/.bash_profile on macOS, ~/.bashrc on most Linux.
      if [[ "$(uname -s)" == "Darwin" ]]; then printf '%s\n' "$HOME/.bash_profile"
      else printf '%s\n' "$HOME/.bashrc"; fi ;;
    *) printf '%s\n' "$HOME/.zshrc" ;;
  esac
}
SHELL_RC="$(detect_shell_rc)"
readonly SHELL_RC

# Mutable config (set by flag parsing)
DRY_RUN=0
DO_HOOK=1
# Writing `env.REKOL_HOME` into settings.json is NOT hook wiring, and must not be
# cleared by the plugin stand-down. The plugin cannot edit settings.json at all —
# `plugin/hooks/bootstrap` says so explicitly, "that is the whole point" — so
# nothing else supplies this key. With it gated on DO_HOOK, standing down for an
# enabled plugin skipped Step 7.5, and by that step's own comment "the entire
# memory system is dark". #199's design says to stand down hook wiring ONLY;
# this is the flag that holds it to that.
#
# It tracks the user's EXPLICIT intent (`--no-hook`, `--test-mode`) and is
# cleared on exactly one other condition: a settings.json we cannot parse, where
# rewriting it would destroy the user's file.
DO_SETTINGS_ENV=1
DO_SKILL=1
DO_SHELLRC=1
DO_MIGRATE=0
TEST_MODE=0
# --skip-deps (#78): reuse an already-provisioned venv and skip the pip install
# step entirely. Off by default — production installs always provision deps. Used
# by the bats suite to share one prebuilt venv across tests (the pip install of
# torch dominated runtime), and handy for re-running install to re-wire hooks.
# Also settable via REKOL_INSTALL_SKIP_DEPS=1 (mirrors REKOL_INSTALL_SOURCE_ONLY)
# so a test harness can enable reuse for many invocations without editing each.
SKIP_DEPS="${REKOL_INSTALL_SKIP_DEPS:-0}"
TOOLS_HOME="$TOOLS_HOME_DEFAULT"
BIN_DIR="$BIN_DIR_DEFAULT"
# Durable transcript archive (#8). Default-ON: with no flag we write nothing and
# the code default (archive_enabled:true) applies. --no-archive seeds the off
# switch into the config; --archive-dir relocates it.
DO_ARCHIVE=1
ARCHIVE_DIR=""

# --- Helpers ---

say() {
  printf '%s\n' "$*"
}

# Abort with a diagnostic. This was CALLED (Step 6.9) before it was ever
# DEFINED: bash then treated it as an external command, so the install did abort
# — but via "die: command not found" (exit 127) instead of the explanation the
# caller intended to print. Correct behaviour, useless report; exactly the
# failure class #159 is about, sitting inside the #159 fix.
die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

COEXISTENCE_LIB="$COMPONENT_DIR/plugin/hooks/coexistence.sh"
[[ -r "$COEXISTENCE_LIB" ]] || die "missing coexistence detector: $COEXISTENCE_LIB"
# shellcheck source=plugin/hooks/coexistence.sh
source "$COEXISTENCE_LIB"

usage() {
  cat <<'EOF'
rekol install — idempotent installer; safe to rerun on an already-set-up machine.

Usage: ./install.sh [--dry-run] [--no-hook] [--no-skill] [--no-shellrc]
                    [--test-mode] [--skip-deps] [--tools-home PATH] [--bin-dir PATH]
                    [--migrate] [--no-archive] [--archive-dir PATH] [--help]

Set REKOL_HOME to your memory folder (MEMORY_HOME accepted as a fallback); the
installer prompts for it when neither is set and stdin is a TTY.

Flags:
  --dry-run       print actions without executing them
  --no-hook       skip SessionStart hook installation (settings.json only)
  --no-skill      skip Claude skill installation
  --no-shellrc    skip shell-rc edits (~/.zshrc or ~/.bashrc: PATH + REKOL_HOME)
  --test-mode     shorthand for --no-hook --no-skill --no-shellrc (use in tests)
  --skip-deps     reuse an existing venv and skip the pip install (requires a venv
                  that already has rekol; for fast re-wiring and the test harness)
  --tools-home P  override default ~/.local/share/rekol (the venv + tools home)
  --bin-dir P     override default ~/bin (where the rekol shim lives)
  --migrate       import legacy ~/.claude/projects/*/memory/ content (opt-in)
  --no-archive    disable the durable transcript archive (seeds 'archive_enabled: false')
  --archive-dir P set the durable archive location (default ~/.local/share/rekol/archive)
  --help          show this help and exit

rekol keeps a local copy of your sessions so your memory survives Claude Code
rotating its transcripts — on your disk, never uploaded. Turn it off with
--no-archive (or set 'archive_enabled: false' in rekol.config.yaml).
EOF
}

# Prints a dry-run notice or executes the given command string.
# All side-effecting operations go through this so --dry-run is reliable.
run() {
  if [[ "$DRY_RUN" == "1" ]]; then
    say "DRY-RUN: $*"
  else
    eval "$@"
  fi
}

# Appends a timestamped entry to the install journal (no-op in dry-run mode).
log_journal() {
  if [[ "$DRY_RUN" == "0" ]]; then
    printf '%s\n' "$*" >> "$JOURNAL"
  fi
}

# Expands a single leading `~` to $HOME (the shell does not expand tilde inside
# variables read from stdin). Anything else is returned unchanged.
expand_leading_tilde() {
  local value="$1"
  case "$value" in
    "~") printf '%s' "$HOME" ;;
    "~/"*) printf '%s/%s' "$HOME" "${value#\~/}" ;;
    *) printf '%s' "$value" ;;
  esac
}

# Lists existing common macOS cloud-sync dirs (best-effort, one per line) so the
# prompt can suggest them. The authoritative detection lives in the Python
# onboarding.detect module (`rekol init`); this is a deliberately thin shell
# subset that must never fail the install if nothing matches.
detected_cloud_sync_dirs() {
  local candidate glob
  for candidate in \
    "$HOME/Library/CloudStorage/Dropbox" \
    "$HOME/Dropbox" \
    "$HOME/Library/Mobile Documents/com~apple~CloudDocs"; do
    if [[ -d "$candidate" ]]; then printf '%s\n' "$candidate"; fi
  done
  # GoogleDrive-* / OneDrive-* mount under CloudStorage with an account suffix;
  # glob them so a present account is suggested without hard-coding the email.
  for glob in \
    "$HOME/Library/CloudStorage/GoogleDrive-"* \
    "$HOME/Library/CloudStorage/OneDrive-"*; do
    if [[ -d "$glob" ]]; then printf '%s\n' "$glob"; fi
  done
  # Always succeed: a no-match must not make `set -e` abort the caller's
  # `suggestions="$(detected_cloud_sync_dirs)"` assignment.
  return 0
}

# Interactively resolves a memory-home path from the user, defaulting to
# DEFAULT_HOME on empty input and expanding a leading tilde. Suggestions (any
# detected cloud-sync dirs) and the prompt go to stderr so the resolved path is
# the only thing on stdout — callers capture it with $(...). The `read` is
# guarded with `|| true` so an EOF under `set -e`/`pipefail` does not abort the
# install before the value is resolved.
prompt_for_memory_home() {
  local default_home="$1"
  local suggestions reply
  suggestions="$(detected_cloud_sync_dirs)"
  if [[ -n "$suggestions" ]]; then
    {
      printf 'Detected cloud-sync folders you could keep memory in:\n'
      # Per-line, quoted: a detected path may contain spaces (e.g.
      # "~/Library/Mobile Documents/...") which unquoted word-splitting would mangle.
      while IFS= read -r _sugg; do printf '  %s\n' "$_sugg"; done <<<"$suggestions"
      printf '(or any local folder; the index lives in a local cache outside it, so syncing your memory never syncs the index)\n'
    } >&2
  fi
  printf 'Memory folder — type a path, or press Enter to use the default [%s]: ' "$default_home" >&2
  read -r reply || true
  if [[ -z "$reply" ]]; then
    reply="$default_home"
  fi
  expand_leading_tilde "$reply"
}

# Sourcing hook: when REKOL_INSTALL_SOURCE_ONLY=1, define the helpers above and
# return before any installation runs, so tests can exercise the prompt logic in
# isolation. Harmless in normal use (the variable is unset).
if [[ "${REKOL_INSTALL_SOURCE_ONLY:-0}" == "1" ]]; then
  return 0 2>/dev/null || exit 0
fi

# --- Argument parsing ---

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)    DRY_RUN=1;                            shift ;;
    --no-hook)    DO_HOOK=0; DO_SETTINGS_ENV=0;         shift ;;
    --no-skill)   DO_SKILL=0;                           shift ;;
    --no-shellrc) DO_SHELLRC=0;                         shift ;;
    --migrate)    DO_MIGRATE=1;                         shift ;;
    --test-mode)  DO_HOOK=0; DO_SETTINGS_ENV=0; DO_SKILL=0; DO_SHELLRC=0; TEST_MODE=1; shift ;;
    --skip-deps)  SKIP_DEPS=1;                          shift ;;
    --tools-home) TOOLS_HOME="$2";                      shift 2 ;;
    --bin-dir)    BIN_DIR="$2";                         shift 2 ;;
    --no-archive) DO_ARCHIVE=0;                         shift ;;
    --archive-dir) ARCHIVE_DIR="$2";                    shift 2 ;;
    --help|-h)    usage; exit 0 ;;
    *)
      printf 'unknown argument: %s\n' "$1" >&2
      exit 2
      ;;
  esac
done

# Do not create a second hook backend when the Claude plugin is enabled. The
# non-hook portions of install.sh remain useful, so stand down only hook wiring.
if [[ "$DO_HOOK" == "1" ]]; then
  set +e
  settings_has_enabled_rekol_plugin "$SETTINGS_JSON"
  plugin_coexist_rc=$?
  set -e
  if [[ "$plugin_coexist_rc" == "0" ]]; then
    plugin_keys="$(enabled_rekol_plugin_keys "$SETTINGS_JSON" | paste -sd, -)"
    say "[rekol] hook wiring skipped — enabled Claude plugin backend detected (${plugin_keys})."
    say "[rekol] Existing settings hooks were left untouched; choose one backend explicitly before migrating."
    DO_HOOK=0
  elif [[ "$plugin_coexist_rc" == "2" ]]; then
    # rc=2 conflates two very different situations, and treating them alike was a
    # silent regression in the PRIMARY install path: an existing settings.json
    # plus no jq cleared DO_HOOK, which skipped every hook step AND Step 7.5's
    # env block, while printing a reassuring message and exiting 0.
    if command -v jq >/dev/null 2>&1; then
      # jq works, so it is the FILE that cannot be parsed. Rewriting it would
      # destroy the user's settings, so touch nothing — including the env block.
      say "[rekol] hook wiring skipped — cannot parse $SETTINGS_JSON (invalid JSON)."
      say "[rekol] Fix the settings file, then rerun install.sh to wire hooks."
      DO_HOOK=0
      DO_SETTINGS_ENV=0
    else
      # jq is absent. install.sh cannot MUTATE settings.json without jq either, so
      # it cannot create the duplicate backend this gate exists to prevent —
      # there is nothing here to protect against. Keep going so the documented
      # jq-less path still prints the hook snippet to merge by hand (README:94),
      # which standing down had turned into dead code.
      say "[rekol] jq not found — cannot detect a plugin backend."
      say "[rekol] Continuing: the hook snippet will be printed for manual merge."
    fi
  fi
fi

# --- Pre-flight: REKOL_HOME (or MEMORY_HOME fallback) must be set ---
# When neither is set we prompt for a folder IF stdin is a TTY (interactive
# install), defaulting to $HOME/rekol-memory. When stdin is NOT a TTY
# (CI/piped/non-interactive) we keep the hard `exit 2` — there is no one to
# answer the prompt, so failing loudly is correct.

if [[ -z "${REKOL_HOME:-}" && -z "${MEMORY_HOME:-}" ]]; then
  if [[ -t 0 ]]; then
    REKOL_HOME="$(prompt_for_memory_home "$HOME/rekol-memory")"
  else
    printf 'error: neither REKOL_HOME nor MEMORY_HOME is set. Point REKOL_HOME at any directory (sync it via Dropbox/iCloud/git/Syncthing or keep it local) (MEMORY_HOME is accepted as a fallback).\n' >&2
    exit 2
  fi
fi

# REKOL_HOME is the primary data-directory variable; MEMORY_HOME is kept as a
# fallback so existing installs (which export MEMORY_HOME) keep working. All
# mkdir/journal/seed/index logic below operates on this resolved path.
RESOLVED_HOME="${REKOL_HOME:-$MEMORY_HOME}"
readonly RESOLVED_HOME

# Export the resolved home so EVERY `rekol`/python subprocess below inherits it.
# When the user answers the prompt instead of pre-exporting REKOL_HOME, the
# assignment above is a non-exported shell var, so an un-prefixed subprocess
# (index rebuild / session-index / archive / migrate) would hit
# `load_config()` with no REKOL_HOME and crash the install on its last steps
# (launch-blocker found in clean-account testing). One export fixes the whole
# class — no per-call prefix to forget.
export REKOL_HOME="${RESOLVED_HOME}"

# --- Journal setup ---
# Journal records every mutation for post-install auditing.
# The journal lives in RESOLVED_HOME/.install-logs/ so it does not pollute the
# root and does not interfere with the is_empty check for template seeding.

TS="$(date +%Y%m%d-%H%M%S)"
readonly TS
JOURNAL_DIR="${RESOLVED_HOME}/.install-logs"
JOURNAL="${JOURNAL_DIR}/.install-journal-${TS}.log"

run "mkdir -p '${RESOLVED_HOME}'"
run "mkdir -p '${JOURNAL_DIR}'"
if [[ "$DRY_RUN" == "0" ]]; then
  : > "$JOURNAL"
  printf 'rekol install %s\n' "$TS" >> "$JOURNAL"
fi

# Manifest path is stable and computable now; it is WRITTEN after Step 1 below,
# once the venv exists and the local-only INDEX_DIR can be resolved from the same
# Python the tools use (single source of truth — see the manifest block there).
MANIFEST="${JOURNAL_DIR}/manifest.env"

# =============================================================================
# Step 1 — Python venv
# =============================================================================

run "mkdir -p '${TOOLS_HOME}'"

if [[ ! -d "${TOOLS_HOME}/.venv" ]]; then
  # Prefer an interpreter built with --enable-loadable-sqlite-extensions so
  # sqlite-vec can actually load (vec0 KNN). python.org's macOS installer
  # ships extension loading DISABLED by deliberate policy, so the system
  # default `python3` on a Mac that has that installer wins PATH and the
  # venv inherits the broken sqlite3 module — sqlite-vec silently falls
  # back to a numpy cosine scan, with a warning on every search.
  #
  # A SUITABLE interpreter is Python >=3.11, has sqlite3.enable_load_extension (so
  # sqlite-vec's vec0 KNN can load instead of silently degrading to a numpy scan),
  # AND can create a venv. Debian/Ubuntu split ensurepip into a separate
  # `python3.NN-venv` package, so a system python can pass the first two checks yet
  # fail `python -m venv` with "No module named 'ensurepip'" — requiring `ensurepip`
  # here makes the probe skip such an interpreter so we fall through to a venv-capable
  # one (uv / Homebrew / pyenv). We probe candidates in preference order and HARD-FAIL
  # with guidance if none qualify — a clear early error beats a too-old python failing
  # later at pip, a no-extension python silently degrading search, or a venv-less
  # python dying halfway through `-m venv`.
  #
  # The range is BOUNDED AT BOTH ENDS. The floor is rekol's own `requires-python`.
  # The ceiling tracks wheel availability for the dependency stack, which torch
  # gates: torch 2.14 publishes cp310–cp314 and nothing for 3.15. Without a
  # ceiling this probe accepted "the newest python on the machine" and then handed
  # pip an unsolvable problem — when Homebrew's `python3` became 3.15 (2026-10-09),
  # every install that fell through to it (no 3.11–3.14, no uv) began dying with
  # `ResolutionImpossible: ... torch`, naming sentence-transformers rather than the
  # interpreter choice that actually caused it. A too-new python is now refused up
  # front, with the same kind of guidance a too-old one already got.
  # RAISE PY_MAX_EXCLUSIVE when torch publishes the next cpXXX wheels.
  PY_MIN="3.11"
  PY_MAX_EXCLUSIVE="3.15"
  # Prints a short reason on stdout when the candidate is NOT usable; silent and
  # exit 0 when it is. A reason per candidate matters because every rejection path
  # here is otherwise invisible: the installer picked an interpreter and the
  # failure surfaced thousands of lines later inside pip's resolver.
  _py_reason() {
    local path="$1"
    if [[ -z "$path" || ! -x "$path" ]]; then
      printf 'not present\n'
      return 1
    fi
    REKOL_PY_MIN="$PY_MIN" REKOL_PY_MAX="$PY_MAX_EXCLUSIVE" "$path" -c '
import os, sys
lo = tuple(int(p) for p in os.environ["REKOL_PY_MIN"].split("."))
hi = tuple(int(p) for p in os.environ["REKOL_PY_MAX"].split("."))
got = sys.version_info[:2]
shown = "%d.%d" % got
if got < lo:
    print("Python %s is too old" % shown); sys.exit(1)
if got >= hi:
    print("Python %s is too new — no dependency wheels (torch) for it yet" % shown); sys.exit(1)
try:
    import sqlite3
except Exception:
    print("Python %s has no sqlite3" % shown); sys.exit(1)
if not hasattr(sqlite3.connect(":memory:"), "enable_load_extension"):
    print("Python %s has sqlite3 without enable_load_extension" % shown); sys.exit(1)
try:
    import ensurepip  # noqa: F401
except Exception:
    print("Python %s has no ensurepip, so it cannot create a venv" % shown); sys.exit(1)
sys.exit(0)
' 2>/dev/null
  }
  _py_suitable() {
    _py_reason "$1" >/dev/null 2>&1
  }
  PY3=""
  # Why each candidate was passed over, in order, for the hard-fail message below.
  py_rejected=""
  py_seen=$'\n'
  _py_note_rejected() {
    local path="$1" reason="$2" resolved dir
    # Only interpreters that EXIST but cannot be used are worth listing. A
    # candidate path that is simply absent on this machine is noise, and feeding
    # it through the resolver below renders it as a bogus "/python3.11".
    [[ -n "$path" && -x "$path" ]] || return 0
    dir="$(cd "$(dirname "$path")" 2>/dev/null && pwd -P)" || dir=""
    resolved="${dir:-$(dirname "$path")}/$(basename "$path")"
    # Several candidates can be one binary (`/opt/homebrew/bin/python3` and a bare
    # `python3`), and listing it twice reads like two separate problems. The match
    # is delimiter-anchored and exact: a substring test treats `python3` as already
    # listed once `python3.14` is there, dropping the interpreter that is usually
    # the actual culprit — which is exactly what the first version of this did.
    case "$py_seen" in
      *$'\n'"${resolved}"$'\n'*) return 0 ;;
    esac
    py_seen="${py_seen}${resolved}"$'\n'
    py_rejected="${py_rejected}         ${resolved}: ${reason}
"
  }
  # 1. uv-managed Python (python-build-standalone — always has extensions).
  if [[ -z "$PY3" ]] && command -v uv >/dev/null 2>&1; then
    uv_py="$(uv python find 2>/dev/null || true)"
    _py_suitable "$uv_py" && PY3="$uv_py"
  fi
  # 2. Versioned / Homebrew pythons (incl. keg-only python@3.12 / @3.11, which the
  #    default `python@3` opt-prefix misses), then whatever python3 is on PATH.
  if [[ -z "$PY3" ]]; then
    for candidate in \
        "$(command -v python3.12 2>/dev/null || true)" \
        "$(command -v python3.11 2>/dev/null || true)" \
        "$(command -v python3.13 2>/dev/null || true)" \
        "$(command -v python3.14 2>/dev/null || true)" \
        /opt/homebrew/opt/python@3.12/bin/python3.12 \
        /opt/homebrew/opt/python@3.11/bin/python3.11 \
        /opt/homebrew/opt/python@3.13/bin/python3.13 \
        /opt/homebrew/opt/python@3.14/bin/python3.14 \
        /usr/local/opt/python@3.12/bin/python3.12 \
        /usr/local/opt/python@3.11/bin/python3.11 \
        /usr/local/opt/python@3.13/bin/python3.13 \
        /usr/local/opt/python@3.14/bin/python3.14 \
        /opt/homebrew/bin/python3 \
        /usr/local/opt/python@3/bin/python3 \
        "$(command -v python3 2>/dev/null || true)"; do
      [[ -n "$candidate" ]] || continue
      if py_reason_out="$(_py_reason "$candidate")"; then
        PY3="$candidate"
        break
      fi
      _py_note_rejected "$candidate" "${py_reason_out:-unusable}"
    done
  fi
  if [[ -z "$PY3" ]]; then
    {
      printf 'error: no suitable Python found. rekol needs Python >=%s and <%s that (a) has\n' \
        "$PY_MIN" "$PY_MAX_EXCLUSIVE"
      printf '       sqlite3.enable_load_extension (for sqlite-vec vector search) and (b) can\n'
      printf '       create a venv. macOS system python and the python.org installer ship (a)\n'
      printf '       disabled; Debian/Ubuntu split venv into a separate package. The upper\n'
      printf '       bound is not arbitrary: the dependency stack (torch) has no wheels for\n'
      printf '       newer versions yet, so installing on one fails inside pip instead.\n'
      if [[ -n "$py_rejected" ]]; then
        printf '\n       Interpreters considered, and why each was passed over:\n'
        printf '%s' "$py_rejected"
      fi
      printf '\n       Fixes:\n'
      printf '         macOS:         brew install uv && uv python install 3.12   # auto-detected\n'
      printf '                        or: brew install python@3.12\n'
      printf '         Debian/Ubuntu: sudo apt install python3-venv   # (or python3.12-venv)\n'
    } >&2
    exit 2
  fi
  say "creating venv at ${TOOLS_HOME}/.venv using ${PY3}"
  run "'${PY3}' -m venv '${TOOLS_HOME}/.venv'"
  log_journal "CREATED venv ${TOOLS_HOME}/.venv interpreter=${PY3}"
fi

if [[ "$SKIP_DEPS" == "1" ]]; then
  # #78: reuse a pre-provisioned venv (test harness / fast re-wiring). The pip
  # install of rekol's deps — dominated by torch — is the slow step; skip it and
  # trust the existing venv. Hard-fail if rekol isn't actually there, so a missing
  # venv surfaces as a clear error rather than a later cryptic "rekol: not found".
  if [[ ! -x "${TOOLS_HOME}/.venv/bin/rekol" ]]; then
    printf 'error: --skip-deps needs an existing venv with rekol at %s\n' \
      "${TOOLS_HOME}/.venv" >&2
    exit 2
  fi
  say "skipping dependency install (--skip-deps); reusing venv at ${TOOLS_HOME}/.venv"
else
  say "installing/upgrading rekol into venv"
  run "'${TOOLS_HOME}/.venv/bin/pip' install -U pip"
  run "'${TOOLS_HOME}/.venv/bin/pip' install -U -e '${COMPONENT_DIR}'"
fi

# --- Resolve the local-only index/cache dir (single source of truth) ---
# SECURITY: the index (index.db + the secrets-bearing sessions.db + INDEX.md)
# lives OUTSIDE $REKOL_HOME, under ${XDG_CACHE_HOME:-~/.cache}/rekol/<hash>, so a
# synced memory folder never carries derived/secret state. We ask the freshly
# installed venv for the path rather than re-deriving the hash in shell, so the
# manifest, the Step 9 gate, and the legacy-migration cleanup all agree exactly
# with what `rekol` uses at runtime. In dry-run the venv may not exist; fall back
# to a best-effort note so the message stays meaningful.
INDEX_DIR=""
if [[ "$DRY_RUN" == "1" ]]; then
  say "DRY-RUN: resolve local index dir via '${TOOLS_HOME}/.venv/bin/python'"
else
  # The interpreter's stderr is KEPT. It used to go to /dev/null, so when this
  # step failed the install died with a message that named the symptom and
  # withheld the only thing that explains it — the Python error. Diagnosing one
  # such failure by hand took four full installs, because every run reported the
  # same sentence no matter what had actually gone wrong (a broken editable
  # install, an import error, a source tree mid-rewrite all look identical).
  index_dir_err="$(mktemp)"
  INDEX_DIR="$(
    REKOL_HOME="${RESOLVED_HOME}" "${TOOLS_HOME}/.venv/bin/python" -c \
      'from rekol.config import resolve_index_dir, resolve_memory_home; from pathlib import Path; import os; print(resolve_index_dir(Path(os.path.expanduser(resolve_memory_home()))))' \
      2>"$index_dir_err" || true
  )"
  if [[ -z "$INDEX_DIR" ]]; then
    say "ERROR: could not resolve the local index dir from the venv" >&2
    if [[ -s "$index_dir_err" ]]; then
      say "       the interpreter at ${TOOLS_HOME}/.venv/bin/python said:" >&2
      sed 's/^/         /' "$index_dir_err" >&2
    else
      say "       (the interpreter printed nothing to stderr)" >&2
    fi
    rm -f "$index_dir_err"
    exit 1
  fi
  rm -f "$index_dir_err"
  say "local index/cache dir: ${INDEX_DIR}"
fi
readonly INDEX_DIR

# --- Resolve the durable archive dir for the manifest (mirrors INDEX_DIR) ---
# Precedence matches the runtime resolver: REKOL_ARCHIVE_DIR > --archive-dir flag >
# the venv's resolve_archive_dir default. Recorded so uninstall can find/remove it
# without re-deriving the XDG default. (Note: the archive is machine-level, NOT
# hashed per REKOL_HOME — resolve_archive_dir takes the raw config value only.)
# Skip the venv call under --dry-run (the venv may not exist), like INDEX_DIR.
ARCHIVE_DIR_RESOLVED=""
if [[ -n "${REKOL_ARCHIVE_DIR:-}" ]]; then
  ARCHIVE_DIR_RESOLVED="${REKOL_ARCHIVE_DIR}"
elif [[ -n "$ARCHIVE_DIR" ]]; then
  ARCHIVE_DIR_RESOLVED="${ARCHIVE_DIR}"
elif [[ "$DRY_RUN" == "1" ]]; then
  say "DRY-RUN: resolve archive dir via '${TOOLS_HOME}/.venv/bin/python'"
else
  ARCHIVE_DIR_RESOLVED="$(
    "${TOOLS_HOME}/.venv/bin/python" -c \
      'from rekol.config import resolve_archive_dir; print(resolve_archive_dir(None))' \
      2>/dev/null || true
  )"
fi
readonly ARCHIVE_DIR_RESOLVED

# --- Version-stamp the install (#27) ---
# Prerequisite for drift detection, and missing until now: the manifest recorded
# INSTALLED_AT but never WHAT was installed. So an install could be months and
# several minor versions stale with nothing able to say so — which is exactly how
# a machine ended up missing three hooks shipped over 11 days, on a version that
# `rekol --version` correctly reported as current-at-install-time.
#
# Read from the venv (the code that will actually run), not from the repo's
# pyproject.toml, so the stamp describes what is installed rather than what
# happened to be checked out. COMMIT is best-effort: a tarball install has no git.
REKOL_VERSION=""
REKOL_COMMIT=""
if [[ "$DRY_RUN" == "1" ]]; then
  say "DRY-RUN: resolve installed version via '${TOOLS_HOME}/.venv/bin/python'"
else
  REKOL_VERSION="$(
    "${TOOLS_HOME}/.venv/bin/python" -c 'import rekol; print(rekol.__version__)' 2>/dev/null || true
  )"
  if [[ -z "$REKOL_VERSION" ]]; then
    # Hard-fail like INDEX_DIR does: a manifest with an empty VERSION is worse
    # than no VERSION, because a drift check would read it as "unknown" forever
    # and silently never fire — the failure mode #27 exists to remove.
    say "ERROR: could not resolve the installed rekol version from the venv" >&2
    exit 1
  fi
  REKOL_COMMIT="$(git -C "${COMPONENT_DIR}" rev-parse --short HEAD 2>/dev/null || true)"
  say "installed version: ${REKOL_VERSION}${REKOL_COMMIT:+ (${REKOL_COMMIT})}"
fi
readonly REKOL_VERSION
readonly REKOL_COMMIT

# --- Install manifest ---
# Records the resolved install parameters so uninstall.sh can be deterministic:
# when a user installs with custom --tools-home/--bin-dir and later runs
# uninstall with no flags, the uninstaller reads this manifest to find the exact
# venv + shim (and the local index cache) it must remove — instead of guessing
# built-in defaults and silently leaving the custom paths behind.
#
# Location: a STABLE path under $REKOL_HOME that uninstall can find knowing only
# REKOL_HOME. Reuses .install-logs/.  Format: simple KEY=value lines, overwritten
# on every (re)install (idempotent). Uninstall reads it by whitelisting keys — it
# never sources this file. INDEX_DIR is recorded so uninstall can remove the
# local cache without re-deriving the hash; ARCHIVE_DIR is recorded so uninstall
# can find the durable transcript archive without re-deriving the XDG default.
if [[ "$DRY_RUN" == "1" ]]; then
  say "DRY-RUN: write install manifest ${MANIFEST}"
else
  {
    printf '# rekol install manifest — written by install.sh; read by uninstall.sh.\n'
    printf '# Whitelisted KEY=value lines only; never sourced. Safe to delete.\n'
    printf 'TOOLS_HOME=%s\n' "${TOOLS_HOME}"
    printf 'BIN_DIR=%s\n' "${BIN_DIR}"
    printf 'REKOL_HOME=%s\n' "${RESOLVED_HOME}"
    printf 'SHIM=%s\n' "${BIN_DIR}/rekol"
    printf 'INDEX_DIR=%s\n' "${INDEX_DIR}"
    printf 'ARCHIVE_DIR=%s\n' "${ARCHIVE_DIR_RESOLVED}"
    printf 'INSTALLED_AT=%s\n' "${TS}"
    printf 'VERSION=%s\n' "${REKOL_VERSION}"
    printf 'COMMIT=%s\n' "${REKOL_COMMIT}"
  } > "${MANIFEST}"
  log_journal "WROTE manifest ${MANIFEST}"
  say "wrote install manifest ${MANIFEST}"
fi

# =============================================================================
# Step 2 — ~/bin shim
# =============================================================================
# The eight legacy per-command shims are collapsed into a single `rekol` shim
# that delegates to the unified Click group (rekol.cli) in the venv.

run "mkdir -p '${BIN_DIR}'"

rekol_shim_src="${COMPONENT_DIR}/bin/rekol"
rekol_shim_dst="${BIN_DIR}/rekol"

# Back up any existing non-symlink file to avoid silently overwriting it
if [[ -e "$rekol_shim_dst" ]] && [[ ! -L "$rekol_shim_dst" ]]; then
  rekol_shim_backup="${rekol_shim_dst}.bak-${TS}"
  say "backing up existing ${rekol_shim_dst} → ${rekol_shim_backup}"
  run "mv '${rekol_shim_dst}' '${rekol_shim_backup}'"
  log_journal "BACKED-UP ${rekol_shim_dst} -> ${rekol_shim_backup}"
fi

run "ln -sf '${rekol_shim_src}' '${rekol_shim_dst}'"
log_journal "SYMLINK ${rekol_shim_dst} -> ${rekol_shim_src}"

# =============================================================================
# Step 3 — PATH in the shell rc
# =============================================================================

# Skipped when --no-shellrc or --test-mode is in effect — avoids polluting the
# real shell rc during acceptance tests and CI runs.
if [[ "$DO_SHELLRC" == "1" ]]; then
  # Only appends when BIN_DIR is not already referenced — avoids duplicate entries
  if ! grep -qs "${BIN_DIR}" "${SHELL_RC}" 2>/dev/null; then
    say "adding ${BIN_DIR} to PATH in ${SHELL_RC}"
    run "printf '\n# rekol\nexport PATH=\"%s:\$PATH\"\n' '${BIN_DIR}' >> '${SHELL_RC}'"
    log_journal "APPENDED-PATH ${SHELL_RC}"
  fi
fi

# =============================================================================
# Step 4 — REKOL_HOME export in the shell rc
# =============================================================================

# Skipped when --no-shellrc or --test-mode is in effect.
# Exports REKOL_HOME (the primary data-directory variable); guarded so it is not
# re-added on reruns.
if [[ "$DO_SHELLRC" == "1" ]]; then
  if ! grep -qs "^export REKOL_HOME=" "${SHELL_RC}" 2>/dev/null; then
    say "adding REKOL_HOME export to ${SHELL_RC}"
    # #83: write a default-if-unset guard, NOT a hardcoded value. A fresh shell has
    # REKOL_HOME unset → still resolves to the installed path (no change for the
    # common single-store user). But an inherited REKOL_HOME (automation/CI/tests
    # redirecting to a throwaway store, or settings.json relocating it) now SURVIVES
    # re-sourcing the rc instead of being silently clobbered back to the baked path.
    # The \$ is escaped so the literal ${REKOL_HOME:-...} lands in the rc — install.sh
    # itself has REKOL_HOME set, so an unescaped form would expand here at write time.
    run "printf 'export REKOL_HOME=\"\${REKOL_HOME:-%s}\"\n' '${RESOLVED_HOME}' >> '${SHELL_RC}'"
    log_journal "APPENDED-REKOL_HOME ${SHELL_RC}"
  elif grep -qsF 'export REKOL_HOME="${REKOL_HOME:-' "${SHELL_RC}" 2>/dev/null; then
    : # already the guarded form — idempotent, nothing to do
  else
    # #83 follow-up: #119 only ADDED the guard when absent, so a machine that
    # installed pre-fix keeps its old hardcoded `export REKOL_HOME="<path>"` line
    # forever — the clobber #119 set out to fix persists for exactly the early
    # adopters it was meant to protect. Rewrite the existing line IN PLACE to the
    # default-if-unset guard so a re-run upgrades it. (QA 20260620-2145.)
    say "upgrading existing REKOL_HOME export in ${SHELL_RC} to the default-if-unset guard"
    if [[ "$DRY_RUN" == "1" ]]; then
      say "DRY-RUN: rewrite the '^export REKOL_HOME=' line to the guarded form in ${SHELL_RC}"
    else
      # cp (not mv) so the rc keeps its original permissions. awk -v sees no
      # backslashes in `repl` (the shell already expanded \$ → $, \" → "), so the
      # literal ${REKOL_HOME:-<path>} is emitted verbatim.
      _rekol_rc_tmp="$(mktemp)"
      awk -v repl="export REKOL_HOME=\"\${REKOL_HOME:-${RESOLVED_HOME}}\"" \
        '/^export REKOL_HOME=/{print repl; next} {print}' "${SHELL_RC}" > "${_rekol_rc_tmp}" \
        && cp "${_rekol_rc_tmp}" "${SHELL_RC}"
      rm -f "${_rekol_rc_tmp}"
      log_journal "UPGRADED-REKOL_HOME ${SHELL_RC}"
    fi
  fi
fi

# =============================================================================
# Step 5 — Seed $REKOL_HOME from the bundled template if empty
# =============================================================================
# The template lives inside the package (src/rekol/template/) so it is vendored
# into a wheel too (#56); install.sh seeds from that in-tree location.
# Uses -A to include hidden files; the is_empty check covers newly created dirs.

is_empty_memory_home() {
  local dir_path="$1"
  # Returns true (0) when the memory home contains no user content.
  # Excludes .install-logs/ which is created by the installer itself before
  # this check runs, so its presence does not indicate a prior user install.
  local file_count
  file_count="$(
    find "${dir_path}" -mindepth 1 -maxdepth 1 \
      ! -name '.install-logs' \
      ! -name '.dropboxignore' \
      2>/dev/null | wc -l
  )"
  [[ "$file_count" -eq 0 ]]
}

if is_empty_memory_home "${RESOLVED_HOME}"; then
  say "${RESOLVED_HOME} is empty — seeding from the bundled template"
  run "cp -R '${COMPONENT_DIR}/src/rekol/template/'* '${RESOLVED_HOME}/'"
  # Rename every *.example file to its real name (strips the .example suffix)
  run "find '${RESOLVED_HOME}' -name '*.example' -print0 \
    | xargs -0 -I {} sh -c 'mv \"\$1\" \"\${1%.example}\"' _ {}"
  log_journal "SEEDED ${RESOLVED_HOME} from template"
else
  say "${RESOLVED_HOME} is non-empty — skipping template seeding (safe)"
  # #274: an index written before the read-first block existed is offered the
  # block, never given it. The index is the user's own file, so the installer
  # only names the command; `rekol read-first` shows the diff and asks.
  for read_first_index in "${RESOLVED_HOME}/REKOL.md" "${RESOLVED_HOME}/MEMORY.md"; do
    if [[ -f "${read_first_index}" ]]; then
      if ! grep -qF '<!-- rekol:read-first -->' "${read_first_index}"; then
        say "${read_first_index} has no read-first block — run 'rekol read-first' to review and add one (it shows the change and asks before writing)"
      fi
      break
    fi
  done
fi

# =============================================================================
# Step 5.5 — Seed archive config keys when overridden by flags
# =============================================================================
# Default-ON: with no flag we write nothing (the code default is
# archive_enabled:true). --no-archive seeds the off switch; --archive-dir seeds
# the relocation. Both writes are idempotent — appended only if the key is absent.
#
# Resolve the config file to seed into, mirroring the Step 8.5 CONFIG_YAML block:
# prefer rekol.config.yaml; fall back to a legacy memory.config.yaml ONLY if one
# already exists (an older root). On a fresh home (neither present) we seed the
# CURRENT name and never create the legacy file. Step 8.5 runs much later in the
# script, so we must resolve our own copy here rather than reuse its CONFIG_YAML.
CONFIG_YAML_SEED="${RESOLVED_HOME}/rekol.config.yaml"
if [[ ! -f "${CONFIG_YAML_SEED}" && -f "${RESOLVED_HOME}/memory.config.yaml" ]]; then
  CONFIG_YAML_SEED="${RESOLVED_HOME}/memory.config.yaml"
fi
if [[ "$DO_ARCHIVE" == "0" ]]; then
  if ! grep -qs '^archive_enabled:' "${CONFIG_YAML_SEED}" 2>/dev/null; then
    run "printf 'archive_enabled: false\n' >> '${CONFIG_YAML_SEED}'"
    log_journal "SEEDED archive_enabled:false in ${CONFIG_YAML_SEED}"
  fi
fi
if [[ -n "$ARCHIVE_DIR" ]]; then
  if ! grep -qs '^archive_dir:' "${CONFIG_YAML_SEED}" 2>/dev/null; then
    run "printf 'archive_dir: %s\n' '${ARCHIVE_DIR}' >> '${CONFIG_YAML_SEED}'"
    log_journal "SEEDED archive_dir:${ARCHIVE_DIR} in ${CONFIG_YAML_SEED}"
  fi
fi

# =============================================================================
# Step 6 — Claude skill install
# =============================================================================

if [[ "$DO_SKILL" == "1" ]]; then
  # Install the canonical `rekol` skill, the `memory` back-compat shim, the
  # `rekol-init` assistant-led onboarding interview (#59), and the
  # `rekol-bootstrap` cold-start routine (#41). Claude Code derives the /<name>
  # trigger from the directory name and has no aliases field, so the shim
  # directory is what keeps `/memory` working, `rekol-init` gets its own
  # /rekol-init trigger, and `rekol-bootstrap` gets /rekol-bootstrap.
  for skill_name in rekol memory rekol-init rekol-bootstrap; do
    skill_dst_dir="${SKILL_BASE}/${skill_name}"
    run "mkdir -p '${skill_dst_dir}'"

    # SKILL.md, uppercase (#177). Claude Code's documentation specifies
    # ~/.claude/skills/<name>/SKILL.md and never mentions a lowercase form; we
    # previously wrote skill.md and it worked only because macOS is
    # case-INSENSITIVE, so the two names collide into one file. On Linux they are
    # different files, and relying on undocumented case-folding there is a bet we
    # should not be taking with whether a skill loads at all.
    local_skill_src="${COMPONENT_DIR}/skill/${skill_name}/SKILL.md"
    local_skill_dst="${skill_dst_dir}/SKILL.md"

    # Remove a lowercase copy left by an older install. On a case-INSENSITIVE
    # filesystem this is the same file we are about to write, so the -ef guard
    # stops us deleting our own destination; on a case-SENSITIVE one it is a
    # genuine stale duplicate, and leaving it risks the loader picking the old
    # content or listing the skill twice.
    local_skill_legacy="${skill_dst_dir}/skill.md"
    if [[ -f "$local_skill_legacy" ]] && ! [[ "$local_skill_legacy" -ef "$local_skill_dst" ]]; then
      say "removing stale lowercase skill file ${local_skill_legacy}"
      run "rm -f '${local_skill_legacy}'"
      log_journal "REMOVED stale ${local_skill_legacy} (superseded by SKILL.md, #177)"
    fi

    # Back up only when content differs — avoids churn on repeated installs
    if [[ -f "$local_skill_dst" ]] && ! cmp -s "${local_skill_src}" "${local_skill_dst}"; then
      local_skill_backup="${local_skill_dst}.bak-${TS}"
      say "backing up existing ${local_skill_dst} → ${local_skill_backup}"
      run "cp '${local_skill_dst}' '${local_skill_backup}'"
      log_journal "BACKED-UP ${local_skill_dst} -> ${local_skill_backup}"
    fi

    run "cp '${local_skill_src}' '${local_skill_dst}'"
    log_journal "INSTALLED skill ${local_skill_dst}"
  done
fi

# =============================================================================
# Step 6.9 — render hook snippets (#159)
# =============================================================================
# Hook snippets ship with `@REKOL@` where they invoke the CLI. We render that
# into a PATH-independent invocation before merging.
#
# Why: hooks run in NON-INTERACTIVE shells, which read .zshenv/.zprofile but not
# .zshrc — and .zshrc is where BIN_DIR lands. So a bare `rekol` in a hook exits
# 127 the moment a session is launched from the desktop app, a multiplexer, or
# an agent. Three of the eight invocations surfaced that as a visible error; the
# rest were failing silently behind `|| true` and output redirection, which is
# worse, not better.
#
# The recorded path is BIN_DIR (not a hardcoded ~/bin) so `--bin-dir` installs
# stay correct.
#
# RESOLUTION ORDER, INVERTED (#203). `command -v rekol` used to be tried FIRST,
# on the reasoning that PATH is what stays accurate if the install is later
# moved. That reasoning had the risk backwards: PATH is the *unreliable* half in
# a hook environment, and whatever it finds first wins. A stale `rekol` console
# script left by another interpreter — the #203 orphan — therefore beat a
# perfectly good recorded path, and the session started with no memory.
#
# Now: use the recorded path when it is executable, and fall through to
# `command -v` only when it is not. A moved or reinstalled tree still adapts,
# because the recorded path stops being executable and the PATH lookup takes
# over exactly as before. What is no longer possible is an orphan earlier on a
# hook's PATH hijacking a working install.
#
# The remaining failure is a recorded path that EXISTS but is broken, which is a
# genuinely broken install rather than a resolution accident — and `doctor`'s
# hook-executability check reports it by name.
#
# This is the pattern hooks/auto-reindex.sh already used to be the only hook
# immune to the #159 bug; Step 6.9 applies it everywhere, now with the order
# that also survives a hostile PATH.

RENDERED_HOOK_DIR=""
if [[ "$DO_HOOK" == "1" ]]; then
  RENDERED_HOOK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/rekol-hooks-XXXXXX")"
  # shellcheck disable=SC2064  # expand RENDERED_HOOK_DIR now, not at trap time
  trap "rm -rf '${RENDERED_HOOK_DIR}'" EXIT

  # Single-quote-escape the recorded path before embedding it in a shell command.
  # The rendered invocation quotes the path, so a path containing an apostrophe
  # (`/Users/o'brien/bin`) would otherwise close the quote early and leave the
  # hook command unparseable — `sh: unexpected EOF while looking for matching '`.
  # POSIX has no escape inside single quotes, so the idiom is to close, emit an
  # escaped quote, and reopen: ' -> '\''. Spaces need no special handling once the
  # path is quoted; the apostrophe is the case that actually breaks.
  # POSIX has no escape inside single quotes, so the idiom is close-escape-reopen:
  # ' becomes '\''. Built from two variables because writing that replacement
  # inline is easy to get wrong — the first attempt here produced
  # `Dir\'\\'\'s` and was caught only by executing the rendered command.
  BIN_DIR_SQ="'"
  BIN_DIR_SQ_ESCAPED="'\''"
  BIN_DIR_SHELL_SAFE="${BIN_DIR//$BIN_DIR_SQ/$BIN_DIR_SQ_ESCAPED}"
  # NO `&&` ANYWHERE IN THIS STRING, deliberately. It is substituted in via
  # `${body//@REKOL@/${REKOL_INVOCATION}}`, and **bash 5.2 expands `&` in the
  # replacement to the text the pattern matched**. An `&&` therefore became
  # `@REKOL@@REKOL@`, the placeholder survived, and install.sh's own guard
  # correctly refused with "a placeholder is still present" — on bash 5 only,
  # which is why this passed on macOS (bash 3.2) and failed every hook-wiring
  # test on ubuntu. Escaping the `&` is not the fix: the escape itself differs
  # between bash 3.2 and 5.2, so the `if` form avoids the character entirely.
  REKOL_INVOCATION="\$(if [ -x '${BIN_DIR_SHELL_SAFE}/rekol' ]; then printf %s '${BIN_DIR_SHELL_SAFE}/rekol'; else command -v rekol || printf %s '${BIN_DIR_SHELL_SAFE}/rekol'; fi)"
  # Same value, pre-quoted, for the steps that build a command string directly
  # rather than rendering a snippet.
  REKOL_INVOCATION_QUOTED="\"${REKOL_INVOCATION}\""

  # Bash parameter expansion, NOT sed: the replacement text contains `||`, which
  # collides with sed's `|` delimiter ("bad flag in substitute command") and made
  # rendering fail outright. Any sed delimiter is a hostage to the replacement
  # text; `${var//from/to}` has no delimiter to collide with.
  for local_snippet_src in "${COMPONENT_DIR}"/hooks/*-snippet.json; do
    local_snippet_dst="${RENDERED_HOOK_DIR}/$(basename "${local_snippet_src}")"
    local_snippet_body="$(cat "${local_snippet_src}")"
    local_snippet_body="${local_snippet_body//@REKOL@/${REKOL_INVOCATION}}"
    # @TOOLS_HOME@ for the scripts we symlink rather than invoke through the shim.
    # The PostToolUse snippet used to hardcode `$HOME/.local/share/rekol/hooks/`
    # while Step 8 symlinks into `${TOOLS_HOME}/hooks/` — so `--tools-home /custom`
    # wired a PostToolUse hook pointing at a path that does not exist, and the
    # auto-reindex hook (the one #159 called "the only immune hook") was dead.
    # Found by the #170 test that executes what the installer writes.
    local_snippet_body="${local_snippet_body//@TOOLS_HOME@/${TOOLS_HOME}}"
    printf '%s\n' "${local_snippet_body}" > "${local_snippet_dst}"
  done

  # Fail loudly rather than silently merging an unrendered placeholder into a
  # user's settings.json — that would install a hook that can never run.
  if grep -qE '@REKOL@|@TOOLS_HOME@' "${RENDERED_HOOK_DIR}"/*.json 2>/dev/null; then
    die "hook snippet rendering failed — a placeholder is still present"
  fi

  say "rendered hook snippets with rekol at ${BIN_DIR}/rekol"
fi

# =============================================================================
# Step 6.94 — what counts as a hook command REKOL owns (#203, #235)
# =============================================================================
# Defined once, before any step needs it, and used by Step 6.96's softener and
# its de-duplication. Two copies of this predicate is how #235 shipped: the
# softener matched any command MENTIONING rekol, and the message that claimed we
# had left the user's alone used a different test again. That message is gone
# (see Step 7Z), so the softener and the count are the only two things that ask
# "is this command ours", and both ask it here. Step 6.95 also reads this list,
# for a different question — which legacy renderings to upgrade — and reads THIS
# one rather than a copy of its own, which it carried until the #239 merge.
#
# Defined at the top level rather than inside a step so a later step cannot find
# it unset -- an unset jq program reads as a result of zero, which is the silent
# kind of wrong this file keeps producing.

# The handler allowlist. One entry per handler rekol writes as
#     <pre><invocation> <argtail><suffix>
# for the commands built directly rather than rendered from a snippet.
# `_hook stop-failure-record` is written by `rekol resume enable`, not by this
# script, and is listed so an existing one is softened too.
REKOL_OWNED_HOOKS_JSON='[
  {"argtail":"_hook time-context"},
  {"argtail":"_hook capture-nudge"},
  {"argtail":"_hook record-stop"},
  {"argtail":"_hook session-coverage"},
  {"argtail":"_hook session-tasks"},
  {"argtail":"_hook update-check"},
  {"argtail":"_hook session-confidence"},
  {"argtail":"_hook stop-failure-record"},
  {"argtail":"review --nudge"},
  {"pre":"nohup ","argtail":"session-index --incremental","suffix":" >/dev/null 2>&1 &"}
]'

# Every command this install writes, as exact strings. The rendered snippets
# are the authority for the ones with no path variability -- the memory
# loader, the SessionEnd notice, the auto-reindex script -- because they are
# the very files the merge steps are about to install.
REKOL_OWN_COMMANDS_JSON='[]'
if [[ -n "${RENDERED_HOOK_DIR}" ]] && compgen -G "${RENDERED_HOOK_DIR}/*.json" >/dev/null 2>&1; then
  REKOL_OWN_COMMANDS_JSON="$(
    jq -s --arg rekol "${REKOL_INVOCATION}" \
          --argjson owned "${REKOL_OWNED_HOOKS_JSON}" '
      def variants: . as $c
        | [$c, ($c | rtrimstr(" 2>/dev/null || true"))];
      [ ( .[] | .. | objects | select(has("command")) | .command ),
        ( $owned[]
          | ((.pre // "") + "\"" + $rekol + "\" " + .argtail
             + (.suffix // " 2>/dev/null || true")) )
      ]
      | map(variants) | add | map(select(. != "")) | unique
    ' "${RENDERED_HOOK_DIR}"/*.json 2>/dev/null || printf '[]'
  )"
fi
REKOL_OWN_COMMANDS_JSON="${REKOL_OWN_COMMANDS_JSON:-[]}"
# An empty set means nothing gets softened, which is the SAFE direction -- it
# cannot touch a hook of the user's. But it must not be silent (product): a
# failed collection and a settings.json that genuinely holds none of our hooks
# would otherwise be indistinguishable, and the user would be left with hooks
# that can fail their event.
# UNTESTED BECAUSE UNREACHABLE, and said out loud rather than left looking
# covered (product, 2026-11-07). Reaching this branch needs `DO_HOOK=1` with the
# rendering step having produced no snippets at all -- but Step 6.9 `die`s on a
# failed rendering and the allowlist above contributes entries with no snippets
# at all, so no test here can get the set to `[]` without stubbing the two steps
# that build it. It is kept as a fail-closed guard for a future edit that breaks
# the collection, and as an honest claim about coverage: this is the one branch
# in the ownership path with no test behind it.
if [[ "$DO_HOOK" == "1" ]] && [[ "${REKOL_OWN_COMMANDS_JSON}" == "[]" ]]; then
  say "could not work out which hook commands are rekol's (no rendered snippets)." >&2
  say "  Skipping the soft-fail pass rather than guessing: nothing of yours is" >&2
  say "  touched, but rekol's own hooks may be left able to fail their event." >&2
  say "  Re-run the installer from a complete checkout to fix this." >&2
  log_journal "SKIPPED soft-fail: owned-command set empty in ${SETTINGS_JSON:-<none>}"
fi

# ONE DEFINITION of "this command is rekol's", prepended to both programs
# below -- the softener and the count. Two copies of a predicate is how #235
# shipped in the first place.
#
# BIND THE COMMAND FIRST. `$own | index(.command)` re-binds `.` to $own inside
# the index argument, so it looked up $own.command -- null -- and the
# predicate was false for everything. Nothing was softened and the count was
# 0, which on a pristine install is the right answer for the wrong reason:
# exactly the check whose output is identical whether or not it works.
REKOL_OWNERSHIP_JQ='
  # Our own reindex script, recognised by the name WE install it under,
  # because its directory has changed three times (measured in git history,
  # 2026-11-07):
  #   $HOME/.local/share/memory-tools/hooks/auto-reindex.sh   before the rebrand
  #   $HOME/.local/share/rekol/hooks/auto-reindex.sh          until #172
  #   <tools-home>/hooks/auto-reindex.sh                      since #172
  # The third is whatever --tools-home was AT THE TIME, not necessarily this
  # install'"'"'s. So exact equality against today'"'"'s rendering cannot match an
  # older install -- and the middle form MENTIONS rekol, so it was counted as
  # the user'"'"'s: a false "left 1 hook of your own" on upgrade (product).
  #
  # OWNERSHIP IS A POSITIVE ALLOWLIST OF FORMS WE REALLY WROTE (product ruling,
  # 2026-11-07). Everything else is NOT OURS and is left alone.
  #
  # The history of this one predicate is the argument for the ruling. It began
  # as `endswith`, which accepted `false && /tmp/hooks/auto-reindex.sh`,
  # `my-gate --config /tmp/...` and `printf /tmp/...`; Codex EXECUTED the first
  # and watched exit 1 become exit 0, which is #235 all over again. It became a
  # "single path token" character class, which then accepted
  # `false${IFS}/tmp/hooks/auto-reindex.sh` -- no whitespace in the string, a
  # space once the shell expands it, and two commands where we counted one.
  # Each round closed one shape and left the class open to the next, because a
  # character class describes what we have thought of, not what we wrote.
  #
  # So this describes what we wrote. A command is ours only if, after stripping
  # the one suffix we append, it is exactly:
  #
  #     <prefix><literal components>/hooks/auto-reindex.sh
  #
  # MEASURED against every shipped form rather than assumed (git history +
  # the v0.5.13 fixtures, 2026-11-07):
  #   $HOME/.local/share/memory-tools/hooks/auto-reindex.sh   before the rebrand
  #   $HOME/.local/share/rekol/hooks/auto-reindex.sh          until #172
  #   <absolute tools-home>/hooks/auto-reindex.sh             since #172
  # each bare or with ` 2>/dev/null || true`. The literal `$HOME` forms are why
  # that prefix is allowed at all; since #172 bash expands the path before it is
  # written, so the third form is a plain absolute path. `${HOME}` and `~` are
  # accepted too, per the ruling, although no released version wrote either.
  #
  # The components allow NO expansion or substitution -- no `$`, `{`, `}`,
  # backtick, quote, whitespace or shell operator -- so a string this accepts
  # cannot expand into anything other than itself, which is the property the
  # character class kept failing to have.
  #
  # TWO FORMS THIS INSTALLER CAN WRITE AND THIS LIST REFUSES, stated rather
  # than quietly covered, because both describe a hook that is already broken:
  #   * a RELATIVE `--tools-home` (or `REKOL_TOOLS_HOME`): no leading slash and
  #     no `$HOME`, so the hook depends on the cwd of whatever launched Claude;
  #   * a tools-home containing a SPACE: the command is written unquoted, so the
  #     shell already splits it into two tokens.
  # In both cases refusing is the safe direction -- a stale hook stays in place
  # and nothing of the user is altered -- and softening a command we cannot
  # parse as one invocation is precisely what #235 was.
  def is_our_reindex_script($c):
    ("[A-Za-z0-9._-]+") as $component
    | ("(\\$HOME|\\$\\{HOME\\}|~)?") as $prefix
    | ($c | rtrimstr(" 2>/dev/null || true"))
    | test("^" + $prefix + "(/" + $component + ")+/hooks/auto-reindex\\.sh$");
  def command_is_ours($c):
    (($own | index($c)) != null) or is_our_reindex_script($c);
'

# =============================================================================
# Step 6.95 — UPGRADE hook commands this installer wrote earlier (#159, #203)
# =============================================================================
# This step is what makes #159 safe to ship. Without it, changing the command
# text actively breaks existing installs, because the five merge steps disagree
# about how they detect "already present":
#
#   * Steps keyed on an EXACT command match (Step 7 SessionStart, Step 7C
#     PostToolUse) stop matching the old text, read the hook as ABSENT, and
#     APPEND — so the broken command and the fixed one both run, every session.
#   * Steps keyed on `contains("_hook <name>")` still match the old text, so they
#     SKIP — and the broken command stays forever. Re-running never repairs it.
#
# Either way the user ends up worse off than with the bug. So we rewrite the old
# invocations IN PLACE first; the existing checks then see already-correct
# commands and correctly no-op. Same in-place-upgrade shape as Step 7D (#135).
#
# Rewriting in place (rather than uninstall + reinstall) preserves any hooks the
# user added or customised themselves — a blind uninstall would drop those.
#
# EXACT FORMS, NOT A PATTERN (product's redirect, 2026-11-06). This matcher went
# through three rounds of near-misses: a `gsub` of the old substitution anywhere
# in a command, then a shell-context guess, then an ownership regex. Each round
# shipped, and each time a reviewer found another command it should not have
# touched — a `printf` that merely prints the text, a user's own command built on
# the same substitution. The lesson is not that the regex needed one more
# refinement. A pattern cannot express "we wrote this"; an equality can.
#
# So: a command is rewritten only when the WHOLE string equals a rendering this
# installer produces for a handler on the allowlist below, with the only freedom
# being the recorded path inside the old invocation (an existing install
# recorded whatever BIN_DIR was then, which is not necessarily this one).
# Anything else is left byte-for-byte alone and counted, so the skip is visible.

if [[ "$DO_HOOK" == "1" ]] && command -v jq >/dev/null 2>&1 && [[ -f "${SETTINGS_JSON}" ]]; then
  # THE ALLOWLIST IS STEP 6.94's `REKOL_OWNED_HOOKS_JSON`, and there is exactly
  # one of it. This step had its own copy until the #239 merge (2026-11-08):
  # same shape, one entry short, and shadowing the shared one for every line
  # below it. Two copies of this list is the #235 shape — the softener and the
  # message that described it used different tests — so `tests/test_install.bats`
  # now fails if the list is defined more than once, or if this step's
  # `--argjson owned` reads anything else.
  #
  # The copy omitted `_hook session-confidence`, on the grounds that the memory
  # loader carries it and Step 7 replaces that whole command. The first half is
  # right and the conclusion was wrong. MEASURED with both lists against the
  # loader paragraph and a standalone hook (probe, 2026-11-08):
  #
  #   * the loader paragraph is UNTOUCHED either way — every form here must
  #     match the whole string or its two ends, and the loader starts with its
  #     own `: rekol:backend=` marker, so no form can match it. It is still
  #     Step 7's to upgrade, by the `REKOL.md` + `REKOL_HOME:-` markers;
  #   * a STANDALONE legacy `_hook session-confidence` hook is upgraded under
  #     the shared list and was left PATH-first under the copy — so the omission
  #     was not neutral, it left one shape of the #203 bug in place.
  #
  # `_hook context-watch` is in neither list: it is a statusline recorder, not a
  # hook. `_hook stop-failure-record` is in the shared list even though
  # install.sh never writes it, because `rekol resume enable` does, in exactly
  # the old PATH-first shape; a pytest pins that renderer to this form so the
  # two cannot drift apart silently.

  # NO APOSTROPHE MAY APPEAR INSIDE THE jq PROGRAM BELOW. The program is a
  # single-quoted bash string, so one apostrophe ends it and the rest of the
  # script becomes an unterminated quote — `bash -n` reported the failure 1100
  # lines later, at EOF. The old invocation that has to be matched is full of
  # them, so the three apostrophe-bearing literals are built here and passed in
  # with --arg, which also keeps them out of any expansion.
  REKOL_SQ="'"
  REKOL_OLD_HEAD="\"\$(command -v rekol || echo ${REKOL_SQ}"
  REKOL_OLD_FOOT="${REKOL_SQ})\" "
  # THE UNQUOTED FALLBACK, which this step used to leave behind (QA, 2026-11-07).
  # Same rendering with no quotes around the path:
  #   "$(command -v rekol || echo /abs/path/rekol)" _hook session-tasks …
  # The quotes were the only difference, and the quoted one was upgraded while
  # this one kept resolving PATH first — the bug #203 exists to fix — on three
  # handlers in a real file.
  #
  # MEASURED PROVENANCE, and my first answer here was wrong (Codex + QA
  # confirmed it, 2026-11-07). I had written "no release tag ever wrote this
  # form", from reading install.sh's SOURCE at each tag — where the invocation
  # is quoted. That answered the wrong question: what matters is what the
  # installer WRITES.
  #
  # `run()` is `eval "$@"` (line ~165, SC2294). Releases insert a missing
  # handler as
  #     run "jq --arg cmd '${UPDATE_CMD}' …"
  # and `${UPDATE_CMD}` itself contains `echo '<path>'`. Interpolated between
  # apostrophes, its own apostrophes close and reopen the quoting, and eval's
  # quote removal then drops them. Reproduced standalone:
  #     variable: "$(command -v rekol || echo '/p/rekol')" _hook update-check …
  #     on disk:  "$(command -v rekol || echo /p/rekol)"  _hook update-check …
  #
  # So v0.5.2 — the first tag with both an add-handler step and the quoted
  # invocation — through v0.5.13 all WRITE this form whenever they add a
  # missing handler. The snippet-merge sites pass a file (`--slurpfile`), so
  # their text never meets the eval, which is why only the `--arg cmd` handlers
  # are affected, and why they are the later-added ones.
  #
  # This head does not write it: see the note at the five `REKOL_JQ_CMD` sites.
  REKOL_UQ_HEAD="\"\$(command -v rekol || echo "
  REKOL_UQ_FOOT=")\" "

  # `|| true` matters: under `set -e` a failing command substitution ABORTS the
  # install. A migration that cannot run must be skipped, never fatal — repairing
  # old hooks is a best-effort courtesy, not a precondition for installing.
  # (Caught by the uninstall suite: install died right here after an uninstall.)
  #
  # The invocation is passed with --arg, never interpolated into the program: it
  # contains `$(`, `'` and `|`, and every attempt to splice it in has produced a
  # different quoting bug.
  MIGRATED="$(
    jq --arg rekol "${REKOL_INVOCATION}" \
       --arg sq "${REKOL_SQ}" \
       --arg oldhead "${REKOL_OLD_HEAD}" \
       --arg oldfoot "${REKOL_OLD_FOOT}" \
       --arg uqhead "${REKOL_UQ_HEAD}" \
       --arg uqfoot "${REKOL_UQ_FOOT}" \
       --argjson owned "${REKOL_OWNED_HOOKS_JSON}" '
      # Every WHOLE-STRING rendering rekol has ever written for each handler.
      #
      # Two legacy invocations, both of which this installer produced:
      #   pre-#159      rekol <argtail>                        (unquoted, bare)
      #   #159 … #203   the quoted command -v form, with a recorded path
      #
      # and two tails, because Step 6.96 only began appending ` 2>/dev/null ||
      # true` in #183 — an install older than that stored the command without it,
      # and that form must still be recognised or the handler-presence checks see
      # a correctly-named hook and no-op on it forever.
      def forms:
        . as $e
        | ($e.pre // "") as $pre
        | ($e.suffix // " 2>/dev/null || true") as $suf
        | ($pre + "\"" + $rekol + "\" " + $e.argtail + $suf) as $new
        | [$suf, ""][]
        | . as $tail
        | {
            new: $new,
            # pre-#159: an exact string, no freedom at all.
            bare: ($pre + "rekol " + $e.argtail + $tail),
            # #159…#203: exact either side of the recorded path.
            head: ($pre + $oldhead),
            foot: ($oldfoot + $e.argtail + $tail),
            # The same, UNQUOTED (QA, 2026-11-07). Note the quoted head is this
            # head plus an apostrophe, so a quoted command also startswith this
            # one -- what keeps them apart is that the path extracted under this
            # form would then still carry its apostrophes, and the literal-path
            # allowlist below refuses those. The guard is what disambiguates,
            # not the order of the alternatives.
            uqhead: ($pre + $uqhead),
            uqfoot: ($uqfoot + $e.argtail + $tail)
          };

      # IS THIS A PATH WE WROTE, UNQUOTED? A positive allowlist of the one form
      # the renderer produces, by the same rule as Step 6.94 (product, #239):
      # an absolute path of LITERAL components. The renderer expands ${BIN_DIR}
      # in bash before writing, so the text on disk is always absolute and plain.
      #
      # Unquoted means the shell will expand it, so anything but literal
      # characters changes what runs: `echo $(curl x)/rekol` is not ours and must
      # be left exactly alone. The quoted form can afford to be permissive -- the
      # quotes protect it -- and that is why these two forms get different guards
      # rather than one shared one.
      #
      # THE FIRST CLASS WAS TOO NARROW, and the fix is measured rather than
      # reasoned (review + product, 2026-11-08). It allowed only
      # `[A-Za-z0-9._-]`, so a command recording `/opt/rekol@2/bin/rekol` or
      # `/Users/John Smith/bin/rekol` was refused and LEFT PATH-FIRST -- the bug
      # this step exists to fix, on a bin dir the installer will happily write,
      # since `--bin-dir` takes any path and a spaced home is ordinary on macOS.
      #
      # Each character was EXECUTED inside this very substitution,
      # `out="$(command -v <missing> || echo <path>)"`, in bash, zsh, and zsh
      # with EXTENDED_GLOB:
      #   @ + , = % :        unchanged in all three -> accepted
      #   ONE space          unchanged in all three -> accepted (the capture is
      #                      double-quoted, so the hook as written really works;
      #                      it is merely PATH-first, and ours to repair)
      #   TWO spaces, a tab  collapse to one space in all three -> REFUSED: the
      #                      text we matched is not the text that ran
      #   ^ and #            fail under zsh EXTENDED_GLOB (`no matches found`),
      #                      and nothing here establishes which shell runs a hook
      #                      command, so they stay refused (product)
      #   *                  fails under zsh
      #   )                  mangles the substitution everywhere
      #   ~                  measured inert mid-path, left out anyway (product)
      # The path must also END in the binary this installer records, so a
      # substitution naming something else is not claimed.
      #
      # The whole table lives in `test_install.bats::"the unquoted literal-path
      # allowlist ..."`, which runs THIS def through jq rather than restating the
      # pattern, and is revert-proved against both the old class and a version
      # with the consecutive-space clause removed.
      def is_our_literal_path($p):
        ($p | test("^(/[A-Za-z0-9._@+,=%: -]+)+/rekol$"))
        and (($p | test("  ")) | not);

      # Does this command equal one of those renderings? The recorded path is the
      # only part allowed to vary, and it is read by SPLITTING on the literal text
      # either side of it rather than by a pattern — so a path containing `)` or a
      # shell metacharacter is handled, and a path containing an apostrophe is
      # refused
      # because the renderer that wrote these did not escape it, so such a command
      # was never one of ours -- that breakage is #222, and an unparseable hook
      # is not something this step can repair by guessing.
      def upgraded($forms):
        . as $c
        | (first(
            $forms[]
            # Bound to variables, not read as `.head`: inside the slice below the
            # input is the COMMAND, so `.head` there indexes a string and jq dies
            # with "Cannot index string with string".
            | .head as $h | .foot as $f | .bare as $bare | .new as $new
            | .uqhead as $uh | .uqfoot as $uf
            | select(
                ($c == $bare)
                or (($c | startswith($h))
                    and ($c | endswith($f))
                    and (($c | length) > (($h | length) + ($f | length)))
                    and (($c[($h | length):(($c | length) - ($f | length))]) as $path
                         | ($path | length) > 0 and ($path | contains($sq) | not)))
                or (($c | startswith($uh))
                    and ($c | endswith($uf))
                    and (($c | length) > (($uh | length) + ($uf | length)))
                    and (($c[($uh | length):(($c | length) - ($uf | length))]) as $path
                         | is_our_literal_path($path)))
              )
            | $new
          ) // $c);

      [$owned[] | forms] as $forms
      # Type-guard every level. `(.hooks // {}) |= ...` LOOKS safe but throws
      # "Invalid path expression" when .hooks is absent entirely — which is
      # exactly the post-uninstall shape ({} or {"env":...}), and combined with
      # set -e that aborted the whole install. Null/!array values are skipped
      # rather than iterated.
      | if (.hooks | type) == "object" then
          .hooks |= with_entries(
            .value |= (if type == "array" then map(
              if (.hooks? | type) == "array" then
                .hooks |= map(
                  if (.command? // "") != "" then
                    .command |= upgraded($forms)
                  else . end)
              else . end) else . end)
          )
        else . end
    ' "${SETTINGS_JSON}" 2>/dev/null || true
  )"
  # printf '%s\n', not '%s': command substitution strips the trailing newline
  # while `jq .` emits one, so comparing them raw ALWAYS differed — the migration
  # then rewrote settings.json and wrote a fresh .bak on every single run.
  if [[ -n "$MIGRATED" ]] && ! diff -q <(printf '%s\n' "$MIGRATED") <(jq '.' "${SETTINGS_JSON}") >/dev/null 2>&1; then
    local_settings_mig_backup="${SETTINGS_JSON}.bak-159-${TS}"
    run "cp '${SETTINGS_JSON}' '${local_settings_mig_backup}'"
    log_journal "BACKED-UP ${SETTINGS_JSON} -> ${local_settings_mig_backup}"
    local_tmp="${SETTINGS_JSON}.tmp.$$"
    printf '%s\n' "$MIGRATED" > "${local_tmp}"
    if jq -e . "${local_tmp}" >/dev/null 2>&1; then
      run "mv '${local_tmp}' '${SETTINGS_JSON}'"
      log_journal "MIGRATED rekol hook commands in ${SETTINGS_JSON} (#159, #203)"
      say "repaired existing hooks that could resolve the wrong rekol"
    else
      rm -f "${local_tmp}"
      say "hook migration produced invalid JSON — left settings.json untouched" >&2
    fi
  fi

  # OUTSIDE the "we changed something" branch. Inside it, this reported nothing
  # on the case that matters most — a settings.json holding ONLY commands we do
  # not own, where the migration correctly changes nothing and the user most
  # needs to be told what was skipped. A message whose absence is
  # indistinguishable from success is the defect this project keeps shipping.
  #
  # OCCURRENCES, not lines. `grep -c` counts matching LINES, and a settings.json
  # that jq has formatted puts every command on its own line only by accident —
  # two old-form invocations inside one command counted as one.
  local_skipped="$(
    jq '[ .. | objects | .command? // empty
          | ((. / "command -v rekol || echo") | length - 1) ] | add // 0' \
       "${SETTINGS_JSON}" 2>/dev/null || printf 0
  )"
  local_skipped="${local_skipped:-0}"
  if [[ "${local_skipped}" -gt 0 ]]; then
    # The claim here is deliberately narrow: THIS STEP left them alone. An
    # earlier version of this message said "rekol does not rewrite what it
    # does not own", which the same install then falsified — Step 6.96's
    # soft-fail pass appends ` 2>/dev/null || true` to any command whose text
    # merely mentions rekol, so a preserved command does NOT come back
    # byte-identical (QA's F9, #235). Printing a guarantee the next step
    # breaks is worse than printing nothing, so this says only what is true
    # and names the gap.
    say "left ${local_skipped} occurrence(s) of the old 'command -v rekol' text alone:"
    say "  they do not match any hook command rekol writes (a literal string, an"
    say "  option rekol does not pass, a handler rekol does not own, or your own"
    say "  command), so this migration step did not rewrite them."
    say "  KNOWN GAP (#235): a later step still appends ' 2>/dev/null || true'"
    say "  to any command whose text mentions rekol, so such a command is not"
    say "  left byte-identical, and a BLOCKING hook of yours would stop"
    say "  blocking. Check ${SETTINGS_JSON} if you have one."
    say "  If one of them IS meant to be a rekol hook, update it by hand."
    log_journal "PRESERVED ${local_skipped} non-owned old-form occurrence(s) in ${SETTINGS_JSON} (see #235)"
  fi
fi

# =============================================================================
# Step 6.96 — every rekol hook must be SOFT-FAIL, and de-duplicate handlers
# =============================================================================
# A hook that exits non-zero can fail its EVENT. For UserPromptSubmit that means
# the user cannot submit a prompt at all — rekol locking someone out of Claude
# Code, which is the worst failure this tool has. It happened: `_hook
# time-context` shipped without a `|| true`, so any command-level failure (a
# missing binary, a deleted venv, exit 127) blocked the session.
#
# cli_hooks.py documents the contract four times ("a hook must never break the
# session injection") and every handler catches broadly to honour it — but that
# only guards exceptions INSIDE the handler. If the COMMAND fails, the shell
# returns non-zero and Python never runs. The contract was enforced on one side
# of the boundary only.
#
# Also collapses duplicate auto-reindex handlers. #176 changed the rendered path
# from $HOME/... to the resolved TOOLS_HOME while Step 7B's idempotency still
# matched the old string, so a reinstall APPENDED a second handler instead of
# upgrading in place — re-indexing twice on every Write/Edit. Exactly the
# failure #159's migration exists to prevent, reintroduced by changing command
# text without extending that migration.

if [[ "$DO_HOOK" == "1" ]] && [[ -f "${SETTINGS_JSON}" ]] && command -v jq >/dev/null 2>&1; then
  # OWNERSHIP BY WHOLE-COMMAND EQUALITY (QA's F9 #235; product, 2026-11-07).
  #
  # This predicate started as `test("rekol|REKOL")` — any command MENTIONING
  # rekol. So a user's own hook got ` 2>/dev/null || true` appended, and that is
  # not cosmetic: `|| true` forces exit 0 and `2>/dev/null` discards stderr,
  # which is how Claude Code receives a block reason. A BLOCKING hook of theirs
  # silently stopped blocking after any install. In install.sh since #183, so
  # released.
  #
  # My first fix anchored a regex at the start of the command. Product ran it and
  # it was wrong in BOTH directions:
  #
  #   missed ours      `@TOOLS_HOME@/hooks/auto-reindex.sh …` (starts with a
  #                    path) and SessionEnd's `if [ -n "${REKOL_HOME:-…` — so a
  #                    user with no hooks of their own was told we left theirs
  #                    alone
  #   claimed theirs   `rekol _hook x && my-gate`, and
  #                    `"$(my-wrapper)" --check "_hook foo"` — the anchor held,
  #                    but the subcommand test was an unanchored substring, so
  #                    #235 all over again
  #
  # A pattern cannot express "we wrote this". So, the same standard as #203:
  # a command is ours only when the WHOLE string equals one the installer is
  # about to write. That set is built in Step 6.94 from the rendered snippets
  # themselves plus the handler allowlist — one definition, derived from the
  # renderer, driving both the softener and the de-duplication below.
  #
  # WITH AND WITHOUT the soft-fail tail. The reason used to be that Step 6.95
  # rewrote a bare invocation without adding the tail; since #221 its `forms.new`
  # carries the suffix, so an upgraded hook arrives here already tailed. The
  # matching stays because 6.95 is not the only way a hook gets here: one it does
  # not recognise — any form outside the allowlist — is left exactly as the user
  # has it, which for an install older than #183 means no tail at all. Matching
  # only the tailed form would leave such a hook unsoftened forever.
  #
  SOFTEN_PROG="${REKOL_OWNERSHIP_JQ}"'
    def is_ours: (.command? // "") as $c | command_is_ours($c);
    def soften:
      if is_ours
      then if (.command | test("\\|\\| true$")) then .            # already guarded
           elif (.command | test("&[[:space:]]*$")) then .          # async: returns 0 already
           else .command += " 2>/dev/null || true" end
      else . end;
    def soften_event:
      if type == "array" then map(if (.hooks? | type) == "array"
                                  then .hooks |= map(soften) else . end)
      else . end;
    # REMOVE THE DUPLICATE HANDLER, NOT THE BLOCK AROUND IT (Codex, product
    # ruling). This dropped whole later PostToolUse blocks whose text contained
    # `auto-reindex.sh`, so a hook of YOURS sharing such a block was
    # DELETED -- worse than the softening #235 is about, since softening is
    # recoverable from the backup, and deleting something we never owned is
    # not. Keyed on the same ownership predicate as the softener, so it can only
    # ever remove a command this installer wrote.
    #
    # A block left with no hooks at all is dropped, because an empty block is
    # debris; a block with anything else in it is kept exactly as it is.
    def dedupe_autoreindex:
      if type == "array" then
        reduce .[] as $blk ({keep: [], seen: false};
          ($blk.hooks // []) as $hs
          | [ $hs[] | select(is_our_reindex_script(.command? // "")) ] as $ours
          | (if (.seen and (($ours | length) > 0))
             then ($blk | .hooks = [ $hs[] | select(is_our_reindex_script(.command? // "") | not) ])
             else $blk end) as $kept
          | { keep: (.keep + (if (($kept.hooks // []) | length) > 0 then [$kept] else [] end)),
              seen: (.seen or (($ours | length) > 0)) })
        | .keep
      else . end;
    if (.hooks | type) == "object"
    then .hooks |= with_entries(.value |= soften_event)
         | if (.hooks.PostToolUse | type) == "array"
           then .hooks.PostToolUse |= dedupe_autoreindex else . end
    else . end'

  SOFTENED="$(jq --argjson own "${REKOL_OWN_COMMANDS_JSON}" \
                 "${SOFTEN_PROG}" "${SETTINGS_JSON}" 2>/dev/null || true)"
  if [[ -z "$SOFTENED" ]]; then
    say "could not evaluate the hook soft-fail migration — leaving ${SETTINGS_JSON} untouched"
  elif ! diff -q <(printf '%s\n' "$SOFTENED") <(jq '.' "${SETTINGS_JSON}") >/dev/null 2>&1; then
    local_soften_backup="${SETTINGS_JSON}.bak-softfail-${TS}"
    run "cp '${SETTINGS_JSON}' '${local_soften_backup}'"
    log_journal "BACKED-UP ${SETTINGS_JSON} -> ${local_soften_backup}"
    if [[ "$DRY_RUN" == "1" ]]; then
      say "DRY-RUN: make every rekol hook soft-fail + de-duplicate handlers"
    else
      local_tmp="${SETTINGS_JSON}.tmp.$$"
      printf '%s\n' "$SOFTENED" > "${local_tmp}" && mv "${local_tmp}" "${SETTINGS_JSON}"
      log_journal "MIGRATED rekol hooks to soft-fail + de-duplicated handlers in ${SETTINGS_JSON}"
      say "made rekol's own hooks soft-fail (a failing rekol hook can no longer block a session)"
    fi
  else
    say "rekol hooks already soft-fail and de-duplicated — no-op"
  fi

fi

# =============================================================================
# Step 7 — SessionStart hook merge into ~/.claude/settings.json
# =============================================================================

if [[ "$DO_HOOK" == "1" ]]; then
  run "mkdir -p '$(dirname "${SETTINGS_JSON}")'"

  if [[ ! -f "${SETTINGS_JSON}" ]]; then
    run "printf '{}' > '${SETTINGS_JSON}'"
    log_journal "CREATED ${SETTINGS_JSON}"
  fi

  # Always back up settings.json before mutating it
  local_settings_backup="${SETTINGS_JSON}.bak-${TS}"
  run "cp '${SETTINGS_JSON}' '${local_settings_backup}'"
  log_journal "BACKED-UP ${SETTINGS_JSON} -> ${local_settings_backup}"

  SNIPPET="${RENDERED_HOOK_DIR}/sessionstart-snippet.json"

  if ! command -v jq >/dev/null 2>&1; then
    say "jq not found; printing hook snippet — merge manually into ${SETTINGS_JSON}"
    cat "${SNIPPET}"
  else
    # Classify add / current / upgrade by a STABLE SUBSTRING, then rewrite in
    # place — the Step 7D pattern (#135). Exact-match idempotency was a latent
    # bug: the memory-loader command has gained content over time (the
    # session-confidence tail), so an older install no longer matches it
    # exactly, reads as ABSENT, and gets a SECOND memory-loader appended —
    # cat'ing REKOL.md into every session twice. Verified against a real install
    # predating that change. Matching on the stable `REKOL.md` marker instead
    # means an older variant is recognised and UPGRADED, not duplicated.
    SS_STATE="$(
      jq -r --slurpfile snip "${SNIPPET}" '
        ($snip[0].hooks.SessionStart[0].hooks[0].command) as $cmd
        | [ (.hooks.SessionStart // [])[] | (.hooks // [])[]
            | select(((.command // "") | contains("REKOL.md"))
                     and ((.command // "") | contains("REKOL_HOME:-"))) ] as $loaders
        | if ($loaders | length) == 0 then "absent"
          elif ($loaders | all(.command == $cmd)) then "current"
          else "upgrade" end
      ' "${SETTINGS_JSON}" 2>/dev/null || printf 'absent'
    )"

    case "$SS_STATE" in
      current)
        say "SessionStart hook already present — no-op" ;;
      upgrade)
        local_tmp="${SETTINGS_JSON}.tmp.$$"
        if [[ "$DRY_RUN" == "1" ]]; then
          say "DRY-RUN: upgrade existing SessionStart memory-loader in place"
        else
          jq --slurpfile snip "${SNIPPET}" '
            ($snip[0].hooks.SessionStart[0].hooks[0].command) as $cmd
            | (.hooks.SessionStart) |= map(
                (.hooks // []) |= map(
                  if (((.command // "") | contains("REKOL.md"))
                      and ((.command // "") | contains("REKOL_HOME:-")))
                  then .command = $cmd else . end))
          ' "${SETTINGS_JSON}" > "${local_tmp}" && mv "${local_tmp}" "${SETTINGS_JSON}"
        fi
        log_journal "UPGRADED SessionStart memory-loader in place in ${SETTINGS_JSON}"
        say "upgraded the existing SessionStart hook in place (no duplicate)" ;;
      *)
        local_tmp="${SETTINGS_JSON}.tmp.$$"
        run "jq --slurpfile snip '${SNIPPET}' \
          '.hooks.SessionStart = ((.hooks.SessionStart // []) + \$snip[0].hooks.SessionStart)' \
          '${SETTINGS_JSON}' > '${local_tmp}' && mv '${local_tmp}' '${SETTINGS_JSON}'"
        log_journal "MERGED SessionStart hook into ${SETTINGS_JSON}" ;;
    esac
  fi
fi

# =============================================================================
# Step 7B — SessionStart invisible-files coverage banner (#123 part 2)
# =============================================================================
# `rekol _hook session-coverage` prints a one-line warning at session start when
# memory files were rejected at index time and are thus invisible to search. It
# is installed as its OWN SessionStart handler so it never touches the delicate
# memory-loader command in Step 7 (whose exact-match idempotency must stay
# intact). Existing installs — whose memory-loader Step 7 already matched and
# no-op'd — get the banner here. Idempotent: no-op when any SessionStart command
# already invokes it.

if [[ "$DO_HOOK" == "1" ]] && command -v jq >/dev/null 2>&1; then
  # PATH-independent (#159). This wrote a bare `rekol`, which exits 127 in a
  # non-interactive hook shell — and this branch only runs for EXISTING installs,
  # the exact population the fix is for. Step 7G had the same bug; three siblings
  # were missed on the first pass.
  COV_CMD="${REKOL_INVOCATION_QUOTED} _hook session-coverage 2>/dev/null || true"
  HAS_COV="$(
    jq '
      (.hooks.SessionStart // []) as $cur
      | any($cur[]; (.hooks // []) | any(.command // "" | contains("_hook session-coverage")))
    ' "${SETTINGS_JSON}" 2>/dev/null || printf 'false'
  )"

  if [[ "$HAS_COV" == "true" ]]; then
    say "SessionStart coverage banner already present — no-op"
  else
    local_tmp="${SETTINGS_JSON}.tmp.$$"
    # The command is handed to `jq` through a VARIABLE, not interpolated into the
    # eval'd string. `run` is `eval "$@"`, and the invocation itself contains
    # single quotes, so embedding it inside '...' splits it apart and whatever
    # shell operators land outside the quoted pieces become live. Passing by
    # variable removes that class of problem and is worth keeping on its own.
    #
    # It was NOT, however, the cause of the 18 hook-test failures, which an
    # earlier version of this comment claimed. A container run disproved that:
    # `eval` of this exact invocation returned 0 on bash 3.2 AND 5.2. The real
    # cause was bash 5.2's `patsub_replacement`, which expands an unescaped `&`
    # in `${var//pat/rep}` to the matched text — which is why
    # `shopt -u patsub_replacement` now sits next to `set -euo pipefail`.
    # PASSED BY VARIABLE NAME, AND IT MUST STAY THAT WAY (#221, 2026-11-07).
    # `run()` evals its argument, so interpolating the command as
    # `--arg cmd '${CMD}'` lets eval's quote removal strip the apostrophes
    # inside `echo '<path>'` — which is how every release from v0.5.2 to
    # v0.5.13 writes the PATH-first unquoted form when it adds a handler.
    # `"$REKOL_JQ_CMD"` expands inside double quotes at eval time and the
    # value is used verbatim, so the quotes survive. bfcd3a9 introduced this
    # shape for the unrelated bash-5.2 patsub_replacement fix, so the fix was
    # incidental, so what pins it is the source guard in test_install.bats
    # ("no hook command is interpolated into a run() string") plus QA's real
    # tag-to-tag upgrade run. There is NO v0.5.5 -> HEAD upgrade test in this
    # repo: I wrote one, it could not reproduce the bug (on a fresh
    # settings.json the snippet merge adds these handlers before the
    # add-handler step, so that step no-ops), and I removed it rather than ship
    # a fixture that proves nothing. Five earlier copies of this comment
    # claimed that test existed (Codex, 2026-11-07).
    # Do not inline this variable back into the jq string.
    REKOL_JQ_CMD="${COV_CMD}"
    run "jq --arg cmd \"\$REKOL_JQ_CMD\" \
      '.hooks.SessionStart = ((.hooks.SessionStart // []) + [{matcher:\"\",hooks:[{type:\"command\",command:\$cmd}]}])' \
      '${SETTINGS_JSON}' > '${local_tmp}' && mv '${local_tmp}' '${SETTINGS_JSON}'"
    log_journal "ADDED SessionStart coverage banner to ${SETTINGS_JSON}"
  fi
fi

# =============================================================================
# Step 7C — SessionStart cross-session task injection (#113)
# =============================================================================
# `rekol _hook session-tasks` surfaces open/in_progress tasks from
# $REKOL_HOME/tasks/ at session start, so a fresh session inherits unfinished
# work. Same shape as Step 7B: its OWN handler (never touches the memory-loader
# command), added idempotently — no-op when already wired.

if [[ "$DO_HOOK" == "1" ]] && command -v jq >/dev/null 2>&1; then
  # PATH-independent (#159). This wrote a bare `rekol`, which exits 127 in a
  # non-interactive hook shell — and this branch only runs for EXISTING installs,
  # the exact population the fix is for. Step 7G had the same bug; three siblings
  # were missed on the first pass.
  TASKS_CMD="${REKOL_INVOCATION_QUOTED} _hook session-tasks 2>/dev/null || true"
  HAS_TASKS="$(
    jq '
      (.hooks.SessionStart // []) as $cur
      | any($cur[]; (.hooks // []) | any(.command // "" | contains("_hook session-tasks")))
    ' "${SETTINGS_JSON}" 2>/dev/null || printf 'false'
  )"

  if [[ "$HAS_TASKS" == "true" ]]; then
    say "SessionStart task injection already present — no-op"
  else
    local_tmp="${SETTINGS_JSON}.tmp.$$"
    # The command is handed to `jq` through a VARIABLE, not interpolated into the
    # eval'd string. `run` is `eval "$@"`, and the invocation itself contains
    # single quotes, so embedding it inside '...' splits it apart and whatever
    # shell operators land outside the quoted pieces become live. Passing by
    # variable removes that class of problem and is worth keeping on its own.
    #
    # It was NOT, however, the cause of the 18 hook-test failures, which an
    # earlier version of this comment claimed. A container run disproved that:
    # `eval` of this exact invocation returned 0 on bash 3.2 AND 5.2. The real
    # cause was bash 5.2's `patsub_replacement`, which expands an unescaped `&`
    # in `${var//pat/rep}` to the matched text — which is why
    # `shopt -u patsub_replacement` now sits next to `set -euo pipefail`.
    # PASSED BY VARIABLE NAME, AND IT MUST STAY THAT WAY (#221, 2026-11-07).
    # `run()` evals its argument, so interpolating the command as
    # `--arg cmd '${CMD}'` lets eval's quote removal strip the apostrophes
    # inside `echo '<path>'` — which is how every release from v0.5.2 to
    # v0.5.13 writes the PATH-first unquoted form when it adds a handler.
    # `"$REKOL_JQ_CMD"` expands inside double quotes at eval time and the
    # value is used verbatim, so the quotes survive. bfcd3a9 introduced this
    # shape for the unrelated bash-5.2 patsub_replacement fix, so the fix was
    # incidental, so what pins it is the source guard in test_install.bats
    # ("no hook command is interpolated into a run() string") plus QA's real
    # tag-to-tag upgrade run. There is NO v0.5.5 -> HEAD upgrade test in this
    # repo: I wrote one, it could not reproduce the bug (on a fresh
    # settings.json the snippet merge adds these handlers before the
    # add-handler step, so that step no-ops), and I removed it rather than ship
    # a fixture that proves nothing. Five earlier copies of this comment
    # claimed that test existed (Codex, 2026-11-07).
    # Do not inline this variable back into the jq string.
    REKOL_JQ_CMD="${TASKS_CMD}"
    run "jq --arg cmd \"\$REKOL_JQ_CMD\" \
      '.hooks.SessionStart = ((.hooks.SessionStart // []) + [{matcher:\"\",hooks:[{type:\"command\",command:\$cmd}]}])' \
      '${SETTINGS_JSON}' > '${local_tmp}' && mv '${local_tmp}' '${SETTINGS_JSON}'"
    log_journal "ADDED SessionStart task injection to ${SETTINGS_JSON}"
  fi
fi

# =============================================================================
# Step 7H — SessionStart update-availability check (#27)
# =============================================================================
# `rekol _hook update-check` announces a newer release, but ONLY when the release
# is marked high/critical — an unmarked release says nothing at all. Silence is
# the default on purpose: the loud tier only stays meaningful if the quiet one
# exists, and a channel that speaks every session is one people learn to skip.
#
# Throttled to one network call per day, hard-bounded, and silent on every
# failure path, so an offline machine costs nothing visible. Opt out entirely
# with `update_check: false` in rekol.config.yaml.
#
# Its own handler, added idempotently, never appended to the memory-loader
# command (Step 7's idempotency keys on that command's exact text).

if [[ "$DO_HOOK" == "1" ]] && command -v jq >/dev/null 2>&1; then
  UPDATE_CMD="${REKOL_INVOCATION_QUOTED} _hook update-check 2>/dev/null || true"
  HAS_UPDATE="$(
    jq '
      (.hooks.SessionStart // []) as $cur
      | any($cur[]; (.hooks // []) | any(.command // "" | contains("_hook update-check")))
    ' "${SETTINGS_JSON}" 2>/dev/null || printf 'false'
  )"

  if [[ "$HAS_UPDATE" == "true" ]]; then
    say "SessionStart update check already present — no-op"
  else
    local_tmp="${SETTINGS_JSON}.tmp.$$"
    # The command is handed to `jq` through a VARIABLE, not interpolated into the
    # eval'd string. `run` is `eval "$@"`, and the invocation itself contains
    # single quotes, so embedding it inside '...' splits it apart and whatever
    # shell operators land outside the quoted pieces become live. Passing by
    # variable removes that class of problem and is worth keeping on its own.
    #
    # It was NOT, however, the cause of the 18 hook-test failures, which an
    # earlier version of this comment claimed. A container run disproved that:
    # `eval` of this exact invocation returned 0 on bash 3.2 AND 5.2. The real
    # cause was bash 5.2's `patsub_replacement`, which expands an unescaped `&`
    # in `${var//pat/rep}` to the matched text — which is why
    # `shopt -u patsub_replacement` now sits next to `set -euo pipefail`.
    # PASSED BY VARIABLE NAME, AND IT MUST STAY THAT WAY (#221, 2026-11-07).
    # `run()` evals its argument, so interpolating the command as
    # `--arg cmd '${CMD}'` lets eval's quote removal strip the apostrophes
    # inside `echo '<path>'` — which is how every release from v0.5.2 to
    # v0.5.13 writes the PATH-first unquoted form when it adds a handler.
    # `"$REKOL_JQ_CMD"` expands inside double quotes at eval time and the
    # value is used verbatim, so the quotes survive. bfcd3a9 introduced this
    # shape for the unrelated bash-5.2 patsub_replacement fix, so the fix was
    # incidental, so what pins it is the source guard in test_install.bats
    # ("no hook command is interpolated into a run() string") plus QA's real
    # tag-to-tag upgrade run. There is NO v0.5.5 -> HEAD upgrade test in this
    # repo: I wrote one, it could not reproduce the bug (on a fresh
    # settings.json the snippet merge adds these handlers before the
    # add-handler step, so that step no-ops), and I removed it rather than ship
    # a fixture that proves nothing. Five earlier copies of this comment
    # claimed that test existed (Codex, 2026-11-07).
    # Do not inline this variable back into the jq string.
    REKOL_JQ_CMD="${UPDATE_CMD}"
    run "jq --arg cmd \"\$REKOL_JQ_CMD\" \
      '.hooks.SessionStart = ((.hooks.SessionStart // []) + [{matcher:\"\",hooks:[{type:\"command\",command:\$cmd}]}])' \
      '${SETTINGS_JSON}' > '${local_tmp}' && mv '${local_tmp}' '${SETTINGS_JSON}'"
    log_journal "ADDED SessionStart update check to ${SETTINGS_JSON}"
  fi
fi

# =============================================================================
# Step 7A — strip the deprecated SessionStart ingest-nudge handler
# =============================================================================
# An earlier rekol version wired a `rekol _hook session-start-nudge` handler into
# the SessionStart block. Onboarding is now pull-only (the user asks the agent to
# set up memory), so that auto-nudge was removed. The code revert leaves the
# handler already wired on existing machines, so (re-)install must actively strip
# it: drop any SessionStart handler whose command contains `session-start-nudge`,
# leave every other handler intact, and prune entries left with no handlers.
# Idempotent — a no-op when no nudge handler is present.

if [[ "$DO_HOOK" == "1" ]] && command -v jq >/dev/null 2>&1; then
  HAS_SS_NUDGE="$(
    jq '[.hooks.SessionStart[]?.hooks[]?.command] | any(. | contains("session-start-nudge"))' \
      "${SETTINGS_JSON}" 2>/dev/null || printf 'false'
  )"
  if [[ "$HAS_SS_NUDGE" != "true" ]]; then
    say "no deprecated SessionStart ingest-nudge handler to remove — no-op"
  else
    local_settings_ssnudge_backup="${SETTINGS_JSON}.bak-ssnudge-${TS}"
    run "cp '${SETTINGS_JSON}' '${local_settings_ssnudge_backup}'"
    log_journal "BACKED-UP ${SETTINGS_JSON} -> ${local_settings_ssnudge_backup}"
    local_tmp="${SETTINGS_JSON}.tmp.$$"
    run "jq '.hooks.SessionStart = [
        .hooks.SessionStart[]?
        | .hooks = [.hooks[]? | select((.command // \"\") | contains(\"session-start-nudge\") | not)]
        | select((.hooks | length) > 0)
      ]' '${SETTINGS_JSON}' > '${local_tmp}' && mv '${local_tmp}' '${SETTINGS_JSON}'"
    log_journal "REMOVED deprecated SessionStart ingest-nudge handler from ${SETTINGS_JSON}"
    say "removed deprecated SessionStart ingest-nudge handler from ${SETTINGS_JSON}"
  fi
fi

# =============================================================================
# Step 7.5 — REKOL_HOME into ~/.claude/settings.json env block
# =============================================================================
# Claude Code sessions do NOT source your shell rc, so the shell-level REKOL_HOME
# export from Step 4 isn't visible to the SessionStart hook subshell or to the
# Bash tool.  Empirically verified: only settings.json's `env` block propagates
# to subprocess shells — settings.local.json's `env` block does NOT.  Without
# this step the SessionStart hook prints "$REKOL_HOME not configured" and the
# entire memory system is dark.  Idempotent: if the key is already set to the
# current value, no-op.

if [[ "$DO_SETTINGS_ENV" == "1" ]]; then
  if ! command -v jq >/dev/null 2>&1; then
    say "jq not found; skipping Claude settings.json env update — add env.REKOL_HOME manually"
  else
    # EVERY key must match, or we rewrite.
    #
    # REKOL_TOOLS_HOME: the `rekol` shim resolves its venv from it, defaulting to
    # $HOME/.local/share/rekol (bin/rekol:6) — so with `--tools-home /custom`
    # EVERY hook died with "rekol venv not found" even though the hook command
    # itself was a correct absolute path to the shim (#170).
    #
    # REKOL_INDEX_DIR / REKOL_ARCHIVE_DIR: the index location depends on
    # XDG_CACHE_HOME and the archive on XDG_DATA_HOME (config.py), and neither
    # reaches a hook — only this env block does. A user with XDG_CACHE_HOME
    # exported from .zshrc therefore got TWO indexes: interactive `rekol search`
    # read one, while every hook (SessionEnd session-index, auto-reindex,
    # session-coverage) wrote the other. Transcripts went into the index nobody
    # searched, search silently returned nothing, and `doctor` — running in the
    # user's shell — printed the shell's path and "index is healthy" (#164).
    #
    # Pinning the ALREADY-RESOLVED absolute paths kills the class rather than the
    # instance: there is nothing left for a hook to resolve differently, and the
    # XDG variables need not be propagated at all because their effect is already
    # baked into these values. Same move as the launchd plist fix in #143.
    HAS_REKOL_HOME="$(
      jq --arg want "${RESOLVED_HOME}" --arg wantth "${TOOLS_HOME}" \
         --arg wantidx "${INDEX_DIR}" --arg wantarc "${ARCHIVE_DIR_RESOLVED}" \
        '((.env.REKOL_HOME // "") == $want)
         and ((.env.REKOL_TOOLS_HOME // "") == $wantth)
         and ((.env.REKOL_INDEX_DIR // "") == $wantidx)
         and (($wantarc == "") or ((.env.REKOL_ARCHIVE_DIR // "") == $wantarc))' \
        "${SETTINGS_JSON}" 2>/dev/null || printf 'false'
    )"

    if [[ "$HAS_REKOL_HOME" == "true" ]]; then
      say "rekol env keys already current in ${SETTINGS_JSON} — no-op"
    else
      # Independent backup before this step's mutation.  Step 7's earlier
      # backup of ${SETTINGS_JSON} reflects the file BEFORE the hook merge,
      # so it does not capture the post-hook state we are about to modify.
      local_settings_env_backup="${SETTINGS_JSON}.bak-env-${TS}"
      run "cp '${SETTINGS_JSON}' '${local_settings_env_backup}'"
      log_journal "BACKED-UP ${SETTINGS_JSON} -> ${local_settings_env_backup}"

      # `with_entries(select(.value != ""))` drops any value that failed to
      # resolve rather than writing an empty string: an empty REKOL_ARCHIVE_DIR
      # would be read back as "unset" by some callers and as "" by others, which
      # is a worse state than absent. INDEX_DIR cannot be empty here (Step 1
      # hard-fails on it); ARCHIVE_DIR_RESOLVED can be, so it is guarded.
      local_tmp="${SETTINGS_JSON}.tmp.$$"
      run "jq --arg val '${RESOLVED_HOME}' --arg th '${TOOLS_HOME}' \
        --arg idx '${INDEX_DIR}' --arg arc '${ARCHIVE_DIR_RESOLVED}' \
        '.env = ((.env // {}) + ({REKOL_HOME: \$val, REKOL_TOOLS_HOME: \$th,
                                  REKOL_INDEX_DIR: \$idx, REKOL_ARCHIVE_DIR: \$arc}
                                 | with_entries(select(.value != \"\"))))' \
        '${SETTINGS_JSON}' > '${local_tmp}' && mv '${local_tmp}' '${SETTINGS_JSON}'"
      log_journal "SET rekol env keys in ${SETTINGS_JSON} (HOME, TOOLS_HOME, INDEX_DIR, ARCHIVE_DIR)"
      say "added rekol env keys to ${SETTINGS_JSON} (home, tools, index, archive)"
    fi
  fi
fi

# =============================================================================
# Step 7B — Install auto-reindex hook script
# =============================================================================
# Symlinks the auto-reindex shell script into ${TOOLS_HOME}/hooks/ so the
# PostToolUse hook (Step 7C) can reference a stable path.  Symlink-back-to-repo
# mirrors the ~/bin shim pattern from Step 2 — edits to the script in the repo
# are picked up live with no reinstall.

run "mkdir -p '${TOOLS_HOME}/hooks'"

local_autoreindex_src="${COMPONENT_DIR}/hooks/auto-reindex.sh"
local_autoreindex_dst="${TOOLS_HOME}/hooks/auto-reindex.sh"

# Back up any pre-existing non-symlink at the destination (mirrors Step 2)
if [[ -e "$local_autoreindex_dst" ]] && [[ ! -L "$local_autoreindex_dst" ]]; then
  local_autoreindex_backup="${local_autoreindex_dst}.bak-${TS}"
  say "backing up existing ${local_autoreindex_dst} → ${local_autoreindex_backup}"
  run "mv '${local_autoreindex_dst}' '${local_autoreindex_backup}'"
  log_journal "BACKED-UP ${local_autoreindex_dst} -> ${local_autoreindex_backup}"
fi

run "ln -sf '${local_autoreindex_src}' '${local_autoreindex_dst}'"
log_journal "SYMLINK ${local_autoreindex_dst} -> ${local_autoreindex_src}"

# =============================================================================
# Step 7C — PostToolUse auto-reindex hook merge into settings.json
# =============================================================================
# Wires the auto-reindex script (Step 7B) into Claude Code's PostToolUse event
# with matcher "Write|Edit|MultiEdit".  Every time the agent edits a file under
# $REKOL_HOME, the script fires `rekol index update` asynchronously so the
# vector DB stays in sync without per-edit latency.
#
# Idempotency: skips the merge if the exact command is already present in any
# existing PostToolUse hook entry (same pattern as Step 7).

if [[ "$DO_HOOK" == "1" ]]; then
  SNIPPET_PTU="${RENDERED_HOOK_DIR}/posttooluse-snippet.json"

  if ! command -v jq >/dev/null 2>&1; then
    say "jq not found; printing PostToolUse snippet — merge manually into ${SETTINGS_JSON}"
    cat "${SNIPPET_PTU}"
  else
    # State of the existing PostToolUse wiring for our command:
    #   absent  — command not wired at all                    → append the snippet
    #   stale   — command wired but matcher lacks MultiEdit    → upgrade matcher
    #   current — command wired with a MultiEdit matcher       → no-op
    # The old check keyed ONLY on the command, so a re-install was a no-op for any
    # user who already had the pre-MultiEdit "Write|Edit" matcher — the MultiEdit
    # coverage fix never reached them. Detect the stale matcher and repair it.
    PTU_STATE="$(
      jq -r --slurpfile snip "${SNIPPET_PTU}" '
        (.hooks.PostToolUse // []) as $cur
        | ($snip[0].hooks.PostToolUse[0].hooks[0].command) as $cmd
        | [ $cur[] | select(.hooks // [] | any((.command // "") | test("auto-reindex[.]sh"))) ] as $matching
        | if ($matching | length) == 0 then "absent"
          elif ($matching | any((.matcher // "") | contains("MultiEdit") | not)) then "stale"
          elif ($matching | any((.hooks // []) | any(.command != $cmd))) then "stale"
          else "current" end
      ' "${SETTINGS_JSON}" 2>/dev/null || printf 'absent'
    )"

    if [[ "$PTU_STATE" == "current" ]]; then
      say "PostToolUse auto-reindex hook already present — no-op"
    else
      # Independent backup for this step (Step 7's backup predates the env
      # mutation in Step 7.5 and would not reflect post-7.5 state)
      local_settings_ptu_backup="${SETTINGS_JSON}.bak-ptu-${TS}"
      run "cp '${SETTINGS_JSON}' '${local_settings_ptu_backup}'"
      log_journal "BACKED-UP ${SETTINGS_JSON} -> ${local_settings_ptu_backup}"

      local_tmp="${SETTINGS_JSON}.tmp.$$"
      if [[ "$PTU_STATE" == "stale" ]]; then
        say "PostToolUse auto-reindex handler is outdated — upgrading in place"
        # Repair the COMMAND as well as the matcher. Detection now keys on the
        # marker, so a changed rendered path no longer appends a duplicate — but
        # without rewriting the command it would stay pointing at the old path
        # forever, which is how #176 left a handler aimed at a file that may not
        # exist. Upgrade in place, never append.
        run "jq --slurpfile snip '${SNIPPET_PTU}' \
          '(\$snip[0].hooks.PostToolUse[0].hooks[0].command) as \$cmd \
           | (\$snip[0].hooks.PostToolUse[0].matcher) as \$want \
           | .hooks.PostToolUse |= map(if (.hooks // [] | any((.command // \"\") | test(\"auto-reindex[.]sh\"))) \
                                       then .matcher = \$want \
                                            | .hooks |= map(if ((.command // \"\") | test(\"auto-reindex[.]sh\")) then .command = \$cmd else . end) \
                                       else . end)' \
          '${SETTINGS_JSON}' > '${local_tmp}' && mv '${local_tmp}' '${SETTINGS_JSON}'"
        log_journal "UPGRADED PostToolUse auto-reindex handler in ${SETTINGS_JSON}"
      else
        run "jq --slurpfile snip '${SNIPPET_PTU}' \
          '.hooks.PostToolUse = ((.hooks.PostToolUse // []) + \$snip[0].hooks.PostToolUse)' \
          '${SETTINGS_JSON}' > '${local_tmp}' && mv '${local_tmp}' '${SETTINGS_JSON}'"
        log_journal "MERGED PostToolUse auto-reindex hook into ${SETTINGS_JSON}"
      fi
    fi
  fi
fi

# =============================================================================
# Step 7D — SessionEnd transcript-index hook merge into settings.json
# =============================================================================
# Wires sessionend-snippet.json into Claude Code's SessionEnd event so that
# every time a session ends, `rekol session-index --incremental` reindexes the
# just-finished transcript (and the snippet's first handler prints a capture
# reminder).  This is what makes transcript memory CONTINUOUS + AUTOMATIC:
# without it, sessions only index when the user runs `rekol session-index` by
# hand.  Default-on under DO_HOOK (consistent with Steps 7 and 7C); --no-hook
# disables all hook wiring.
#
# Idempotency: skips the merge if the snippet's session-index command is already
# present in any existing SessionEnd hook entry. We key on the second handler
# (`rekol session-index ...`) rather than the first (the capture-reminder echo),
# because the reminder wording is the most likely thing to change between
# versions — keying on it would re-append the whole block (and a second
# session-index handler) after any reminder tweak.

if [[ "$DO_HOOK" == "1" ]]; then
  SNIPPET_SE="${RENDERED_HOOK_DIR}/sessionend-snippet.json"

  if ! command -v jq >/dev/null 2>&1; then
    say "jq not found; printing SessionEnd snippet — merge manually into ${SETTINGS_JSON}"
    cat "${SNIPPET_SE}"
  else
    # Classify the current state by matching the STABLE substring
    # `session-index --incremental` (NOT the exact command), so an older bare
    # handler is UPGRADED in place to the detached (`nohup ... &`) form rather than
    # a second session-index handler being appended on reinstall (#135).
    #   add     — no session-index handler present (fresh install)
    #   current — already the detached form (no-op)
    #   upgrade — an older bare handler exists; rewrite its command in place
    SE_STATE="$(
      jq --slurpfile snip "${SNIPPET_SE}" -r '
        ($snip[0].hooks.SessionEnd[0].hooks[1].command) as $new
        | [ .hooks.SessionEnd[]?.hooks[]?.command // empty
            | select(test("session-index --incremental")) ] as $found
        | if ($found | length) == 0 then "add"
          elif ($found | all(. == $new)) then "current"
          else "upgrade" end
      ' "${SETTINGS_JSON}" 2>/dev/null || printf 'add'
    )"

    if [[ "$SE_STATE" == "current" ]]; then
      say "SessionEnd transcript-index hook already present (detached) — no-op"
    elif [[ "$DRY_RUN" == "1" ]]; then
      say "DRY-RUN: ${SE_STATE} SessionEnd transcript-index hook in ${SETTINGS_JSON}"
    else
      # Independent backup for this step (earlier backups predate the 7.5/7C
      # mutations and would not reflect the current on-disk state).
      local_settings_se_backup="${SETTINGS_JSON}.bak-se-${TS}"
      cp "${SETTINGS_JSON}" "${local_settings_se_backup}"
      log_journal "BACKED-UP ${SETTINGS_JSON} -> ${local_settings_se_backup}"
      local_tmp="${SETTINGS_JSON}.tmp.$$"

      if [[ "$SE_STATE" == "upgrade" ]]; then
        # Rewrite any existing session-index handler's command to the detached form
        # IN PLACE — no duplicate handler.
        jq --slurpfile snip "${SNIPPET_SE}" '
          ($snip[0].hooks.SessionEnd[0].hooks[1].command) as $new
          | .hooks.SessionEnd |= map(.hooks |= map(
              if (.command // "" | test("session-index --incremental")) then .command = $new else . end))
        ' "${SETTINGS_JSON}" > "${local_tmp}" && mv "${local_tmp}" "${SETTINGS_JSON}"
        log_journal "UPGRADED SessionEnd transcript-index hook to detached form in ${SETTINGS_JSON}"
        say "upgraded SessionEnd transcript-index hook to the detached form in ${SETTINGS_JSON}"
      else
        # Fresh install — append the snippet's SessionEnd handlers.
        jq --slurpfile snip "${SNIPPET_SE}" '
          .hooks.SessionEnd = ((.hooks.SessionEnd // []) + $snip[0].hooks.SessionEnd)
        ' "${SETTINGS_JSON}" > "${local_tmp}" && mv "${local_tmp}" "${SETTINGS_JSON}"
        log_journal "MERGED SessionEnd transcript-index hook into ${SETTINGS_JSON}"
        say "added SessionEnd transcript-index hook to ${SETTINGS_JSON}"
      fi
    fi
  fi
fi

# =============================================================================
# Step 7E — UserPromptSubmit time-context hook merge into settings.json
# =============================================================================
# Wires userpromptsubmit-snippet.json so each turn gets an <env-time> block from
# REKOL's own hook (replacing the external mac_setup time component). Idempotency
# is keyed on the `rekol _hook time-context` command. Double-injection guard: if
# a legacy mac_setup inject-time-context.sh hook is still present we do NOT add a
# second injector and we warn — run the mac_setup uninstall, then re-run install.

if [[ "$DO_HOOK" == "1" ]]; then
  SNIPPET_UPS="${RENDERED_HOOK_DIR}/userpromptsubmit-snippet.json"

  if ! command -v jq >/dev/null 2>&1; then
    say "jq not found; printing UserPromptSubmit snippet — merge manually into ${SETTINGS_JSON}"
    cat "${SNIPPET_UPS}"
  else
    HAS_LEGACY_TIME="$(
      jq '[.hooks.UserPromptSubmit[]?.hooks[]?.command] | any(. | test("inject-time-context.sh"))' \
        "${SETTINGS_JSON}" 2>/dev/null || printf 'false'
    )"
    # Match the STABLE SUBCOMMAND, not the literal bare command. This detection
    # used to compare against the hardcoded string "rekol _hook time-context";
    # once Step 6.95 rewrites that to the PATH-independent form, an exact compare
    # stops matching, reads the hook as absent, and APPENDS a second
    # time-context — which then fires twice per prompt. Caught in test.
    HAS_REKOL_TIME="$(
      jq '[.hooks.UserPromptSubmit[]?.hooks[]?.command] | any(. | test("_hook time-context"))' \
        "${SETTINGS_JSON}" 2>/dev/null || printf 'false'
    )"

    if [[ "$HAS_LEGACY_TIME" == "true" ]]; then
      say "Legacy mac_setup time hook detected — rekol's time hook was NOT installed. Run the mac_setup uninstall, then re-run 'rekol install'."
    elif [[ "$HAS_REKOL_TIME" == "true" ]]; then
      say "UserPromptSubmit time-context hook already present — no-op"
    else
      local_settings_ups_backup="${SETTINGS_JSON}.bak-ups-${TS}"
      run "cp '${SETTINGS_JSON}' '${local_settings_ups_backup}'"
      log_journal "BACKED-UP ${SETTINGS_JSON} -> ${local_settings_ups_backup}"

      local_tmp="${SETTINGS_JSON}.tmp.$$"
      run "jq --slurpfile snip '${SNIPPET_UPS}' \
        '.hooks.UserPromptSubmit = ((.hooks.UserPromptSubmit // []) + \$snip[0].hooks.UserPromptSubmit)' \
        '${SETTINGS_JSON}' > '${local_tmp}' && mv '${local_tmp}' '${SETTINGS_JSON}'"
      log_journal "MERGED UserPromptSubmit time-context hook into ${SETTINGS_JSON}"
      say "added UserPromptSubmit time-context hook to ${SETTINGS_JSON}"
    fi
  fi
fi

# =============================================================================
# Step 7E2 — UserPromptSubmit capture-nudge handler (#122)
# =============================================================================
# `rekol _hook capture-nudge` injects a ONE-TIME "capture now" instruction when
# context usage crosses the threshold — silent unless the opt-in statusline
# recorder is wired (docs/compaction.md). Added independently of Step 7E because
# 7E no-ops for existing installs whose time hook is already present (including
# the legacy mac_setup variant), which would otherwise strand this handler.
# Idempotent: no-op when any UserPromptSubmit command already invokes it.

if [[ "$DO_HOOK" == "1" ]] && command -v jq >/dev/null 2>&1; then
  # PATH-independent (#159). This wrote a bare `rekol`, which exits 127 in a
  # non-interactive hook shell — and this branch only runs for EXISTING installs,
  # the exact population the fix is for. Step 7G had the same bug; three siblings
  # were missed on the first pass.
  NUDGE_CMD="${REKOL_INVOCATION_QUOTED} _hook capture-nudge 2>/dev/null || true"
  HAS_NUDGE="$(
    jq '
      (.hooks.UserPromptSubmit // []) as $cur
      | any($cur[]; (.hooks // []) | any(.command // "" | contains("_hook capture-nudge")))
    ' "${SETTINGS_JSON}" 2>/dev/null || printf 'false'
  )"

  if [[ "$HAS_NUDGE" == "true" ]]; then
    say "UserPromptSubmit capture-nudge already present — no-op"
  else
    local_tmp="${SETTINGS_JSON}.tmp.$$"
    # The command is handed to `jq` through a VARIABLE, not interpolated into the
    # eval'd string. `run` is `eval "$@"`, and the invocation itself contains
    # single quotes, so embedding it inside '...' splits it apart and whatever
    # shell operators land outside the quoted pieces become live. Passing by
    # variable removes that class of problem and is worth keeping on its own.
    #
    # It was NOT, however, the cause of the 18 hook-test failures, which an
    # earlier version of this comment claimed. A container run disproved that:
    # `eval` of this exact invocation returned 0 on bash 3.2 AND 5.2. The real
    # cause was bash 5.2's `patsub_replacement`, which expands an unescaped `&`
    # in `${var//pat/rep}` to the matched text — which is why
    # `shopt -u patsub_replacement` now sits next to `set -euo pipefail`.
    # PASSED BY VARIABLE NAME, AND IT MUST STAY THAT WAY (#221, 2026-11-07).
    # `run()` evals its argument, so interpolating the command as
    # `--arg cmd '${CMD}'` lets eval's quote removal strip the apostrophes
    # inside `echo '<path>'` — which is how every release from v0.5.2 to
    # v0.5.13 writes the PATH-first unquoted form when it adds a handler.
    # `"$REKOL_JQ_CMD"` expands inside double quotes at eval time and the
    # value is used verbatim, so the quotes survive. bfcd3a9 introduced this
    # shape for the unrelated bash-5.2 patsub_replacement fix, so the fix was
    # incidental, so what pins it is the source guard in test_install.bats
    # ("no hook command is interpolated into a run() string") plus QA's real
    # tag-to-tag upgrade run. There is NO v0.5.5 -> HEAD upgrade test in this
    # repo: I wrote one, it could not reproduce the bug (on a fresh
    # settings.json the snippet merge adds these handlers before the
    # add-handler step, so that step no-ops), and I removed it rather than ship
    # a fixture that proves nothing. Five earlier copies of this comment
    # claimed that test existed (Codex, 2026-11-07).
    # Do not inline this variable back into the jq string.
    REKOL_JQ_CMD="${NUDGE_CMD}"
    run "jq --arg cmd \"\$REKOL_JQ_CMD\" \
      '.hooks.UserPromptSubmit = ((.hooks.UserPromptSubmit // []) + [{matcher:\"\",hooks:[{type:\"command\",command:\$cmd}]}])' \
      '${SETTINGS_JSON}' > '${local_tmp}' && mv '${local_tmp}' '${SETTINGS_JSON}'"
    log_journal "ADDED UserPromptSubmit capture-nudge to ${SETTINGS_JSON}"
  fi
fi

# =============================================================================
# Step 7F — Stop record-stop hook merge into settings.json
# =============================================================================
# Wires stop-snippet.json so the assistant-completion timestamp is recorded for
# the next turn's elapsed deltas. Idempotency keyed on `rekol _hook record-stop`.

if [[ "$DO_HOOK" == "1" ]]; then
  SNIPPET_STOP="${RENDERED_HOOK_DIR}/stop-snippet.json"

  if ! command -v jq >/dev/null 2>&1; then
    say "jq not found; printing Stop snippet — merge manually into ${SETTINGS_JSON}"
    cat "${SNIPPET_STOP}"
  else
    HAS_STOP_HOOK="$(
      jq '[.hooks.Stop[]?.hooks[]?.command] | any(. | test("_hook record-stop"))' \
        "${SETTINGS_JSON}" 2>/dev/null || printf 'false'
    )"

    if [[ "$HAS_STOP_HOOK" == "true" ]]; then
      say "Stop record-stop hook already present — no-op"
    else
      local_settings_stop_backup="${SETTINGS_JSON}.bak-stop-${TS}"
      run "cp '${SETTINGS_JSON}' '${local_settings_stop_backup}'"
      log_journal "BACKED-UP ${SETTINGS_JSON} -> ${local_settings_stop_backup}"

      local_tmp="${SETTINGS_JSON}.tmp.$$"
      run "jq --slurpfile snip '${SNIPPET_STOP}' \
        '.hooks.Stop = ((.hooks.Stop // []) + \$snip[0].hooks.Stop)' \
        '${SETTINGS_JSON}' > '${local_tmp}' && mv '${local_tmp}' '${SETTINGS_JSON}'"
      log_journal "MERGED Stop record-stop hook into ${SETTINGS_JSON}"
      say "added Stop record-stop hook to ${SETTINGS_JSON}"
    fi
  fi
fi

# =============================================================================
# Step 7G — ensure the durable-memory review nudge is wired into SessionEnd
# =============================================================================
# Step 7D merges the whole SessionEnd block on a fresh install (which now
# includes a `rekol review --nudge` handler). But on a machine that already had
# the earlier two-handler SessionEnd block, Step 7D no-ops (keyed on the
# session-index command), so the newer nudge handler would never be added. This
# step adds the nudge as its own SessionEnd entry iff it is absent — idempotent
# on fresh installs (where Step 7D already added it).

if [[ "$DO_HOOK" == "1" ]] && command -v jq >/dev/null 2>&1; then
  HAS_NUDGE="$(
    jq '[.hooks.SessionEnd[]?.hooks[]?.command] | any(. | test("review --nudge"))' \
      "${SETTINGS_JSON}" 2>/dev/null || printf 'false'
  )"
  if [[ "$HAS_NUDGE" == "true" ]]; then
    say "SessionEnd review-nudge handler already present — no-op"
  else
    local_settings_nudge_backup="${SETTINGS_JSON}.bak-nudge-${TS}"
    run "cp '${SETTINGS_JSON}' '${local_settings_nudge_backup}'"
    log_journal "BACKED-UP ${SETTINGS_JSON} -> ${local_settings_nudge_backup}"
    local_tmp="${SETTINGS_JSON}.tmp.$$"
    # Use the PATH-independent invocation (#159). This step used to write a
    # hardcoded bare `rekol review --nudge`, i.e. the installer itself
    # reintroduced the exit-127 bug on any machine where Step 7D no-ops.
    # The command is handed to `jq` through a VARIABLE, not interpolated into the
    # eval'd string. `run` is `eval "$@"`, and the invocation itself contains
    # single quotes, so embedding it inside '...' splits it apart and whatever
    # shell operators land outside the quoted pieces become live. Passing by
    # variable removes that class of problem and is worth keeping on its own.
    #
    # It was NOT, however, the cause of the 18 hook-test failures, which an
    # earlier version of this comment claimed. A container run disproved that:
    # `eval` of this exact invocation returned 0 on bash 3.2 AND 5.2. The real
    # cause was bash 5.2's `patsub_replacement`, which expands an unescaped `&`
    # in `${var//pat/rep}` to the matched text — which is why
    # `shopt -u patsub_replacement` now sits next to `set -euo pipefail`.
    # PASSED BY VARIABLE NAME, AND IT MUST STAY THAT WAY (#221, 2026-11-07).
    # `run()` evals its argument, so interpolating the command as
    # `--arg cmd '${CMD}'` lets eval's quote removal strip the apostrophes
    # inside `echo '<path>'` — which is how every release from v0.5.2 to
    # v0.5.13 writes the PATH-first unquoted form when it adds a handler.
    # `"$REKOL_JQ_CMD"` expands inside double quotes at eval time and the
    # value is used verbatim, so the quotes survive. bfcd3a9 introduced this
    # shape for the unrelated bash-5.2 patsub_replacement fix, so the fix was
    # incidental, so what pins it is the source guard in test_install.bats
    # ("no hook command is interpolated into a run() string") plus QA's real
    # tag-to-tag upgrade run. There is NO v0.5.5 -> HEAD upgrade test in this
    # repo: I wrote one, it could not reproduce the bug (on a fresh
    # settings.json the snippet merge adds these handlers before the
    # add-handler step, so that step no-ops), and I removed it rather than ship
    # a fixture that proves nothing. Five earlier copies of this comment
    # claimed that test existed (Codex, 2026-11-07).
    # Do not inline this variable back into the jq string.
    REKOL_JQ_CMD="${REKOL_INVOCATION_QUOTED} review --nudge"
    run "jq --arg cmd \"\$REKOL_JQ_CMD\" \
      '.hooks.SessionEnd = ((.hooks.SessionEnd // []) + [{matcher: \"\", hooks: [{type: \"command\", command: \$cmd}]}])' \
      '${SETTINGS_JSON}' > '${local_tmp}' && mv '${local_tmp}' '${SETTINGS_JSON}'"
    log_journal "MERGED SessionEnd review-nudge handler into ${SETTINGS_JSON}"
    say "added SessionEnd review-nudge handler to ${SETTINGS_JSON}"
  fi
fi

# =============================================================================
# Step 7Z — DELIBERATELY NOT REPORTING "we left N hooks of yours alone" (#235)
# =============================================================================
# This report was written, measured, and REMOVED. Keeping the reasoning because
# the obvious thing to do next is to add it back.
#
# The claim it makes is "of the commands mentioning rekol, these are yours and
# we left them as they were". Answering it needs the ability to tell a LEGACY
# rekol rendering apart from a user's command. When this was written that did
# not exist: measured on a v0.5.13 upgrade fixture with no user hooks planted,
# the report said `left 4`, and all four were rekol's own hooks still in the
# `$(command -v rekol || echo …)` form, because Step 6.95 then rewrote only the
# pre-#159 bare invocation. QA measured the same thing as `left 3` before this.
#
# So the report was wrong in exactly the direction that matters: it told a user
# with no hooks of their own that we touched, or spared, something.
#
# THAT CAPABILITY NOW EXISTS HERE (#203/#221 merged with #235, 2026-11-08).
# Step 6.95 matches every rendering this installer has produced — the pre-#159
# bare form, the quoted `command -v` form, and the unquoted one — each with and
# without the soft-fail tail, against the shared allowlist in Step 6.94. So the
# blocker this paragraph described is gone, and re-adding the report is now a
# question of whether it is worth printing rather than whether it can be
# computed. It stays out until someone decides that, with the v0.5.13 upgrade
# fixture below as its test. What #235 owns is narrower and complete without it:
# the softener no longer touches a command that is not ours.

# =============================================================================
# Step 8 — (removed) sync-ignore file for the local vector index
# =============================================================================
# Previously wrote $REKOL_HOME/.dropboxignore to keep the in-tree .index/ out of
# Dropbox sync. The index now lives in a machine-local cache OUTSIDE $REKOL_HOME
# (see the INDEX_DIR resolution after Step 1), so nothing derived sits in the
# synced tree and no per-tool ignore file is needed. Intentionally a no-op.

# =============================================================================
# Step 8.5 — Local git repo for audit trail (opt-in via rekol.config.yaml (memory.config.yaml as fallback))
# =============================================================================
# When rekol.config.yaml (memory.config.yaml as fallback) has `git_track: true`, init a local git repo in
# $REKOL_HOME so memory captures and edits get a real commit history.  This
# is the only meaningful recovery path from Dropbox conflict copies (which
# silently overwrite without auditable diffs).  No remote is configured — the
# git repo is local-only by design.

# rekol.config.yaml is the current name; fall back to memory.config.yaml so an
# existing root created by an older install is still read.
CONFIG_YAML="${RESOLVED_HOME}/rekol.config.yaml"
[[ -f "${CONFIG_YAML}" ]] || CONFIG_YAML="${RESOLVED_HOME}/memory.config.yaml"
# Strip the key, leading whitespace, any trailing inline comment, and any
# trailing whitespace.  Without the comment-stripping pass, a config like
# `git_track: true  # for audit` would parse to "true # for audit" and the
# `== "true"` test below would silently fail, leaving git_track effectively
# disabled with no diagnostic.
GIT_TRACK="$(
  if [[ -f "${CONFIG_YAML}" ]]; then
    # `|| true`: a config with no git_track line makes grep exit 1, which under
    # `set -o pipefail` would fail the substitution and abort the whole install
    # at this step. Swallow only the no-match so an absent key yields an empty
    # value — which the `== "true"` test below treats as git-tracking-off (the
    # safe default). A real sed/head error still surfaces.
    { grep -E '^git_track:' "${CONFIG_YAML}" || true; } \
      | sed -E 's/^git_track:[[:space:]]*//' \
      | sed -E 's/[[:space:]]*#.*$//' \
      | sed -E 's/[[:space:]]*$//' \
      | head -1
  fi
)"
if [[ "${GIT_TRACK}" == "true" ]]; then
  if [[ ! -d "${RESOLVED_HOME}/.git" ]]; then
    say "initializing local git repo at ${RESOLVED_HOME}"
    run "git -C '${RESOLVED_HOME}' init -q -b main"
    log_journal "GIT-INIT ${RESOLVED_HOME}"
  fi
  if [[ ! -f "${RESOLVED_HOME}/.gitignore" ]]; then
    # No .index/ entry: the index now lives in a local cache outside $REKOL_HOME,
    # so there is no derived state in the tree to exclude from version control.
    say "writing ${RESOLVED_HOME}/.gitignore"
    run "printf '.writing.lock\n.install-logs/\n' > '${RESOLVED_HOME}/.gitignore'"
    log_journal "CREATED ${RESOLVED_HOME}/.gitignore"
  fi
  # Initial commit if the repo has no commits yet.  Set local user.email/name
  # so the commit succeeds without requiring a global git config.  Use direct
  # `git` calls (not `run "..."`) so a non-zero exit propagates: `run()` uses
  # `eval` and silently swallows failures, which would otherwise make the
  # install journal misreport a failed commit as successful.
  if ! git -C "${RESOLVED_HOME}" rev-parse --verify HEAD >/dev/null 2>&1; then
    say "creating initial git commit in ${RESOLVED_HOME}"
    if [[ "$DRY_RUN" == "1" ]]; then
      say "DRY-RUN: git -C '${RESOLVED_HOME}' add -A && git ... commit -m 'memory: initial commit'"
    elif git -C "${RESOLVED_HOME}" add -A \
        && git -C "${RESOLVED_HOME}" \
            -c user.email='rekol@localhost' \
            -c user.name='rekol installer' \
            commit -q -m 'memory: initial commit'; then
      log_journal "GIT-INITIAL-COMMIT ${RESOLVED_HOME}"
    else
      say "WARNING: git initial commit failed — check 'git status' in ${RESOLVED_HOME}"
      log_journal "WARN-GIT-INITIAL-COMMIT-FAILED ${RESOLVED_HOME}"
    fi
  fi
fi

# =============================================================================
# Step 9 — Build or update the vector index (in the local-only cache)
# =============================================================================
# Run rebuild on first install; update on subsequent runs. The index DB now
# lives at ${INDEX_DIR}/index.db (outside $REKOL_HOME), so the gate checks the
# cache, not the old in-tree .index/. When an old in-tree .index/ exists but the
# cache does not, this falls through to a rebuild — which populates the cache —
# and Step 9.6 then removes the stale (secrets-bearing) in-tree .index/.

if [[ "$DRY_RUN" == "1" ]]; then
  say "DRY-RUN: '${TOOLS_HOME}/.venv/bin/rekol' index update/rebuild (index dir: ${INDEX_DIR:-<resolved at runtime>})"
elif [[ -f "${INDEX_DIR}/index.db" ]]; then
  # Update on a current index; rebuild if it is a legacy (pre-timestamp) schema.
  # `rekol index update` exits non-zero and instructs a rebuild on an outdated
  # schema — that must NOT abort the install (it would skip the Step 9.5 session
  # backfill), so we catch it and rebuild. Invoke the venv entrypoint directly so
  # the correct venv is used when --tools-home overrides the default.
  say "existing index found at ${INDEX_DIR} — running rekol index update (rebuild if schema is outdated)"
  if ! "${TOOLS_HOME}/.venv/bin/rekol" index update; then
    say "index update did not apply (legacy schema) — running rekol index rebuild"
    "${TOOLS_HOME}/.venv/bin/rekol" index rebuild
  fi
else
  say "no index in cache — running rekol index rebuild (writes to ${INDEX_DIR})"
  "${TOOLS_HOME}/.venv/bin/rekol" index rebuild
fi

# =============================================================================
# Step 9.6 — Migrate away from an old in-tree $REKOL_HOME/.index/
# =============================================================================
# SECURITY: older installs kept the index (including sessions.db, which records
# every prompt/assistant turn verbatim — and thus any pasted secrets) inside
# $REKOL_HOME. If that folder is synced (Dropbox/iCloud/Drive/OneDrive/Syncthing/
# git), those secrets leak. Step 9 above has just (re)built the index in the
# local-only cache, so the in-tree copy is now redundant AND dangerous — delete
# it. We remove ONLY the .index/ directory and never touch any markdown or other
# content under $REKOL_HOME.

OLD_INTREE_INDEX="${RESOLVED_HOME}/.index"
if [[ -d "${OLD_INTREE_INDEX}" ]]; then
  if [[ "$DRY_RUN" == "1" ]]; then
    say "DRY-RUN: rm -rf ${OLD_INTREE_INDEX} (legacy in-tree index; rebuilt into ${INDEX_DIR:-the cache})"
  else
    say "removing legacy in-tree index ${OLD_INTREE_INDEX} (rebuilt into ${INDEX_DIR}; its sessions.db must not stay in a synced folder)"
    rm -rf "${OLD_INTREE_INDEX}"
    log_journal "MIGRATED-INDEX removed legacy ${OLD_INTREE_INDEX}; rebuilt into ${INDEX_DIR}"
  fi
fi

# Also drop a now-stale $REKOL_HOME/.dropboxignore that older installs wrote to
# keep the in-tree .index/ out of Dropbox. With the index relocated there is
# nothing left for it to protect; leaving it would be confusing. Only remove the
# exact two-line file we used to write, so a user-authored .dropboxignore is
# never clobbered.
STALE_DBIGNORE="${RESOLVED_HOME}/.dropboxignore"
if [[ -f "${STALE_DBIGNORE}" ]] \
   && [[ "$(printf '.index/\n.writing.lock\n')" == "$(cat "${STALE_DBIGNORE}")" ]]; then
  if [[ "$DRY_RUN" == "1" ]]; then
    say "DRY-RUN: rm ${STALE_DBIGNORE} (stale: index no longer in-tree)"
  else
    say "removing stale ${STALE_DBIGNORE} (the index no longer lives in ${RESOLVED_HOME})"
    rm -f "${STALE_DBIGNORE}"
    log_journal "REMOVED stale ${STALE_DBIGNORE}"
  fi
fi

# =============================================================================
# Step 9.5 — Backfill existing Claude Code transcripts into the sessions index
# =============================================================================
# Step 9 builds only the curated memory index.  This step seeds the sibling
# sessions.db by reindexing all existing ~/.claude/projects/**/*.jsonl, so a
# fresh install has searchable transcript history IMMEDIATELY rather than only
# accumulating it from the next SessionEnd onward.  Embeddings are on by default
# (semantic search), reusing the model already downloaded by Step 9 — so the
# marginal cost is inference only.  The CLI self-gates: it no-ops when
# session_search_enabled=false and exits non-fatally when the projects dir is
# absent.  Wrapped non-fatal so a transcript hiccup never aborts the install
# (set -euo pipefail is in effect).  Skipped in --test-mode (would otherwise
# walk the real ~/.claude/projects on a CI/test machine).

if [[ "${TEST_MODE}" == "1" ]]; then
  say "test-mode: skipping session-search backfill"
elif [[ "${DRY_RUN}" == "1" ]]; then
  # session-index --full does archive-then-ingest, so it writes to both the index
  # and the durable archive — it must be skipped under --dry-run (it isn't routed
  # through run(), and the venv may not exist on a dry run).
  say "DRY-RUN: '${TOOLS_HOME}/.venv/bin/rekol' session-index --full (backfill existing transcripts into the sessions index)"
else
  say "backfilling existing Claude Code transcripts into the sessions index (may take a few minutes)"
  if "${TOOLS_HOME}/.venv/bin/rekol" session-index --full 2>&1 | sed 's/^/  /'; then
    log_journal "BACKFILLED session index (session-index --full)"
  else
    say "session-search backfill skipped or failed (non-fatal) — run 'rekol session-index --full' later"
  fi
fi

# =============================================================================
# Step 9.7 — Backfill the durable transcript archive from the freshly built index
# =============================================================================
# With the index seeded (Step 9.5), reconstruct the durable archive from it so a
# fresh install has a complete, rebuild-safe copy of every transcript on disk.
# Skipped in --test-mode (would walk the real ~/.claude/projects on CI) and when
# --no-archive disables the archive. Non-fatal (set -euo pipefail is in effect):
# an unwritable archive must never abort an otherwise-good install. Also skipped
# under --dry-run, where the venv may not exist.

if [[ "${TEST_MODE}" != "1" && "${DO_ARCHIVE}" == "1" && "${DRY_RUN}" != "1" ]]; then
  say "building the durable transcript archive (rekol archive --from-index)"
  if "${TOOLS_HOME}/.venv/bin/rekol" archive --from-index 2>&1 | sed 's/^/  /'; then
    log_journal "BACKFILLED archive (archive --from-index)"
  else
    say "archive backfill skipped or failed (non-fatal) — run 'rekol archive --from-index' later"
  fi
fi

# =============================================================================
# Step 10 — Migrate legacy memory (opt-in via --migrate)
# =============================================================================
# Runs `rekol migrate auto` after seeding to bring any legacy ~/.claude/projects/*/memory/
# content into $REKOL_HOME.  Idempotent — dirs with a retirement pointer are skipped.
# Uses --no-llm because Bedrock creds may not be available at install time; users
# who want LLM classification can rerun `rekol migrate auto --commit` manually.
# Pass --migrate to opt in; new installs skip this path by default.

say "checking for legacy memory to migrate"
if [[ "${TEST_MODE}" == "1" ]]; then
  say "test-mode: skipping rekol migrate"
elif [[ "${DO_MIGRATE}" != "1" ]]; then
  say "skipping legacy migration (pass --migrate to import ~/.claude/projects/*/memory/ content)"
else
  # Use the just-installed unified rekol CLI; idempotent, silent on no-op.
  # `set -euo pipefail` is in effect (line 24), so this `if` sees REKOL's exit
  # status and not sed's — which is what makes #166's new non-zero exit reach the
  # journal below. Verified, not assumed: without pipefail the same construct
  # takes the `then` branch on failure.
  if "${TOOLS_HOME}/.venv/bin/rekol" migrate auto --commit --no-llm --quiet 2>&1 | sed 's/^/  /'; then
    log_journal "MIGRATED legacy memory (auto)"
  else
    say "rekol migrate auto reported failures (non-fatal) — some legacy files could not be"
    say "  imported; see the errors above. Your files are NOT deleted: originals stay in"
    say "  place or move to old-memory-archive/. A directory containing an unimported file"
    say "  is NOT retired, so 'rekol migrate auto --commit' will retry exactly those files."
    log_journal "MIGRATE-FAILED legacy memory (auto) — see errors above"
  fi
fi

if [[ "${TEST_MODE}" != "1" ]]; then
  say "run 'rekol init' to index existing Claude Code history and import notes"
fi

# =============================================================================
# Done
# =============================================================================

say ""
say "done."
say "journal: ${JOURNAL}"
# ONE call-to-action. The assistant-led "/rekol init" flow owns identity,
# indexing, verification, and explaining what rekol does — in context. The
# terminal's only job is to get the user there, with the two genuine
# fresh-start prerequisites stated. Everything else lives in the assistant
# flow / README (issue: post-install copy drifted into a manual checklist).
say ""
say "✓ rekol installed. Your memory lives at ${RESOLVED_HOME} — local, never uploaded."
# Default-ON honesty: one plain line disclosing the local transcript archive
# (verbatim sessions on disk). The opt-out instruction lives in the README.
if [[ "${DO_ARCHIVE}" == "1" ]]; then
  say "  (rekol keeps a local copy of your sessions so memory survives — on your disk, never uploaded; opt out in the README.)"
fi
say ""
say "Open a NEW terminal and start a NEW Claude Code session, then say:"
say ""
say "    \"set up my rekol memory\""
say ""
say "Claude takes it from there."
say ""
# Why both must be fresh — stated so it's not a mysterious instruction:
say "(New terminal: re-sources your shell so \`rekol\` is on PATH. New Claude"
say " session: loads the SessionStart hook + rekol skill the install just wired —"
say " an already-open session won't have them, so the phrase won't work there.)"
