#!/usr/bin/env bash
# Conveyor launcher.
#
# The ONLY thing that gives a Conveyor run any guardrail enforcement at all.
# hooks/lib/guard.js checks process.env.CONVEYOR_RUN_DIR, and hooks are spawned
# as children of the Claude Code host process itself — not of any Bash tool
# call an orchestrating skill makes mid-session. That means the skill cannot
# retroactively arm its own guardrails; the variable has to already be present
# in the process Claude Code is launched from. This script is that process.
#
# Usage:
#   conveyor-launch.sh --repo <path> [--ticket <KEY>] [--fixture <path>] [--runs-root <path>] [--add-dir <path>]... [--installed]
#
# Exactly one of --ticket / --fixture / neither (queue mode) is meaningful per
# run; passing both is treated as an error rather than guessing which wins.
#
# By default this loads the plugin straight off disk with --plugin-dir,
# pointed at this script's own checkout — INSTALL.md's "Option C — while
# developing": "the right mode through M3", and it takes precedence over any
# installed copy of the same name for the session, so a stale `/plugin
# install`ed cache (a snapshot from whenever it was last installed) never
# silently shadows uncommitted work here. Pass --installed to use whatever
# is actually installed instead, once this plugin is committed and pushed
# and you want to confirm the installed copy itself is current.
set -euo pipefail

# Git Bash (MSYS) rewrites any "/"-leading argument into a Windows path
# before an argv reaches a native binary — "/conveyor:run" becomes something
# like "C:/Program Files/Git/conveyor:run", and `claude` never sees the
# prompt we meant to send. This is harmless to set on real Linux/macOS bash
# (MSYS-only variable, simply unused there).
export MSYS_NO_PATHCONV=1

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLUGIN_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

REPO=""
TICKET=""
FIXTURE=""
RUNS_ROOT="${HOME}/.conveyor/runs"
USE_INSTALLED=""
EXTRA_DIRS=()
# bypassPermissions: nothing prompts at all. Tried the narrower path first
# (acceptEdits + a --allowedTools allowlist scoped to exactly what M1 needs)
# but confirmed by direct testing that a multi-pattern --allowedTools value
# makes skill invocation itself unreliable in this Claude Code version — the
# model stops recognising conveyor:run as available at all past some pattern
# count, regardless of pattern content (quoted or not). acceptEdits alone
# doesn't cover Bash, which every mechanical step of M1 runs through, so a
# headless run with no approver leaves it stuck at the first script call.
# bypassPermissions is the only combination that's actually reliable right
# now. The hook layer (hooks/lib/guard.js) still enforces its own denials
# regardless of this — this only affects Claude Code's own prompt layer.
PERMISSION_MODE="bypassPermissions"

while [ $# -gt 0 ]; do
  case "$1" in
    --repo)            REPO="$2"; shift 2 ;;
    --ticket)          TICKET="$2"; shift 2 ;;
    --fixture)         FIXTURE="$2"; shift 2 ;;
    --runs-root)       RUNS_ROOT="$2"; shift 2 ;;
    --installed)       USE_INSTALLED=1; shift 1 ;;
    --permission-mode) PERMISSION_MODE="$2"; shift 2 ;;
    --add-dir)         EXTRA_DIRS+=("$2"); shift 2 ;;
    *) echo "conveyor-launch: unknown argument '$1'" >&2; exit 1 ;;
  esac
done

if [ -z "$REPO" ]; then
  echo "conveyor-launch: --repo is required" >&2
  exit 1
fi
if [ -n "$TICKET" ] && [ -n "$FIXTURE" ]; then
  echo "conveyor-launch: pass --ticket or --fixture, not both" >&2
  exit 1
fi
if [ ! -d "$REPO" ]; then
  echo "conveyor-launch: repo not found: $REPO" >&2
  exit 1
fi
if [ -n "$FIXTURE" ] && [ ! -f "$FIXTURE" ]; then
  echo "conveyor-launch: fixture not found: $FIXTURE" >&2
  exit 1
fi

# One run dir per firing, never reused — a stale journal from a previous
# firing must never be mistaken for the current one's attestation.
SLUG="${TICKET:-${FIXTURE:+fixture}}"
SLUG="${SLUG:-queue}"
SLUG="$(printf '%s' "$SLUG" | tr -c 'A-Za-z0-9_.-' '_')"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
RUN_DIR="${RUNS_ROOT%/}/${SLUG}/${STAMP}"

mkdir -p "$RUN_DIR"
export CONVEYOR_RUN_DIR="$RUN_DIR"

echo "conveyor-launch: CONVEYOR_RUN_DIR=$CONVEYOR_RUN_DIR" >&2
echo "conveyor-launch: repo=$REPO" >&2

# Deliberately natural language, not literal "/conveyor:run" slash syntax:
# a leading "/" gets mangled by MSYS_NO_PATHCONV-independent CLI routing
# quirks under a non-default --permission-mode in this Claude Code version
# (confirmed: literal slash syntax + --permission-mode acceptEdits together
# produce "Unknown command", even though each works fine alone). The skill's
# own frontmatter description was written to match phrasing like this, so
# natural language routes correctly regardless of permission mode.
if [ -n "$TICKET" ]; then
  PROMPT="Run conveyor on $TICKET."
elif [ -n "$FIXTURE" ]; then
  FIXTURE_ABS="$(cd "$(dirname "$FIXTURE")" && pwd)/$(basename "$FIXTURE")"
  PROMPT="Run the conveyor run skill in fixture mode, using the ticket fixture at $FIXTURE_ABS instead of a real tracker (equivalent to --fixture $FIXTURE_ABS)."
else
  PROMPT="Run conveyor on the next ticket in the queue."
fi

cd "$REPO"

# A headless session is sandboxed to --repo by default — nothing outside it
# is reachable without an explicit --add-dir, including the plugin's own
# schema/probe.js, the run store, and the worktree-pool script, none of
# which live under --repo. mkdir -p here so `mkdir -p "$RUN_DIR"` above
# having already created RUNS_ROOT doesn't leave --add-dir pointed at a path
# that only sort-of exists yet in some edge case (--runs-root overridden to
# something not yet created).
mkdir -p "${HOME}/.conveyor"

# Directories the headless session may touch outside --repo:
#   ~/.conveyor          run store, per-user pool.conf
#   the plugin itself    schema, probe.js, review engine, pool-bin/pool.sh
#   the pool's slots     wherever pool.sh says they are (it reads pool.conf)
#   ~/Herd               only if it exists (pre-bundled-pool setups kept their
#                        pool script and slots there)
#   --add-dir <path>     anything else, repeatable
ADD_DIRS=("${HOME}/.conveyor" "$PLUGIN_ROOT")
if [ -n "$USE_INSTALLED" ]; then
  for d in "${HOME}"/.claude/plugins/cache/*/conveyor; do
    [ -d "$d" ] && ADD_DIRS+=("$d")
  done
fi
SLOTS_DIR="$(bash "$PLUGIN_ROOT/pool-bin/pool.sh" paths 2>/dev/null | sed -n 's/^SLOTS_DIR=//p' || true)"
[ -n "$SLOTS_DIR" ] && { mkdir -p "$SLOTS_DIR" 2>/dev/null || true; ADD_DIRS+=("$SLOTS_DIR"); }
[ -d "${HOME}/Herd" ] && ADD_DIRS+=("${HOME}/Herd")
if [ ${#EXTRA_DIRS[@]} -gt 0 ]; then ADD_DIRS+=("${EXTRA_DIRS[@]}"); fi

ADD_DIR_ARGS=()
for d in "${ADD_DIRS[@]}"; do ADD_DIR_ARGS+=(--add-dir "$d"); done

echo "conveyor-launch: permission-mode=$PERMISSION_MODE" >&2
echo "conveyor-launch: add-dirs=${ADD_DIRS[*]}" >&2

if [ -n "$USE_INSTALLED" ]; then
  echo "conveyor-launch: using the installed plugin (--installed passed)" >&2
  exec claude "${ADD_DIR_ARGS[@]}" \
    --permission-mode "$PERMISSION_MODE" -p "$PROMPT"
else
  echo "conveyor-launch: dev mode — loading plugin from $PLUGIN_ROOT" >&2
  exec claude --plugin-dir "$PLUGIN_ROOT" \
    "${ADD_DIR_ARGS[@]}" \
    --permission-mode "$PERMISSION_MODE" \
    -p "$PROMPT"
fi
