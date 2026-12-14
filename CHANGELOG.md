# Changelog

## Unreleased

- `pool-bin/pool.sh` — the worktree pool script now ships with the plugin, for
  macOS, Linux and Windows (Git Bash). Project settings live in a committed
  `.conveyor/pool.conf` (`POOL_*`), per-machine overrides in
  `~/.conveyor/pool.conf`; nothing KB-specific is built in any more
  (`starters/laravel-kb.pool.conf` carries the KB values). Old `kb-pool.sh`
  setups keep working: `KB_*` variables, `~/.kb-pool.conf` and an existing
  `.kb-pool` state folder are still read. New `pool.sh paths` prints the
  resolved settings.
- `{plugin}` in any config string resolves to the installed plugin's root, so
  `workspace.pool.script: "{plugin}/pool-bin/pool.sh"` works on every machine.
- The launcher no longer assumes `~/Herd`: it grants the plugin, the pool's
  slots folder and `~/.conveyor` (plus `~/Herd` if present, and any
  `--add-dir`).
- `pool-bin/SETUP.md` — setup steps for macOS and Windows; Herd is optional.

## 0.1.0 — M0

Skeleton, contract, and enforcement. Nothing pushes; nothing writes to the
tracker except the needs-detail comment.

- `schema/config.schema.json` — the project contract, with provider sub-block
  pairing enforced in both directions and `max_concurrent` rejected outright.
- `starters/laravel-kb.yml` — the KB config, filled in from the design decisions.
- Five agent definitions with write privileges separated: the implementer cannot
  touch tests, the test author cannot touch source, the reviewer cannot write.
- `hooks/` — the enforcement layer. Covers the MCP write path (`push_files`,
  `create_or_update_file`) as well as Bash, scans commits for secrets, and
  writes an attestation that the push check requires so a missing hook layer
  fails closed.
- `tests/guardrails/run.js` — 50 conformance cases. Every deny must deny; the
  guard must be inert outside a run so a human is never blocked.
- `skills/conveyor-doctor` — probes rather than reads: runs the pool script in a
  non-interactive shell, compares slot databases, starts the test harness,
  checks matcher syntax and line endings, runs the conformance suite. Blocks.
- `skills/conveyor-init`, `skills/conveyor-run` — init is complete; run is a
  stub that reports what it would do.

Known open, carried from the design: `escalate_once` has no journal state; there
is no post-merge story; and `stages.test.database.seed` names a seeder that
doctor will tell you whether you actually have.
