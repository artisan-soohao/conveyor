#!/usr/bin/env bash
#
# pool.sh — persistent git worktree pool for Conveyor (macOS, Linux, Windows/Git Bash)
#
# Keeps N warm worktrees ("slots"), each with its own vendor/ and node_modules/,
# so finishing a ticket never costs a composer/npm re-install.
#
# Ships with the Conveyor plugin. Point .conveyor/config.yml at it with
#   workspace.pool.script: "{plugin}/pool-bin/pool.sh"
# and put the project's settings in .conveyor/pool.conf (see pool.conf.example).
#
# Lifecycle:  idle -> claimed -> pushed -> (release) -> idle
#
# Usage (run from inside the repo, or set POOL_REPO):
#   pool.sh paths                      # print the resolved settings
#   pool.sh preflight                  # check tools/paths BEFORE init
#   pool.sh adopt --dry-run            # reuse existing worktrees as slots (plan)
#   pool.sh adopt --skip-npm           # ...apply it, without installing node_modules
#   pool.sh init                       # create any remaining slots from scratch
#   pool.sh verify                     # re-check deps in existing slots, record hashes
#   pool.sh status                     # which slots are free / what's in them
#   pool.sh watch                      # live-refreshing status (Ctrl-C to stop)
#   pool.sh claim  abc-40              # new feature branch off POOL_BASE_BRANCH
#   pool.sh claim  abc-40 --resume     # check out an already-pushed branch
#   pool.sh claim  abc-40 --release-dev # dated release branch off POOL_DEV_BRANCH
#   pool.sh park   slot-2              # pushed, keep the branch until MR merges
#   pool.sh release slot-2             # drop the local commit, reset to base
#   pool.sh arm    slot-2              # next successful push auto-releases it
#   pool.sh refresh                    # pull base into every idle slot, keep warm
#   pool.sh doctor                     # find dirty slots, strays, stale locks (fast)
#   pool.sh doctor --disk              # ...also report per-slot disk usage (slow on Windows)
#
#   --fast / --full (any command)      # fast = skip dump-autoload, full = run it.
#                                      # Default auto: full 00:00–06:00, fast otherwise.
#
# Platforms: macOS and Linux run it with the system bash (3.2+ is enough). On
# Windows run it from Git Bash (not PowerShell/cmd, not WSL), so git worktree
# records native Windows paths that Windows git can follow.
#
# NEVER run `git clean -x` or `git clean -X` in a slot: both delete vendor/,
# node_modules/ and .env — the entire thing this pool exists to avoid.
#
set -euo pipefail

# ------------------------------------------------------------------ config ---
# Settings are POOL_* variables. Sources, later ones winning:
#   1. <repo>/.conveyor/pool.conf   project settings, committed, shared by the team
#   2. ~/.conveyor/pool.conf        per-user overrides (slot count, paths)
#   3. $POOL_CONF                   an explicit file, if set
#   4. the environment              a one-off `POOL_SLOT_COUNT=3 pool.sh ...`
# Legacy kb-pool setups keep working: KB_* variables and ~/.kb-pool.conf are
# read too, and a KB_X fills POOL_X when POOL_X is not set.
#
# A conf file is a plain shell file, so `POOL_SLOT_COUNT=6` in it would otherwise
# overwrite a value already set in the environment. Snapshot the POOL_*/KB_*
# variables that arrived from the environment and re-apply them afterwards.
POOL_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
_pool_env_orig="$(env | sed -nE 's/^((POOL|KB)_[A-Za-z0-9_]*=.*)$/\1/p')"

# The repo: POOL_REPO / KB_REPO, else the main worktree of the repo we are
# standing in. --git-common-dir resolves to the MAIN repo's .git even when this
# runs inside a slot, so a slot never mistakes itself for the repo.
_pool_find_repo() {
  local common
  common="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
    || common="$(cd "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd)" \
    || return 1
  [ -n "$common" ] || return 1
  (cd "$common/.." && pwd)
}
_pool_repo_guess="${POOL_REPO:-${KB_REPO:-}}"
[ -n "$_pool_repo_guess" ] || _pool_repo_guess="$(_pool_find_repo || true)"

_pool_source() { [ -n "$1" ] && [ -f "$1" ] && . "$1"; return 0; }
[ -n "$_pool_repo_guess" ] && _pool_source "$_pool_repo_guess/.conveyor/pool.conf"
_pool_source "$POOL_SELF_DIR/pool.conf"          # a local copy run outside the plugin
_pool_source "$HOME/.kb-pool.conf"               # legacy
_pool_source "$HOME/.conveyor/pool.conf"
_pool_source "${POOL_CONF:-}"
if [ -n "$_pool_env_orig" ]; then
  while IFS= read -r _kv; do [ -n "$_kv" ] && export "${_kv?}"; done <<EOF
$_pool_env_orig
EOF
fi
unset _pool_env_orig _kv

# pick <POOL_NAME> <default>: POOL_NAME, else the legacy KB_NAME, else default.
pick() {
  local pv="POOL_$1" kv="KB_$1"
  if [ -n "${!pv+x}" ]; then printf '%s' "${!pv}"
  elif [ -n "${!kv+x}" ]; then printf '%s' "${!kv}"
  else printf '%s' "$2"; fi
}

REPO="$(pick REPO "$_pool_repo_guess")"
unset _pool_repo_guess
# Layout: slots live next to the repo, in <parent-of-repo>/pool/slot-N.
POOL_ROOT="$(pick POOL_ROOT "$(dirname "${REPO:-$HOME/.}")")"
SLOTS_DIR="$(pick SLOTS_DIR "$POOL_ROOT/pool")"
# State lives in <slots>/.pool. A pool created by the old pool.sh keeps its
# <slots>/.kb-pool, so existing slot claims survive the switch.
if [ -d "$SLOTS_DIR/.kb-pool" ] && [ ! -d "$SLOTS_DIR/.pool" ]; then _state_default="$SLOTS_DIR/.kb-pool"
else _state_default="$SLOTS_DIR/.pool"; fi
STATE_DIR="$(pick STATE_DIR "$_state_default")"
unset _state_default
SLOT_PREFIX="$(pick SLOT_PREFIX "slot-")"
REMOTE="$(pick REMOTE "origin")"
# Base branch: set it in pool.conf. Without one, use the remote's default branch.
_default_base() {
  local h; h="$(git -C "$REPO" symbolic-ref --quiet --short "refs/remotes/$REMOTE/HEAD" 2>/dev/null || true)"
  if [ -n "$h" ]; then printf '%s' "${h#"$REMOTE"/}"; else printf main; fi
}
BASE_BRANCH="$(pick BASE_BRANCH "")"
[ -n "$BASE_BRANCH" ] || BASE_BRANCH="$( [ -d "${REPO:-/nonexistent}" ] && _default_base || printf main)"
DEV_BRANCH="$(pick DEV_BRANCH "")"
SLOT_COUNT="$(pick SLOT_COUNT 5)"
# Where composer.json / artisan / package.json live, relative to the repo root.
# Git runs at <slot>; composer, npm and artisan run at <slot>/$APP_SUBDIR.
# Empty means the repo root.
APP_SUBDIR="$(pick APP_SUBDIR "")"
# Branch names. {ticket} is the lower-cased ticket key, {date} is YYYY-MM-DD.
BRANCH_TEMPLATE="$(pick BRANCH_TEMPLATE "{ticket}")"
RELEASE_BRANCH_TEMPLATE="$(pick RELEASE_BRANCH_TEMPLATE "release-dev/{date}/{ticket}")"
# Shell glob a (lower-cased) ticket key must match, e.g. "abc-*".
TICKET_PATTERN="$(pick TICKET_PATTERN "*-*")"

# Some packages (laravel/horizon, ...) require ext-pcntl / ext-posix, which do
# not exist in Windows PHP at all. Composer then refuses to even verify the lock
# file, so on Windows we ignore exactly those two POSIX-only extensions. macOS
# and Linux PHP have both, so nothing is ignored there. Deliberately NOT
# --ignore-platform-reqs: that would also hide a genuine PHP version problem.
if [ -z "${POOL_COMPOSER_EXTRA+x}" ] && [ -z "${KB_COMPOSER_EXTRA+x}" ]; then
  case "$(uname -s 2>/dev/null)" in
    MINGW*|MSYS*|CYGWIN*) POOL_COMPOSER_EXTRA="--ignore-platform-req=ext-pcntl --ignore-platform-req=ext-posix" ;;
    *)                    POOL_COMPOSER_EXTRA="" ;;
  esac
fi
COMPOSER_EXTRA="$(pick COMPOSER_EXTRA "")"

# Dependency-sync mode for claim / release / refresh:
#   fast — git only: a composer.json autoload change does NOT trigger
#          `composer dump-autoload`; it stays pending (hash not recorded) and is
#          picked up by the next full run. A real composer.lock change still
#          installs, because vendor/ would otherwise not match the code.
#   full — run every pending install / dump-autoload.
#   auto — full inside the night window, fast otherwise (default).
# Override per run with --fast / --full, or set POOL_DEPS_MODE.
DEPS_MODE="$(pick DEPS_MODE auto)"
NIGHT_START="$(pick NIGHT_START 0)"   # local hour, inclusive
NIGHT_END="$(pick NIGHT_END 6)"       # local hour, exclusive

# render_branch <template> <ticket>
render_branch() {
  local t="$1"
  t="${t//\{ticket\}/$2}"
  t="${t//\{date\}/$(date +%Y-%m-%d)}"
  printf '%s' "$t"
}

resolve_deps_mode() {
  case "$DEPS_MODE" in
    fast|full) printf '%s' "$DEPS_MODE"; return ;;
  esac
  local h; h=$((10#$(date +%H)))
  if [ "$h" -ge "$NIGHT_START" ] && [ "$h" -lt "$NIGHT_END" ]; then printf full; else printf fast; fi
}

# ------------------------------------------------------------------- utils ---
c_red=$'\033[31m'; c_grn=$'\033[32m'; c_yel=$'\033[33m'; c_dim=$'\033[2m'; c_off=$'\033[0m'
say()  { printf '%s\n' "$*"; }
ok()   { printf '%s✓%s %s\n' "$c_grn" "$c_off" "$*"; }
warn() { printf '%s!%s %s\n' "$c_yel" "$c_off" "$*"; }
die()  { printf '%s✗%s %s\n' "$c_red" "$c_off" "$*" >&2; exit 1; }
dim()  { printf '%s%s%s\n' "$c_dim" "$*" "$c_off"; }

# -------------------------------------------------------------------- lock ---
# A portable mutex around "pick the first idle slot, mark it claimed" in
# `claim`, so two `pool.sh claim` calls running at the same time — e.g. from
# two separate Claude Code sessions/terminals against the same pool — can never
# both read the pool as "slot-2 is idle" and both proceed to claim slot-2.
#
# `mkdir` is the primitive, not `flock`: creating a directory is atomic on
# every filesystem this script targets (Linux, macOS, Windows/NTFS via Git
# Bash), whereas `flock` the command isn't installed on macOS by default. The
# lock is held only for the fast "read state, write state" step, not for the
# slower fetch/checkout that follows, so concurrent claims still overlap in
# time — they just never land on the same slot.
POOL_LOCK_DIR_NAME=".claim.lock"
_pool_lock_path() { printf '%s/%s\n' "$STATE_DIR" "$POOL_LOCK_DIR_NAME"; }

pool_lock_acquire() {
  mkdir -p "$STATE_DIR"
  local lock; lock="$(_pool_lock_path)"
  local waited=0
  while ! mkdir "$lock" 2>/dev/null; do
    # Stale-lock recovery: if the pid that holds it is no longer alive, the
    # lock is debris from a crashed/killed claim, not real contention.
    local lpid=""; [ -f "$lock/pid" ] && lpid="$(cat "$lock/pid" 2>/dev/null || true)"
    if [ -n "$lpid" ] && ! kill -0 "$lpid" 2>/dev/null; then
      warn "Clearing stale pool lock left by dead process $lpid"
      rm -rf "$lock"
      continue
    fi
    waited=$((waited+1))
    if [ "$waited" -gt 100 ]; then
      die "Timed out waiting for the pool lock ($lock). Another pool.sh claim/release is running — or crashed while holding it. If nothing else is active, remove that directory by hand and retry."
    fi
    sleep 0.1
  done
  echo "$$" > "$lock/pid"
}

pool_lock_release() {
  local lock; lock="$(_pool_lock_path)"
  # Only remove it if this process is still the recorded owner — an EXIT trap
  # firing after we already released (and something else acquired) must never
  # rm -rf a lock that belongs to someone else.
  if [ -d "$lock" ] && [ "$(cat "$lock/pid" 2>/dev/null || true)" = "$$" ]; then
    rm -rf "$lock"
  fi
  # This runs from an EXIT trap under `set -e`: if the last command above were
  # allowed to return non-zero (e.g. the `if` was false, so `rm` never ran),
  # bash treats that as the trap's own exit status and silently rewrites an
  # otherwise-successful script's exit code to 1. Always return 0 explicitly.
  return 0
}
# INT/TERM previously killed the process outright (the shell default). Trapping
# them to release the lock must preserve that — without the explicit exit
# below, bash would run the trap and then resume the script instead of
# stopping, which is not what Ctrl-C during a claim should do.
trap 'pool_lock_release' EXIT
trap 'pool_lock_release; trap - INT; kill -INT $$' INT
trap 'pool_lock_release; trap - TERM; kill -TERM $$' TERM

sha_of() {
  [ -f "$1" ] || { echo "absent"; return; }
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1
  else shasum -a 256 "$1" | cut -d' ' -f1; fi
}

# Git for Windows reports worktree paths in mixed form (C:/Users/you/...) while
# $HOME and everything derived from it is MSYS form (/c/Users/you/...). Comparing
# the two as strings silently matches nothing, so normalise before every compare:
#   to_unix  → /c/Users/...   for shell tests, mv, [ -d ]
#   to_mixed → C:/Users/...   for arguments handed back to git
to_unix()  { if command -v cygpath >/dev/null 2>&1; then cygpath -u "$1" 2>/dev/null || printf '%s\n' "$1"; else printf '%s\n' "$1"; fi; }
to_mixed() { if command -v cygpath >/dev/null 2>&1; then cygpath -m "$1" 2>/dev/null || printf '%s\n' "$1"; else printf '%s\n' "$1"; fi; }
# Every worktree path git prints, normalised to unix form, one per line.
worktree_paths() {
  git -C "$REPO" worktree list --porcelain \
    | awk '/^worktree /{ $1=""; sub(/^ /,""); print }' \
    | while read -r w; do [ -n "$w" ] && to_unix "$w"; done
}
# Same, but only worktrees git has NOT marked locked/prunable.
worktree_paths_unlocked() {
  git -C "$REPO" worktree list --porcelain \
    | awk '/^worktree /{p=substr($0,10); l=0}
           /^locked/{l=1} /^prunable/{l=1}
           /^$/{if(p!="" && !l) print p; p=""; l=0}
           END{if(p!="" && !l) print p}' \
    | while read -r w; do [ -n "$w" ] && to_unix "$w"; done
}
worktree_paths_locked() {
  git -C "$REPO" worktree list --porcelain \
    | awk '/^worktree /{p=substr($0,10); l=0}
           /^locked/{l=1} /^prunable/{l=1}
           /^$/{if(p!="" && l) print p; p=""; l=0}
           END{if(p!="" && l) print p}' \
    | while read -r w; do [ -n "$w" ] && to_unix "$w"; done
}

slot_path()  { printf '%s/%s\n' "$SLOTS_DIR" "$1"; }
# Where the PHP/JS app lives inside a slot (git stays at the slot root).
app_path()   { if [ -n "$APP_SUBDIR" ]; then printf '%s/%s\n' "$(slot_path "$1")" "$APP_SUBDIR"; else slot_path "$1"; fi; }
app_of()     { if [ -n "$APP_SUBDIR" ]; then printf '%s/%s\n' "$1" "$APP_SUBDIR"; else printf '%s\n' "$1"; fi; }
state_file() { printf '%s/%s.state\n' "$STATE_DIR" "$1"; }
slot_ids()   { for i in $(seq 1 "$SLOT_COUNT"); do printf '%s%s\n' "$SLOT_PREFIX" "$i"; done; }
slot_n()     { printf '%s' "${1#"$SLOT_PREFIX"}"; }

# Because SLOTS_DIR can be a shared parent (e.g. ~/code, which also holds the
# repo itself and unrelated projects), never trust a directory name as a slot —
# it must be in the declared pool.
is_slot() {
  local s
  for s in $(slot_ids); do [ "$s" = "$1" ] && return 0; done
  return 1
}

# state file format, one line:  <state>\t<ticket>\t<branch>\t<iso8601>
read_state() {
  local f; f="$(state_file "$1")"
  [ -f "$f" ] && cat "$f" || printf 'unknown\t-\t-\t-\n'
}
write_state() { printf '%s\t%s\t%s\t%s\n' "$2" "$3" "$4" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$(state_file "$1")"; }
state_of()    { read_state "$1" | cut -f1; }

git_s() { git -C "$(slot_path "$1")" "${@:2}"; }

require_repo() {
  [ -d "$REPO/.git" ] || die "No git repo at $REPO — set POOL_REPO in .conveyor/pool.conf, or run from inside the repo."
}

# Install dependencies ONLY when the lockfile actually changed since last time.
# This is the whole point of the pool: normally this is a no-op.
sync_deps() {
  local slot="$1" root p; root="$(slot_path "$slot")"; p="$(app_path "$slot")"
  local did=0 mode; mode="$(resolve_deps_mode)"
  [ -d "$p" ] || { warn "  $slot: no $APP_SUBDIR/ directory — skipping dependency sync"; return 0; }
  dim "  deps mode: $mode"

  local now was
  now="$(sha_of "$p/composer.lock")"
  was="$(cat "$STATE_DIR/$slot.composer.sha" 2>/dev/null || echo '')"
  if [ "$now" != "$was" ] && [ "$now" != "absent" ]; then
    if command -v composer >/dev/null 2>&1; then
      local log="$STATE_DIR/$slot.install.log"
      say "  composer.lock changed → composer install (log: $log)"
      if ( cd "$p" && composer install --no-interaction --prefer-dist $COMPOSER_EXTRA ) > "$log" 2>&1; then
        # Only record the hash on success, so a failed install is retried next time.
        echo "$now" > "$STATE_DIR/$slot.composer.sha"; did=1
        # composer install already regenerated the autoloader — don't dump again below.
        echo "$(sha_of "$p/composer.json")" > "$STATE_DIR/$slot.composerjson.sha"
        dim "  composer: ok ($(grep -c 'Installing' "$log" 2>/dev/null || echo '?') packages)"
      else
        warn "  composer install FAILED in $slot — last 15 lines:"
        tail -15 "$log" | sed 's/^/    /'
      fi
    else
      warn "  composer.lock changed but composer not on PATH — install manually in $p"
    fi
  else
    dim "  composer: unchanged, skipped"
  fi

  now="$(sha_of "$p/composer.json")"
  was="$(cat "$STATE_DIR/$slot.composerjson.sha" 2>/dev/null || echo '')"
  if [ "$now" != "$was" ] && [ "$now" != "absent" ]; then
    if [ "$mode" = "fast" ]; then
      # Hash deliberately NOT recorded, so the next full run still does it.
      dim "  composer.json changed → dump-autoload deferred to the nightly full refresh (--full to force now)"
    else
      if command -v composer >/dev/null 2>&1 && [ -d "$p/vendor" ]; then
        say "  composer.json changed → dump-autoload"
        ( cd "$p" && composer dump-autoload --no-interaction $COMPOSER_EXTRA ) || warn "  dump-autoload failed"
      fi
      echo "$now" > "$STATE_DIR/$slot.composerjson.sha"
    fi
  fi

  local lockfile=""
  for f in package-lock.json pnpm-lock.yaml yarn.lock; do
    [ -f "$p/$f" ] && lockfile="$f" && break
  done
  if [ -n "$lockfile" ]; then
    now="$(sha_of "$p/$lockfile")"
    was="$(cat "$STATE_DIR/$slot.npm.sha" 2>/dev/null || echo '')"
    if [ "$now" != "$was" ]; then
      if command -v npm >/dev/null 2>&1; then
        # `npm ci` first: it never rewrites the lockfile, so the slot stays clean
        # and the ticket diff never picks up a stray package-lock.json change.
        local nlog="$STATE_DIR/$slot.npm.log"
        say "  $lockfile changed → npm ci (log: $nlog)"
        if ( cd "$p" && npm ci --no-audit --no-fund ) > "$nlog" 2>&1 \
           || { warn "  npm ci failed, falling back to npm install"; \
                ( cd "$p" && npm install --no-audit --no-fund ) >> "$nlog" 2>&1; }; then
          echo "$now" > "$STATE_DIR/$slot.npm.sha"; did=1
          dim "  node: ok"
          if [ -n "$(git_s "$slot" status --porcelain -- "${APP_SUBDIR:+$APP_SUBDIR/}$lockfile")" ]; then
            warn "  $lockfile was modified by the install — review it, don't commit it by accident"
          fi
        else
          warn "  npm install FAILED in $slot — last 15 lines:"
          tail -15 "$nlog" | sed 's/^/    /'
        fi
      else
        warn "  $lockfile changed but npm not on PATH — install manually in $p"
      fi
    else
      dim "  node: unchanged, skipped"
    fi
  fi

  # Cheap and always safe: stale config/route/view caches point at the old tree.
  if [ -f "$p/artisan" ] && command -v php >/dev/null 2>&1; then
    ( cd "$p" && php artisan optimize:clear >/dev/null 2>&1 ) || true
  fi
  return 0
}

# Is the already-present vendor/ + node_modules/ actually consistent with the
# lockfiles now checked out? Used by `adopt` so a reused environment is only
# trusted after a check, never on the assumption that it looks warm.
deps_ok_composer() {
  local p="$1"
  [ -d "$p" ] || return 1
  [ -f "$p/composer.lock" ] || return 0        # nothing to satisfy
  [ -d "$p/vendor" ] || return 1
  command -v composer >/dev/null 2>&1 || return 1
  local out
  # --dry-run lists the operations it *would* perform; none means vendor already
  # matches composer.lock. If the check itself cannot run, fail closed.
  out="$( cd "$p" && composer install --dry-run --no-interaction $COMPOSER_EXTRA 2>&1 )" || return 1
  printf '%s' "$out" | grep -Eq '^  - (Installing|Upgrading|Downgrading|Removing)' && return 1
  return 0
}

deps_ok_npm() {
  local p="$1"
  [ -d "$p" ] || return 1
  [ -f "$p/package-lock.json" ] || return 0
  [ -d "$p/node_modules" ] || return 1
  command -v npm >/dev/null 2>&1 || return 1
  ( cd "$p" && npm ls --depth=0 --silent >/dev/null 2>&1 )
}

# ------------------------------------------------------------------ adopt ----
# Turn existing per-ticket worktrees into pool slots instead of building the pool
# from scratch: move → `git worktree repair` → reset to base → verify deps.
# Reuses the vendor/ and node_modules/ that are already there, so the expensive
# first install is skipped whenever the check above passes.
#
#   pool.sh adopt --dry-run     # show the plan, touch nothing  (DO THIS FIRST)
#   pool.sh adopt               # execute it
#   pool.sh adopt --no-remove   # adopt, but leave unadopted worktrees alone
cmd_adopt() {
  require_repo
  local dry=0 remove_others=1 want="$SLOT_COUNT" skip_npm=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run)   dry=1 ;;
      --no-remove) remove_others=0 ;;
      --skip-npm)  skip_npm=1 ;;
      --count)     shift; want="${1:-$SLOT_COUNT}" ;;
      *)           die "Unknown argument '$1'" ;;
    esac
    shift
  done

  mkdir -p "$SLOTS_DIR" "$STATE_DIR"
  git -C "$REPO" fetch --prune "$REMOTE"

  # ---- enumerate candidates -------------------------------------------------
  # Only worktrees that live directly under POOL_ROOT are ever considered, so a
  # worktree parked somewhere else on disk (a /tmp scratch tree, another drive)
  # can never be moved or removed by this command. Locked worktrees are skipped
  # too: the lock exists to say "leave this alone", and `worktree remove` refuses
  # them anyway.
  local cands=() wt locked_skipped=() repo_u pool_u slots_u
  repo_u="$(to_unix "$REPO")"; pool_u="$(to_unix "$POOL_ROOT")"; slots_u="$(to_unix "$SLOTS_DIR")"
  while read -r wt; do
    [ -n "$wt" ] || continue
    [ "$wt" = "$repo_u" ] && continue
    case "$wt" in "$slots_u"/*) continue ;; esac      # already a slot
    case "$wt" in "$pool_u"/*) ;; *) continue ;; esac # outside the pool root
    cands+=("$wt")
  done <<EOF
$(worktree_paths_unlocked)
EOF
  while read -r wt; do
    [ -n "$wt" ] || continue
    case "$wt" in "$pool_u"/*) locked_skipped+=("$wt") ;; esac
  done <<EOF
$(worktree_paths_locked)
EOF

  [ "${#cands[@]}" -gt 0 ] || die "No existing worktrees outside $SLOTS_DIR to adopt. Use: $0 init"

  # ---- classify -------------------------------------------------------------
  local adoptable=() dirty=() line
  for wt in "${cands[@]}"; do
    local d="clean" score=0 br v=n m=n
    [ -d "$wt" ] || continue
    if [ -n "$(git -C "$wt" status --porcelain 2>/dev/null)" ]; then d="DIRTY"; fi
    br="$(git -C "$wt" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
    local wa; wa="$(app_of "$wt")"
    [ -d "$wa/vendor" ]       && { score=$((score+2)); v=y; }
    [ -d "$wa/node_modules" ] && { score=$((score+2)); m=y; }
    case "$wt" in *release*) : ;; *) score=$((score+1)) ;; esac
    line="$score|$wt|$br|$v|$m"
    if [ "$d" = "DIRTY" ]; then dirty+=("$line"); else adoptable+=("$line"); fi
  done

  # highest score first: warm environments get adopted, bare ones get dropped
  local sorted=() n=0
  while read -r line; do [ -n "$line" ] && sorted+=("$line"); done <<EOF
$(printf '%s\n' "${adoptable[@]+"${adoptable[@]}"}" | sort -t'|' -k1,1nr)
EOF

  # Which slot numbers are actually free? A previous interrupted run may already
  # have filled some, and adopting into an occupied slot must never happen.
  local free_slots=() s
  for s in $(slot_ids); do [ -e "$(slot_path "$s")" ] || free_slots+=("$s"); done
  local n_free="${#free_slots[@]}"
  [ "$want" -gt "$n_free" ] && want="$n_free"

  local to_adopt=() to_remove=()
  for line in ${sorted[@]+"${sorted[@]}"}; do
    n=$((n+1))
    if [ "$n" -le "$want" ]; then to_adopt+=("$line"); else to_remove+=("$line"); fi
  done
  if [ "$n_free" -eq 0 ]; then
    warn "Every slot is already occupied — nothing to adopt into."
    warn "Raise POOL_SLOT_COUNT, or release a slot first. Nothing was changed."
    return 0
  fi

  # ---- plan -----------------------------------------------------------------
  say "── plan ──"
  local i=0 wtp br hv hn tgt
  for line in ${to_adopt[@]+"${to_adopt[@]}"}; do
    tgt="${free_slots[$i]}"; i=$((i+1))
    wtp="$(printf '%s' "$line" | cut -d'|' -f2)"
    br="$(printf '%s' "$line" | cut -d'|' -f3)"
    hv="$(printf '%s' "$line" | cut -d'|' -f4)"; hn="$(printf '%s' "$line" | cut -d'|' -f5)"
    say "  ADOPT  $wtp"
    say "         → $(slot_path "$tgt")   (was on $br; vendor=$hv node_modules=$hn)"
  done
  if [ "$i" -lt "$n_free" ]; then
    warn "  $((n_free - i)) slot(s) will still be empty — create them with: $0 init"
  fi
  for line in ${to_remove[@]+"${to_remove[@]}"}; do
    wtp="$(printf '%s' "$line" | cut -d'|' -f2)"
    if [ "$remove_others" = 1 ]; then say "  REMOVE $wtp"; else dim "  keep   $wtp"; fi
  done
  for line in ${dirty[@]+"${dirty[@]}"}; do
    wtp="$(printf '%s' "$line" | cut -d'|' -f2)"
    warn "  SKIP   $wtp — uncommitted changes, left completely untouched"
  done
  for wtp in ${locked_skipped[@]+"${locked_skipped[@]}"}; do
    warn "  SKIP   $wtp — locked worktree, left completely untouched"
  done
  say ""

  if [ "$dry" = 1 ]; then
    ok "Dry run — nothing was changed. Re-run without --dry-run to apply."
    return 0
  fi

  # ---- execute --------------------------------------------------------------
  i=0
  for line in ${to_adopt[@]+"${to_adopt[@]}"}; do
    wtp="$(printf '%s' "$line" | cut -d'|' -f2)"
    local slot="${free_slots[$i]}" dest; i=$((i+1))
    dest="$(slot_path "$slot")"
    say "Adopting $(basename "$wtp") as $slot"
    [ -e "$dest" ] && { warn "  $dest already exists — skipping"; continue; }

    local oldbr; oldbr="$(git -C "$wtp" rev-parse --abbrev-ref HEAD 2>/dev/null || echo HEAD)"
    mv "$wtp" "$dest" || { warn "  move failed (file in use? close editors/servers) — skipping"; continue; }
    git -C "$REPO" worktree repair "$(to_mixed "$dest")" >/dev/null 2>&1 || true
    git -C "$dest" rev-parse --git-dir >/dev/null 2>&1 \
      || { warn "  worktree broken after move; run: git -C \"$REPO\" worktree repair \"$dest\""; continue; }

    git_s "$slot" checkout --detach "$REMOTE/$BASE_BRANCH" >/dev/null 2>&1
    if [ "$oldbr" != "HEAD" ]; then
      git_s "$slot" branch -D "$oldbr" >/dev/null 2>&1 \
        || dim "  kept local branch $oldbr (not fully merged)"
    fi
    git_s "$slot" reset --hard "$REMOTE/$BASE_BRANCH" >/dev/null
    git_s "$slot" clean -fd >/dev/null          # never -x / -X

    local da; da="$(app_of "$dest")"
    # Verify each half independently, so a slot with a good vendor/ but no
    # node_modules/ does not pay for a pointless composer install too.
    if deps_ok_composer "$da"; then
      sha_of "$da/composer.lock" > "$STATE_DIR/$slot.composer.sha"
      sha_of "$da/composer.json" > "$STATE_DIR/$slot.composerjson.sha"
      ok "  composer: vendor/ verified against composer.lock — install skipped"
    else
      warn "  composer: vendor/ missing or does not match composer.lock"
      rm -f "$STATE_DIR/$slot.composer.sha" "$STATE_DIR/$slot.composerjson.sha"
    fi
    if [ "$skip_npm" = 1 ]; then
      # Deliberate: record the hash so npm is treated as up to date. Run
      # `npm ci` in <slot>/$APP_SUBDIR yourself the first time you build assets there.
      sha_of "$da/package-lock.json" > "$STATE_DIR/$slot.npm.sha"
      dim "  node: skipped by --skip-npm (no node_modules/ installed)"
    elif deps_ok_npm "$da"; then
      sha_of "$da/package-lock.json" > "$STATE_DIR/$slot.npm.sha"
      ok "  node: node_modules/ verified against package-lock.json — install skipped"
    else
      warn "  node: node_modules/ missing or does not match package-lock.json"
      rm -f "$STATE_DIR/$slot.npm.sha"
    fi
    sync_deps "$slot"

    if [ -d "$da" ] && [ ! -f "$da/.env" ] && [ -f "$(app_of "$REPO")/.env" ]; then
      cp "$(app_of "$REPO")/.env" "$da/.env"
      warn "  seeded $APP_SUBDIR/.env from the repo's — check DB_DATABASE and APP_URL"
    fi
    write_state "$slot" idle - -
    ok "  $slot ready at $dest"
  done

  if [ "$remove_others" = 1 ]; then
    for line in ${to_remove[@]+"${to_remove[@]}"}; do
      wtp="$(printf '%s' "$line" | cut -d'|' -f2)"
      # Only the working tree goes; branches and their commits stay in the repo.
      if git -C "$REPO" worktree remove "$(to_mixed "$wtp")" >/dev/null 2>&1; then
        ok "Removed stray $wtp"
      else
        warn "Could not remove $wtp — remove it by hand once nothing is using it"
      fi
    done
  fi

  say ""
  ok "Adoption done. Any remaining slots: $0 init   (existing slots are skipped)"
  cmd_status
}

# ----------------------------------------------------------------- verify ----
# Re-check dependencies in slots that already exist and record the lockfile
# hashes when they are genuinely satisfied. Use this after fixing a composer or
# PATH problem: it repairs the bookkeeping without reinstalling anything.
#
#   pool.sh verify                # check and record what is actually fine
#   pool.sh verify --assume-npm   # also mark node_modules as up to date
cmd_verify() {
  require_repo
  local assume_npm=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --assume-npm) assume_npm=1 ;;
      *) die "Unknown argument '$1'" ;;
    esac
    shift
  done
  mkdir -p "$STATE_DIR"
  local slot a bad=0
  for slot in $(slot_ids); do
    [ -d "$(slot_path "$slot")" ] || { dim "$slot: no directory, skipped"; continue; }
    a="$(app_path "$slot")"
    say "$slot"

    # Heal a slot left with state "unknown" — no .state file at all. This only
    # happens when an earlier adopt/init was interrupted before it reached the
    # write_state call for that slot (e.g. a script update landed mid-run).
    # Only auto-stamp it idle when that is PROVABLY safe: clean working tree and
    # HEAD exactly at the base branch. A genuinely claimed-but-uninitialized slot
    # would be on a ticket branch or have local changes, so this never
    # overwrites real in-progress work — it only fills in bookkeeping that was
    # never written for a slot that is, in fact, idle.
    if [ "$(state_of "$slot")" = "unknown" ]; then
      if [ -z "$(git_s "$slot" status --porcelain 2>/dev/null)" ] \
         && [ "$(git_s "$slot" rev-parse HEAD 2>/dev/null)" = "$(git -C "$REPO" rev-parse "$REMOTE/$BASE_BRANCH" 2>/dev/null)" ]; then
        write_state "$slot" idle - -
        ok "  state: was unknown (interrupted adopt/init) — clean and at base, marked idle"
      else
        warn "  state: unknown, and NOT clean/at-base — leaving as-is, check by hand:"
        warn "    git -C \"$(slot_path "$slot")\" status"
      fi
    fi

    if deps_ok_composer "$a"; then
      sha_of "$a/composer.lock" > "$STATE_DIR/$slot.composer.sha"
      sha_of "$a/composer.json" > "$STATE_DIR/$slot.composerjson.sha"
      ok "  composer: vendor/ matches composer.lock — recorded, no install needed"
    else
      warn "  composer: cannot verify vendor/ against composer.lock"
      rm -f "$STATE_DIR/$slot.composer.sha" "$STATE_DIR/$slot.composerjson.sha"
      bad=1
    fi
    if [ "$assume_npm" = 1 ]; then
      sha_of "$a/package-lock.json" > "$STATE_DIR/$slot.npm.sha"
      dim "  node: marked up to date without installing (--assume-npm)"
    elif deps_ok_npm "$a"; then
      sha_of "$a/package-lock.json" > "$STATE_DIR/$slot.npm.sha"
      ok "  node: node_modules/ matches package-lock.json — recorded"
    else
      warn "  node: node_modules/ missing or stale (run npm ci in $a when you need assets)"
      rm -f "$STATE_DIR/$slot.npm.sha"
    fi
  done
  say ""
  if [ "$bad" = 0 ]; then ok "All slots verified — claims will not trigger an install."
  else warn "Some slots could not be verified; run $0 preflight to see why."; fi
}

# -------------------------------------------------------------------- watch --
# A live-refreshing status view for a terminal you leave open, since there is
# no background process on this machine to push updates anywhere else.
#
#   pool.sh watch              # refresh every 5s
#   pool.sh watch 15           # refresh every 15s
cmd_watch() {
  require_repo
  local interval="${1:-5}"
  case "$interval" in ''|*[!0-9]*) die "Interval must be a whole number of seconds (got '$interval')" ;; esac
  trap 'printf "\n"; ok "Stopped watching."; exit 0' INT
  while true; do
    command -v clear >/dev/null 2>&1 && clear || printf '\033[2J\033[H'
    say "pool watch — every ${interval}s — Ctrl-C to stop — $(date -u +%Y-%m-%dT%H:%M:%SZ)"
    say ""
    cmd_status
    sleep "$interval"
  done
}

# ------------------------------------------------------------------- init ----
cmd_init() {
  require_repo
  mkdir -p "$SLOTS_DIR" "$STATE_DIR"
  git -C "$REPO" fetch --prune "$REMOTE"

  local env_template=""
  for cand in "$(app_of "$REPO")/.env" "$(app_of "$REPO")/.env.example"; do
    [ -f "$cand" ] && env_template="$cand" && break
  done
  [ -n "$env_template" ] || warn "No .env or .env.example in $REPO — slots will start without one."

  local i n=0
  for i in $(seq 1 "$SLOT_COUNT"); do
    local slot="$SLOT_PREFIX$i" p; p="$(slot_path "$slot")"
    if [ -d "$p/.git" ] || [ -f "$p/.git" ]; then
      dim "$slot already exists, skipping create"
    else
      say "Creating $slot …"
      git -C "$REPO" worktree add --detach "$p" "$REMOTE/$BASE_BRANCH"
      n=$((n+1))
    fi

    local pa; pa="$(app_of "$p")"
    if [ -n "$env_template" ] && [ -d "$pa" ] && [ ! -f "$pa/.env" ]; then
      cp "$env_template" "$pa/.env"
      # APP_URL is left exactly as the template had it: the app may be served
      # by Herd/Valet (a .test hostname per linked folder) or by
      # `php artisan serve`. Guessing a port here would only break that.
      ok "$slot: seeded ${APP_SUBDIR:-.}/.env — review DB_DATABASE and APP_URL"
      if command -v herd >/dev/null 2>&1; then
        dim "     own hostname: (cd $p && herd link ${slot})   →  http://${slot}.test"
      elif command -v valet >/dev/null 2>&1; then
        dim "     own hostname: (cd $p && valet link ${slot})  →  http://${slot}.test"
      else
        dim "     to browse it: (cd $(app_of "$p") && php artisan serve --port=<free port>)"
      fi
      warn "$slot: .env DB_* still points at the shared database — give it its own"
      warn "     DB_DATABASE if you run migrations, or slots will corrupt each other."
    fi

    say "$slot: syncing dependencies"
    rm -f "$STATE_DIR/$slot".*.sha 2>/dev/null || true
    sync_deps "$slot"
    write_state "$slot" idle - -
    ok "$slot ready at $p"
  done

  say ""
  ok "Pool ready: $SLOT_COUNT slots under $SLOTS_DIR"
  dim "Disk used: $(du -sh "$SLOTS_DIR" 2>/dev/null | cut -f1)"
}

# ----------------------------------------------------------------- status ----
cmd_status() {
  require_repo
  git -C "$REPO" fetch --prune "$REMOTE" >/dev/null 2>&1 || warn "fetch failed — showing cached refs"
  local base_sha; base_sha="$(git -C "$REPO" rev-parse --short "$REMOTE/$BASE_BRANCH" 2>/dev/null || echo '?')"
  say "base $REMOTE/$BASE_BRANCH @ $base_sha"
  printf '%-11s %-9s %-10s %-34s %-7s %s\n' SLOT STATE TICKET BRANCH/HEAD DIRTY BASE
  local slot
  for slot in $(slot_ids); do
    local p; p="$(slot_path "$slot")"
    if [ ! -d "$p" ]; then printf '%-11s %-9s %s\n' "$slot" "MISSING" "run: pool.sh init"; continue; fi
    local st tk br dirty head onbase
    st="$(read_state "$slot" | cut -f1)"; tk="$(read_state "$slot" | cut -f2)"
    head="$(git_s "$slot" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
    [ "$head" = "HEAD" ] && head="detached@$(git_s "$slot" rev-parse --short HEAD)"
    dirty="clean"; [ -n "$(git_s "$slot" status --porcelain 2>/dev/null)" ] && dirty="DIRTY"
    [ -f "$STATE_DIR/$slot.armed" ] && st="$st*"   # * = armed for auto-release
    onbase="-"
    [ "$(git_s "$slot" rev-parse HEAD 2>/dev/null)" = "$(git -C "$REPO" rev-parse "$REMOTE/$BASE_BRANCH" 2>/dev/null)" ] && onbase="at-base"
    printf '%-11s %-9s %-10s %-34s %-7s %s\n' "$slot" "$st" "${tk:--}" "$head" "$dirty" "$onbase"
  done
}

first_idle() {
  local slot
  for slot in $(slot_ids); do
    [ -d "$(slot_path "$slot")" ] || continue
    [ "$(state_of "$slot")" = "idle" ] || continue
    [ -z "$(git_s "$slot" status --porcelain 2>/dev/null)" ] || continue
    echo "$slot"; return 0
  done
  return 1
}

# Is some slot already claimed (or mid-claim) for this ticket? Guards against
# two sessions running `claim abc-40` at nearly the same moment and each
# thinking they're first — without this, both would succeed, one per slot,
# and you'd end up with two worktrees silently diverging on the same ticket.
find_ticket_slot() {
  local want="$1" slot tk
  for slot in $(slot_ids); do
    [ -d "$(slot_path "$slot")" ] || continue
    tk="$(read_state "$slot" | cut -f2)"
    [ "$tk" = "$want" ] && { echo "$slot"; return 0; }
  done
  return 1
}

# ------------------------------------------------------------------ claim ----
cmd_claim() {
  require_repo
  local ticket="${1:-}"; shift || true
  [ -n "$ticket" ] || die "usage: pool.sh claim abc-40 [--resume|--release-dev]"
  ticket="$(printf '%s' "$ticket" | tr 'A-Z' 'a-z')"
  # shellcheck disable=SC2254  # TICKET_PATTERN is a glob on purpose
  case "$ticket" in $TICKET_PATTERN) : ;; *) die "Ticket must match '$TICKET_PATTERN' (got '$ticket') — see POOL_TICKET_PATTERN" ;; esac
  case "$ticket" in *[!a-z0-9._-]*) die "Ticket key '$ticket' has characters a branch name cannot carry" ;; esac

  local mode="new"
  case "${1:-}" in
    --resume)      mode="resume" ;;
    --release-dev) mode="release-dev" ;;
    "")            : ;;
    *)             die "Unknown option ${1}" ;;
  esac

  # ---- pick + reserve a slot, all under the lock -----------------------------
  # This is the only part that must be atomic across concurrent `claim` calls:
  # "is a slot already idle/free for this ticket" has to be answered and acted
  # on as one step, or two sessions racing each other can both read the same
  # answer and both proceed. Everything after this block (fetch, checkout,
  # dependency sync) is comparatively slow and does NOT need the lock — it only
  # touches the slot this process just reserved for itself.
  local slot existing
  pool_lock_acquire
  if existing="$(find_ticket_slot "$ticket")"; then
    pool_lock_release
    warn "Current pool:"; cmd_status
    die "$ticket is already claimed in $existing — probably by another session racing this one. cd into that slot instead of claiming again."
  fi
  slot="$(first_idle)" || {
    pool_lock_release
    warn "No idle slot. Current pool:"; cmd_status
    die "Free one with: pool.sh release <slot>   (do NOT add worktrees by hand — raise POOL_SLOT_COUNT instead)"
  }
  # Reserve immediately, still holding the lock: a concurrent claim in another
  # session must see this slot as taken the instant it's picked, not only after
  # the slower git work below finishes.
  write_state "$slot" claimed "$ticket" "(reserving)"
  pool_lock_release

  local p; p="$(slot_path "$slot")"
  git -C "$REPO" fetch --prune "$REMOTE"

  local branch
  case "$mode" in
    new)
      branch="$(render_branch "$BRANCH_TEMPLATE" "$ticket")"
      if git -C "$REPO" show-ref --verify --quiet "refs/remotes/$REMOTE/$branch"; then
        write_state "$slot" idle - -
        die "$branch already exists on $REMOTE — use --resume instead. (reservation released)"
      fi
      git_s "$slot" checkout -b "$branch" "$REMOTE/$BASE_BRANCH" \
        || { write_state "$slot" idle - -; die "checkout failed in $slot — reservation released, nothing left claimed."; }
      ;;
    resume)
      branch="$(render_branch "$BRANCH_TEMPLATE" "$ticket")"
      if ! git -C "$REPO" show-ref --verify --quiet "refs/remotes/$REMOTE/$branch"; then
        write_state "$slot" idle - -
        die "$REMOTE/$branch does not exist — claim it as new instead. (reservation released)"
      fi
      git_s "$slot" checkout -B "$branch" "$REMOTE/$branch" \
        || { write_state "$slot" idle - -; die "checkout failed in $slot — reservation released, nothing left claimed."; }
      ;;
    release-dev)
      [ -n "$DEV_BRANCH" ] || { write_state "$slot" idle - -; die "--release-dev needs POOL_DEV_BRANCH set in pool.conf. (reservation released)"; }
      branch="$(render_branch "$RELEASE_BRANCH_TEMPLATE" "$ticket")"
      git_s "$slot" checkout -b "$branch" "$REMOTE/$DEV_BRANCH" \
        || { write_state "$slot" idle - -; die "checkout failed in $slot — reservation released, nothing left claimed."; }
      warn "Release branch is based on $DEV_BRANCH, not $BASE_BRANCH — a dependency"
      warn "install here is expected if dev and prod lockfiles differ."
      ;;
  esac

  say "$slot: on $branch"
  sync_deps "$slot"
  write_state "$slot" claimed "$ticket" "$branch"
  say ""
  ok "Claimed $slot for $ticket"
  say "cd $p"
}

# ------------------------------------------------------------------- park ----
cmd_park() {
  local slot="${1:-}"; [ -n "$slot" ] || die "usage: pool.sh park slot-2"
  local br tk
  br="$(git_s "$slot" rev-parse --abbrev-ref HEAD)"
  tk="$(read_state "$slot" | cut -f2)"
  write_state "$slot" pushed "$tk" "$br"
  ok "$slot parked on $br — branch kept for review fixes. Release it after the MR merges."
}

# ---------------------------------------------------------------- release ----
cmd_release() {
  require_repo
  local slot="" no_install=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --no-install) no_install=1 ;;
      "$SLOT_PREFIX"*)  slot="$1" ;;
      *)            die "Unknown argument '$1'" ;;
    esac
    shift
  done
  [ -n "$slot" ] || die "usage: pool.sh release slot-2 [--no-install]"
  local p; p="$(slot_path "$slot")"
  [ -d "$p" ] || die "$slot does not exist"

  local branch; branch="$(git_s "$slot" rev-parse --abbrev-ref HEAD)"
  if [ "$branch" = "HEAD" ]; then
    dim "$slot is already detached; resetting to base only."
  else
    git -C "$REPO" fetch --prune "$REMOTE"
    local local_sha remote_sha
    local_sha="$(git_s "$slot" rev-parse HEAD)"
    remote_sha="$(git -C "$REPO" rev-parse --verify -q "refs/remotes/$REMOTE/$branch" || echo 'none')"
    if [ "$remote_sha" = "none" ]; then
      die "$branch has never been pushed. Push it first — releasing now would lose the commit."
    fi
    if [ "$local_sha" != "$remote_sha" ]; then
      die "$slot HEAD ($(echo "$local_sha" | cut -c1-8)) != $REMOTE/$branch ($(echo "$remote_sha" | cut -c1-8)). Push first."
    fi
    ok "verified: $branch is fully on $REMOTE"
  fi

  # Warn about state git cannot roll back.
  local mig
  mig="$(git_s "$slot" diff --name-only "$REMOTE/$BASE_BRANCH"...HEAD -- database/migrations 2>/dev/null | wc -l | tr -d ' ')"
  if [ "${mig:-0}" -gt 0 ]; then
    warn "This branch touched $mig migration file(s)."
    warn "git reset will NOT roll those back — the database for $slot stays ahead of the code."
    warn "Handle the DB yourself before using this slot again."
  fi

  local dirty; dirty="$(git_s "$slot" status --porcelain)"
  if [ -n "$dirty" ]; then
    warn "$slot has uncommitted changes that will be discarded:"
    printf '%s\n' "$dirty" | sed 's/^/    /'
    printf 'Continue? [y/N] '; read -r a; case "$a" in y|Y) : ;; *) die "aborted" ;; esac
  fi

  # Breadcrumb so `claim <ticket> --resume` is always possible after the drop.
  if [ "$branch" != "HEAD" ]; then
    printf '%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$slot" "$branch" \
      "$(git_s "$slot" rev-parse HEAD)" >> "$STATE_DIR/released.log"
  fi

  git_s "$slot" checkout --detach "$REMOTE/$BASE_BRANCH"
  if [ "$branch" != "HEAD" ]; then
    git_s "$slot" branch -D "$branch"
  fi
  git_s "$slot" reset --hard "$REMOTE/$BASE_BRANCH"
  git_s "$slot" clean -fd          # NO -x / -X: keeps vendor, node_modules, .env
  if [ "$no_install" = 1 ]; then
    dim "  deps: install deferred to next claim (--no-install)"
  else
    sync_deps "$slot"
  fi
  rm -f "$STATE_DIR/$slot.armed"
  write_state "$slot" idle - -
  ok "$slot released and warm at $REMOTE/$BASE_BRANCH ($(git_s "$slot" rev-parse --short HEAD))"
}

# ------------------------------------------------------- arm / disarm ---------
# A slot must be ARMED before the post-push hook is allowed to reset it.
# This is what stops a mid-ticket WIP push from wiping your work.
cmd_arm() {
  local slot="${1:-}"; [ -n "$slot" ] || die "usage: pool.sh arm slot-2"
  [ -d "$(slot_path "$slot")" ] || die "$slot does not exist"
  local br; br="$(git_s "$slot" rev-parse --abbrev-ref HEAD)"
  [ "$br" != "HEAD" ] || die "$slot is detached — nothing to arm."
  : > "$STATE_DIR/$slot.armed"
  ok "$slot armed on $br — the next SUCCESSFUL push of this branch auto-releases it."
  dim "Cancel with: pool.sh disarm $slot"
}

cmd_disarm() {
  local slot="${1:-}"; [ -n "$slot" ] || die "usage: pool.sh disarm slot-2"
  rm -f "$STATE_DIR/$slot.armed"
  ok "$slot disarmed — pushes will no longer auto-release it."
}

# ---------------------------------------------------------------- refresh ----
cmd_refresh() {
  require_repo
  git -C "$REPO" fetch --prune "$REMOTE"
  local slot touched=0
  for slot in $(slot_ids); do
    [ -d "$(slot_path "$slot")" ] || continue
    [ "$(state_of "$slot")" = "idle" ] || { dim "$slot: $(state_of "$slot"), skipped"; continue; }
    [ -z "$(git_s "$slot" status --porcelain)" ] || { warn "$slot: dirty, skipped"; continue; }
    say "$slot: pulling $BASE_BRANCH"
    git_s "$slot" checkout --detach "$REMOTE/$BASE_BRANCH" >/dev/null 2>&1
    git_s "$slot" reset --hard "$REMOTE/$BASE_BRANCH" >/dev/null
    git_s "$slot" clean -fd >/dev/null
    sync_deps "$slot"
    touched=$((touched+1))
  done
  ok "Refreshed $touched idle slot(s) to $REMOTE/$BASE_BRANCH"
}

# ---------------------------------------------------------------- on-push ----
# PostToolUse hook entry point. Reads the hook JSON payload on stdin and reacts
# to two distinct events:
#
#   1. An MR was created for a slot's branch (a `git push -o merge_request.create`
#      / `--push-option=merge_request.create`, or an MCP call whose tool name
#      looks like create_merge_request). This UNCONDITIONALLY releases that
#      slot — no `arm` needed. This is the policy: a slot's job ends the moment
#      its branch has an open MR; review-fix work later just re-claims
#      (`pool.sh claim <ticket> --resume`).
#   2. A plain push with no MR attached. This only releases a slot that was
#      explicitly `arm`ed first — unarmed WIP pushes never trigger anything.
#
# Deliberately conservative: anything it is not sure about is a no-op plus a log
# line, and it never acts on a failed tool call.
cmd_on_push() {
  local payload; payload="$(cat)"
  mkdir -p "$STATE_DIR"
  local hooklog="$STATE_DIR/hook.log"

  # --- read fields without requiring jq -------------------------------------
  _j() {  # _j <dotted.path>
    if command -v python3 >/dev/null 2>&1; then
      printf '%s' "$payload" | python3 -c '
import json,sys
try: d=json.load(sys.stdin)
except Exception: sys.exit(0)
for k in sys.argv[1].split("."):
    if isinstance(d,dict) and k in d: d=d[k]
    else: sys.exit(0)
print(d if isinstance(d,str) else json.dumps(d))
' "$1"
    elif command -v jq >/dev/null 2>&1; then
      printf '%s' "$payload" | jq -r --arg p "$1" 'getpath($p|split("."))
        | if type=="string" then . elif .==null then empty else tojson end' 2>/dev/null
    fi
  }

  local tool cwd_in out_type cmd inputs
  tool="$(_j tool_name)"; cwd_in="$(_j cwd)"
  out_type="$(_j tool_output.type)"
  cmd="$(_j tool_input.command)"
  inputs="$(_j tool_input)"

  printf '%s\t%s\tcwd=%s\tout=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${tool:-?}" \
    "${cwd_in:-?}" "${out_type:-?}" >> "$hooklog"

  # Fail closed and say so: no tool_name means the payload didn't parse, and a
  # silent no-op here would look identical to "this wasn't a push".
  if [ -z "$tool" ]; then
    printf '  -> PAYLOAD UNPARSEABLE (no tool_name) — no action taken\n' >> "$hooklog"
    exit 0
  fi

  _emit() {  # _emit <message-for-claude>
    printf '{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":%s}}\n' \
      "$(printf '%s' "$1" | python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))' 2>/dev/null \
         || printf '"%s"' "$1")"
    exit 0
  }

  # --- 1. what happened: a push, an MR creation, or neither? ----------------
  local is_push=0 is_mr_created=0
  case "$tool" in
    Bash)
      printf '%s' "$cmd" | grep -Eq '(^|[;&|]|&&)[[:space:]]*git([[:space:]]+-[^[:space:]]+)*[[:space:]]+push' \
        && is_push=1
      # `git push -o merge_request.create` / `--push-option=merge_request.create`
      # creates the MR as part of the push itself.
      [ "$is_push" = 1 ] && printf '%s' "$cmd" | grep -Eqi 'merge_request\.create' \
        && is_mr_created=1 ;;
    mcp__*)
      # Custom GitLab MCP: match on the tool name. Add your server's verbs here
      # if they differ — every unmatched mcp__ tool name is logged above so you
      # can read the real name out of .pool/hook.log after one call.
      printf '%s' "$tool" | grep -Eqi 'push|commit_files|create_commit|update_branch' \
        && is_push=1
      printf '%s' "$tool" | grep -Eqi 'create_merge_request|merge_?request.*creat|creat.*merge_?request' \
        && is_mr_created=1 ;;
  esac
  { [ "$is_push" = 1 ] || [ "$is_mr_created" = 1 ]; } || exit 0

  # --- 2. did it succeed? ---------------------------------------------------
  if [ "$out_type" = "error" ]; then
    printf '  -> call FAILED, no action\n' >> "$hooklog"
    exit 0
  fi
  # A call can "succeed" as a tool call while the actual operation was rejected.
  local text; text="$(_j tool_output.text)"
  if printf '%s' "$text" | grep -Eqi '\[rejected\]|failed to push|non-fast-forward|403 from proxy|already exists|failed to create|not authorized|forbidden'; then
    printf '  -> rejected by remote, no action\n' >> "$hooklog"
    exit 0
  fi

  # --- 3. which slot? -------------------------------------------------------
  local slot=""
  case "$cwd_in" in
    "$SLOTS_DIR"/*)
      slot="${cwd_in#"$SLOTS_DIR"/}"; slot="${slot%%/*}"
      # SLOTS_DIR may be a shared parent holding the repo and other projects.
      is_slot "$slot" || slot="" ;;
  esac
  if [ -z "$slot" ]; then
    # MCP call via the API: cwd may be the main checkout. Fall back to matching
    # each slot's checked-out branch name, found anywhere in the tool input.
    # An MR-creation event searches every slot (release is unconditional for
    # that event); a plain push only searches armed slots, to keep an unarmed
    # WIP push a no-op as before. A slot sitting on the base branch never
    # matches: that name appears in nearly every MR payload as the target.
    local haystack s
    haystack="$inputs $text"
    for s in $(slot_ids); do
      [ "$is_mr_created" = 1 ] || [ -f "$STATE_DIR/$s.armed" ] || continue
      local sb; sb="$(git_s "$s" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '')"
      case "$sb" in ""|HEAD|"$BASE_BRANCH"|"$DEV_BRANCH") continue ;; esac
      local sb_re; sb_re="$(printf '%s' "$sb" | sed 's/[.[\*^$]/\\&/g')"
      # Here-string, not a pipe: under pipefail an early `grep -q` exit can
      # SIGPIPE the writer and turn a match into a failure.
      if grep -Eq "(^|[^A-Za-z0-9._/-])${sb_re}([^A-Za-z0-9._/-]|$)" <<<"$haystack"; then
        slot="$s"; break
      fi
    done
  fi
  if [ -z "$slot" ] || ! is_slot "$slot" || [ ! -d "$(slot_path "$slot")" ]; then
    printf '  -> could not resolve a slot, no action\n' >> "$hooklog"
    exit 0
  fi

  # --- 4. gate: an MR-creation event always proceeds; a plain push needs arm --
  if [ "$is_mr_created" != 1 ] && [ ! -f "$STATE_DIR/$slot.armed" ]; then
    printf '  -> %s not armed, left alone (plain push, no MR)\n' "$slot" >> "$hooklog"
    _emit "Push succeeded in $slot, which is NOT armed for auto-release (treated as a work-in-progress push with no MR attached, so nothing was reset). If this ticket is finished, run: pool.sh arm $slot && pool.sh release $slot"
  fi

  # --- 5. release ----------------------------------------------------------
  local branch; branch="$(git_s "$slot" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
  local why; if [ "$is_mr_created" = 1 ]; then why="its merge request was created"; else why="a successful push of an armed slot"; fi
  local out
  if out="$("$0" release "$slot" --no-install 2>&1 </dev/null)"; then
    printf '  -> released %s (%s) — %s\n' "$slot" "$branch" "$why" >> "$hooklog"
    _emit "Auto-released $slot because $why ($branch): local branch dropped, slot reset to $REMOTE/$BASE_BRANCH with dependencies intact. Dependency install (if any) is deferred to the next claim. To get the branch back: pool.sh claim <ticket> --resume. Do not re-run any release step for this slot."
  else
    printf '  -> release REFUSED for %s: %s\n' "$slot" "$(printf '%s' "$out" | tr '\n' ' ')" >> "$hooklog"
    _emit "Auto-release of $slot was refused and the slot is UNCHANGED. Reason: $(printf '%s' "$out" | tr '\n' ' ' | tail -c 400). Do not force it — resolve the cause first."
  fi
}

# ----------------------------------------------------------------- doctor ----
# Environment preflight — run this BEFORE init. Everything init needs must be on
# PATH in this shell, which on Windows means running it from Git Bash, not
# PowerShell or cmd.
cmd_preflight() {
  local fail=0
  say "── shell & tools ──"
  say "  uname:  $(uname -s 2>/dev/null || echo unknown)"
  say "  bash:   ${BASH_VERSION:-not bash!}"
  local t
  for t in git php composer npm node; do
    if command -v "$t" >/dev/null 2>&1; then
      ok "  $t → $(command -v "$t")"
    else
      warn "  $t NOT on PATH — init will skip or fail the step that needs it"
      [ "$t" = git ] && fail=1
      # composer IS a PHP script: without php on PATH every composer step fails,
      # including the dry-run check adopt uses to verify vendor/.
      [ "$t" = php ] && { warn "  → composer cannot run at all without php; fix this before adopt"; fail=1; }
    fi
  done

  say ""
  say "── this script's line endings ──"
  if head -1 "$0" | od -c 2>/dev/null | grep -q '\\r'; then
    warn "  CRLF detected — bash will fail with \$'\\r': command not found."
    warn "  Fix: git config --global core.autocrlf input, then re-save as LF."
    fail=1
  else
    dim "  LF, good"
  fi

  say ""
  say "── paths ──"
  say "  POOL_ROOT  $POOL_ROOT"
  say "  REPO       $REPO"
  say "  SLOTS_DIR  $SLOTS_DIR"
  say "  STATE_DIR  $STATE_DIR"
  say "  slots      $(slot_ids | paste -sd' ' -)"
  say "  APP_SUBDIR $APP_SUBDIR${APP_SUBDIR:+   (composer/npm/artisan run in <slot>/$APP_SUBDIR)}"
  [ -n "$COMPOSER_EXTRA" ] && dim "  composer flags: $COMPOSER_EXTRA"
  if [ -d "$REPO/.git" ]; then
    ok "  repo found"
    if [ -f "$(app_of "$REPO")/composer.json" ]; then
      ok "  app found at ${APP_SUBDIR:-<repo root>}/composer.json"
      # The check that actually matters: can composer read this lock file on
      # THIS machine? A platform-req failure here breaks every slot silently.
      if command -v composer >/dev/null 2>&1 && command -v php >/dev/null 2>&1; then
        local cout
        if cout="$( cd "$(app_of "$REPO")" && composer install --dry-run --no-interaction $COMPOSER_EXTRA 2>&1 )"; then
          ok "  composer can verify composer.lock on this machine"
        else
          warn "  composer CANNOT verify composer.lock here:"
          printf '%s\n' "$cout" | grep -Ei 'missing from your system|requires|not contain a compatible' | head -4 | sed 's/^/      /'
          warn "  add the missing extension to POOL_COMPOSER_EXTRA in .conveyor/pool.conf, e.g."
          warn "    POOL_COMPOSER_EXTRA=\"--ignore-platform-req=ext-pcntl --ignore-platform-req=ext-foo\""
          fail=1
        fi
      fi
    else
      warn "  no composer.json under ${APP_SUBDIR:-<repo root>}/ — set POOL_APP_SUBDIR to the"
      warn "  directory that holds composer.json/artisan, or \"\" if it is the repo root"; fail=1
    fi
    say "  branches:  $(git -C "$REPO" branch -r --format='%(refname:short)' 2>/dev/null | paste -sd' ' - | cut -c1-160)"
  else
    warn "  no repo at REPO — set POOL_REPO in .conveyor/pool.conf, or run from inside the repo"; fail=1
  fi
  for b in "$BASE_BRANCH" ${DEV_BRANCH:+"$DEV_BRANCH"}; do
    git -C "$REPO" rev-parse --verify -q "refs/remotes/$REMOTE/$b" >/dev/null 2>&1 \
      && ok "  $REMOTE/$b exists" || warn "  $REMOTE/$b NOT found (fetch first?)"
  done

  say ""
  say "── existing worktrees ──"
  git -C "$REPO" worktree list 2>/dev/null || true

  say ""
  if [ "$fail" = 0 ]; then ok "Preflight clean — next: $0 adopt --dry-run"
  else warn "Fix the items above before running init."; fi
}

cmd_doctor() {
  require_repo
  local want_disk=0
  while [ $# -gt 0 ]; do
    case "$1" in
      --disk) want_disk=1 ;;
      *) die "Unknown argument '$1' (doctor takes only --disk)" ;;
    esac
    shift
  done
  say "── worktrees git knows about ──"
  git -C "$REPO" worktree list
  say ""
  say "── strays (worktrees that are not pool slots) ──"
  local wt base found_stray=0
  while read -r wt; do
    [ -n "$wt" ] || continue
    [ "$wt" = "$(to_unix "$REPO")" ] && continue
    base="$(basename "$wt")"
    if ! is_slot "$base"; then
      warn "$wt"
      dim "    remove with: git -C \"$REPO\" worktree remove \"$(to_mixed "$wt")\""
      found_stray=1
    fi
  done <<EOF
$(worktree_paths)
EOF
  [ "$found_stray" = 0 ] && dim "none"
  dim "(strays are leftovers from the old one-worktree-per-ticket flow; removing"
  dim " them is safe and is the ONE case where git worktree remove is allowed)"
  say ""
  say "── stale lock files ──"
  local found=0 f
  for f in "$REPO/.git/index.lock" "$REPO/.git/HEAD.lock"; do
    [ -e "$f" ] && { warn "$f"; found=1; }
  done
  find "$REPO/.git/worktrees" -name '*.lock' 2>/dev/null | while read -r f; do warn "$f"; done
  [ "$found" = 0 ] && dim "none in the main repo"
  local claimlock; claimlock="$(_pool_lock_path)"
  if [ -d "$claimlock" ]; then
    local lpid=""; [ -f "$claimlock/pid" ] && lpid="$(cat "$claimlock/pid" 2>/dev/null || true)"
    if [ -n "$lpid" ] && kill -0 "$lpid" 2>/dev/null; then
      warn "$claimlock held by live pid $lpid — a claim/release is in progress, leave it"
    else
      warn "$claimlock is stale (pid $lpid not running) — safe to: rm -rf \"$claimlock\""
    fi
  fi
  say ""
  say "── stuck reservations (claim killed mid-way, e.g. kill -9 or crash) ──"
  local slot found_stuck=0
  for slot in $(slot_ids); do
    [ -d "$(slot_path "$slot")" ] || continue
    if [ "$(read_state "$slot" | cut -f3)" = "(reserving)" ]; then
      warn "$slot: reserved for $(read_state "$slot" | cut -f2) but the claim never finished checking out a branch."
      dim "    fix: pool.sh release $slot   (safe — the slot never left $BASE_BRANCH)"
      found_stuck=1
    fi
  done
  [ "$found_stuck" = 0 ] && dim "none"
  say ""
  say "── dirty slots ──"
  local slot
  for slot in $(slot_ids); do
    [ -d "$(slot_path "$slot")" ] || continue
    [ -n "$(git_s "$slot" status --porcelain 2>/dev/null)" ] && warn "$slot dirty" || dim "$slot clean"
  done
  say ""
  say "── disk (pool slots only) ──"
  if [ "$want_disk" = 1 ]; then
    local slot2
    for slot2 in $(slot_ids); do
      [ -d "$(slot_path "$slot2")" ] || continue
      # Printed BEFORE du runs: du over a slot's vendor/ + node_modules/ can take
      # a long time on Windows/Git Bash (MSYS' per-file stat is slow, especially
      # under real-time antivirus scanning) — tens of thousands of small files,
      # once per slot. Without this line the terminal goes silent right after
      # the section header above and looks hung even though it's just slow.
      printf '  %s: scanning…\r' "$slot2"
      local sz; sz="$(du -sh "$(slot_path "$slot2")" 2>/dev/null | cut -f1)"
      say "  $sz  $slot2"
    done
  else
    dim "  skipped — this is what used to make doctor hang for minutes on Windows"
    dim "  (du over vendor/ + node_modules/, once per slot, with no progress output)."
    dim "  Run 'pool.sh doctor --disk' if you actually need slot sizes."
  fi
}

# -------------------------------------------------------------------- main ---
# --fast / --full work on any command and in any position; strip them here so
# the per-command parsers never see them.
_kb_args=()
for _a in "$@"; do
  case "$_a" in
    --fast) DEPS_MODE=fast ;;
    --full) DEPS_MODE=full ;;
    *)      _kb_args+=("$_a") ;;
  esac
done
set -- ${_kb_args[@]+"${_kb_args[@]}"}
unset _kb_args _a

# Resolved settings, one KEY=value per line, for Conveyor's launcher and doctor.
# Touches nothing, and works before the repo or any slot exists.
cmd_paths() {
  printf 'REPO=%s\nSLOTS_DIR=%s\nSTATE_DIR=%s\nSLOT_PREFIX=%s\nSLOT_COUNT=%s\n' \
    "$REPO" "$SLOTS_DIR" "$STATE_DIR" "$SLOT_PREFIX" "$SLOT_COUNT"
  printf 'BASE_BRANCH=%s\nDEV_BRANCH=%s\nAPP_SUBDIR=%s\nBRANCH_TEMPLATE=%s\n' \
    "$BASE_BRANCH" "$DEV_BRANCH" "$APP_SUBDIR" "$BRANCH_TEMPLATE"
}

case "${1:-}" in
  paths)   shift; cmd_paths "$@" ;;
  preflight) shift; cmd_preflight "$@" ;;
  adopt)   shift; cmd_adopt "$@" ;;
  verify)  shift; cmd_verify "$@" ;;
  watch)   shift; cmd_watch "$@" ;;
  init)    shift; cmd_init "$@" ;;
  status)  shift; cmd_status "$@" ;;
  claim)   shift; cmd_claim "$@" ;;
  park)    shift; cmd_park "$@" ;;
  release) shift; cmd_release "$@" ;;
  arm)     shift; cmd_arm "$@" ;;
  disarm)  shift; cmd_disarm "$@" ;;
  on-push) shift; cmd_on_push "$@" ;;
  refresh) shift; cmd_refresh "$@" ;;
  doctor)  shift; cmd_doctor "$@" ;;
  *) sed -n '2,42p' "$0" | sed 's/^# \{0,1\}//' ;;
esac
