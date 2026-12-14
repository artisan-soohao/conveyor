#!/usr/bin/env bash
#
# Claude Code PostToolUse hook — auto-release an ARMED pool slot after a
# successful push, or any slot whose MR was just created. Optional: register it
# in ~/.claude/settings.json (see SETUP.md for the macOS/Linux and Windows
# snippets).
#
# Safety: this wrapper can never break your session. If pool.sh is missing or
# errors, it exits 0 and does nothing.
#
POOL_SH="${POOL_SH:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/pool.sh}"

[ -f "$POOL_SH" ] || exit 0
bash "$POOL_SH" on-push || exit 0
