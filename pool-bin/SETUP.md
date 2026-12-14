# The worktree pool — setup on macOS, Linux and Windows

`pool.sh` keeps N warm git worktrees ("slots") next to your repo, each with its
own `vendor/` and `node_modules/`, so a Conveyor run never waits on a fresh
`composer install`. It ships with Conveyor, so every machine runs the same
script; only the slots themselves are per machine.

## What you need

| | macOS | Windows |
|---|---|---|
| shell | the system `bash` (3.2 is enough) | **Git Bash**, not PowerShell, cmd or WSL |
| tools on `PATH` | `git`, `php`, `composer`, `node`/`npm` | same, visible from Git Bash |
| PHP | Herd, Valet, Homebrew (`brew install php composer`) — any works | Herd, or any PHP on `PATH` |
| database | a running MySQL whose user can create databases | same |

Herd is optional. The script only mentions it when printing how to give a slot
its own `.test` hostname, and falls back to Valet or `php artisan serve`.

Why Git Bash on Windows: git worktrees store absolute paths. Slots created from
WSL record `/mnt/c/...` paths that Windows git cannot follow.

## 1. Project settings — once per repo, committed

Copy `pool.conf.example` (or a starter's `*.pool.conf`, e.g.
`starters/laravel-kb.pool.conf`) to `<repo>/.conveyor/pool.conf`, fill it in and
commit it. Keep absolute paths out of it: Mac and Windows teammates share it.

In `.conveyor/config.yml`:

```yaml
workspace:
  provider: worktree-pool
  pool:
    script: "{plugin}/pool-bin/pool.sh"   # {plugin} = the installed Conveyor
    refresh: "{script} refresh"
    claim:   "{script} claim {ticket_lower}"
    release: "{script} release {slot}"
```

## 2. Per-machine overrides — optional

`~/.conveyor/pool.conf`, same format. Typical: `POOL_SLOT_COUNT=3` on a small
disk, or `POOL_SLOTS_DIR=/Volumes/fast/pool`.

Settings resolve in this order, later winning: `<repo>/.conveyor/pool.conf`,
`~/.kb-pool.conf` (legacy), `~/.conveyor/pool.conf`, `$POOL_CONF`, then the
environment.

## 3. Create the slots — once per machine

From the repo, in Terminal (macOS) or Git Bash (Windows). Set `P` to the
installed plugin's `pool-bin`; `paths` prints where everything will go:

```bash
P=$(ls -d ~/.claude/plugins/cache/*/conveyor/*/pool-bin | tail -1)
bash "$P/pool.sh" paths        # REPO, SLOTS_DIR, BASE_BRANCH, ... as resolved
bash "$P/pool.sh" preflight    # tools, repo, branches — fix anything it flags
bash "$P/pool.sh" init         # create the slots in <parent of repo>/pool/
bash "$P/pool.sh" status
```

Already have worktrees you want to reuse? `adopt --dry-run`, then `adopt`.

On Windows, close editors and terminals sitting in a slot before `adopt` or
`release`: Windows refuses to move or reset a folder another process holds.

Never copy slots between machines, and never `git worktree add`/`remove` them by
hand — use `init`, `release` and `doctor`.

## 4. The shared database

Each slot's `.env` starts as a copy of the template and points at the same
database. Conveyor runs tests in `kb_test_{slot}`-style per-slot databases (see
`test.database` in config.yml); if you also run migrations by hand in a slot,
give that slot its own `DB_DATABASE`.

## 5. Auto-release after push — optional

`post-push.sh` is a Claude Code PostToolUse hook: when a push succeeds in an
**armed** slot (`pool.sh arm slot-2`), or an MR is created from a slot, it
resets the slot to the base branch. Add it to `~/.claude/settings.json` with
the absolute path of your installed `pool-bin`:

macOS / Linux:

```json
{ "hooks": { "PostToolUse": [ { "matcher": "Bash|mcp__.*", "hooks": [
  { "type": "command", "timeout": 120,
    "command": "bash \"$HOME/.claude/plugins/cache/<marketplace>/conveyor/<version>/pool-bin/post-push.sh\"" }
] } ] } }
```

Windows — `bash.exe` must be named explicitly (`where bash` in cmd finds it):

```json
{ "hooks": { "PostToolUse": [ { "matcher": "Bash|mcp__.*", "hooks": [
  { "type": "command", "timeout": 120,
    "command": "\"C:\\Program Files\\Git\\bin\\bash.exe\" \"C:/Users/<you>/.claude/plugins/cache/<marketplace>/conveyor/<version>/pool-bin/post-push.sh\"" }
] } ] } }
```

The version folder changes when the plugin updates; re-point the hook then.
`<slots>/.pool/hook.log` records each call — after your first push, narrow the
matcher to the tool your MR flow actually uses.

## Moving from the old kb-pool.sh

Nothing to migrate by hand. The bundled script reads `KB_*` variables and
`~/.kb-pool.conf`, finds the repo from the current directory, and keeps using
an existing `<slots>/.kb-pool` state folder, so claimed slots stay claimed.
Change `workspace.pool.script` to `"{plugin}/pool-bin/pool.sh"`, add
`.conveyor/pool.conf`, and the old `~/Herd/.kb-pool-bin` can go.
