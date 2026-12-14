# Changelog

## 0.2.0 — per-device review switch

Code review runs on the account of whoever runs Conveyor, so each machine now
opts in. Review is OFF unless `~/.conveyor2/review.on` exists
(`CONVEYOR_REVIEW=1`/`0` overrides).

- `review/engine.js` — `run`/`goals` exit 0 with `verdict: "skipped"` when off,
  so the run skill (§10) and the KB pre-push hook both skip.
- `skills/run/SKILL.md` — §10 checks the switch first; §11 green condition 3 is
  waived when review was skipped.
- `/conveyor-review` pane (`hooks/review-toggle.tsx`) — shows the state and
  flips the switch from the app.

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
