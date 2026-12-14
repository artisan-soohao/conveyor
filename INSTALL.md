# Installing Conveyor

Conveyor is a standard Claude plugin, so the same directory works in both the
**Claude Code CLI** and **Claude Desktop** — Desktop loads plugins that bundle
skills, hooks, slash commands and sub-agents exactly as the CLI does.

What differs is not the plugin. It is whether the process running it can reach
the machine your code lives on.

## Which surface can actually run it

| Surface | Works? | Why |
|---|---|---|
| Claude Code CLI | yes | Runs natively — sees PHP, composer, MySQL and the pool script |
| Claude Desktop → **Code** | yes | Same embedded engine, also native |
| Claude Desktop → **Cowork** | no | Isolated VM. Connected folders are mounted, but there is no PHP, no composer and no pool script in it |

`/conveyor:doctor` detects this itself and blocks with an explanation rather
than failing somewhere confusing, so you do not have to remember it.

## Install

### Option A — Claude Desktop (Settings → Plugins)

Add the marketplace, then install. No CLI flags, and it applies to both the
Cowork and Code surfaces at once.

```
Settings → Plugins → Add marketplace → GitHub repo → artisan-soohao/conveyor
```

Then install **conveyor** from the list.

### Option B — Claude Code CLI, from the marketplace

```
/plugin marketplace add artisan-soohao/conveyor
/plugin install conveyor
```

If you have installed before, the marketplace is cached — remove and re-add it
to force a fresh fetch:

```
/plugin marketplace remove artisan-tools
/plugin marketplace add artisan-soohao/conveyor
```

`artisan-tools` is the marketplace name from `marketplace.json`; `conveyor` is
the plugin name.

### Option C — while developing

```bash
claude --plugin-dir ~/Herd/conveyor
```

Loads straight off disk, no push and no cache. After editing, `/reload-plugins`
picks up the change without restarting. This is the right mode through M3: you
do not want to cut a release every time you adjust a signature pattern.

A local `--plugin-dir` plugin takes precedence over an installed one of the same
name for that session, so you can test changes without uninstalling first.

## Verify before you trust it

```bash
node ~/Herd/conveyor/tests/manifest.js         # structure + the names it will register
node ~/Herd/conveyor/tests/guardrails/run.js   # 50 conformance cases
claude plugin validate ~/Herd/conveyor         # the same check the installer runs
```

`tests/manifest.js` prints the slash commands each skill registers as, which is
worth reading — a skill folder that repeats the plugin name would register as
`/conveyor:conveyor-doctor`, and the check catches that.

Expect exactly four commands:

```
/conveyor:doctor  /conveyor:init  /conveyor:jira-adapter  /conveyor:run
```

## First run

```bash
mkdir -p ~/Herd/book-capital-e-commerce-system/.conveyor
cp ~/Herd/conveyor/starters/laravel-kb.yml \
   ~/Herd/book-capital-e-commerce-system/.conveyor/config.yml
cp ~/Herd/conveyor/starters/laravel-kb.pool.conf \
   ~/Herd/book-capital-e-commerce-system/.conveyor/pool.conf
```

The worktree pool script ships with the plugin (`pool-bin/pool.sh`) and runs
on macOS, Linux and Windows (Git Bash); the config reaches it as
`{plugin}/pool-bin/pool.sh`. Creating the slots is once per machine — see
[`pool-bin/SETUP.md`](pool-bin/SETUP.md). Herd is not required: any PHP,
composer and MySQL on `PATH` will do.

Then, from that repo:

```
/conveyor:doctor
```

**Expect NOT READY.** That is the design — it reports what would have broken at
04:00, at a moment when you are watching. Two placeholders in the starter config
need settling: `tracker.ops_ticket` and the seeder in
`stages.test.database.seed`. Doctor will tell you about the second.

`/conveyor:run` is a stub in M0. It reports what it would do and claims nothing.

## The one thing to understand before M1

The guardrails engage only when `CONVEYOR_RUN_DIR` is set by the runner. That is
deliberate — the hooks install user-wide and must never block your own work in
the same repository — but it makes the orchestrator setting that variable
load-bearing rather than incidental.

For a scheduled task, install properly (Option A or B). A scheduled run inherits
no `--plugin-dir` flag: it would start, find no Conveyor skills, and do nothing
quietly, which is the worst way for it to fail.
