---
name: doctor
description: Verify that a repository is actually ready for an unattended Conveyor run — config, workspace, databases, test harness, guardrails. Use when setting Conveyor up in a repo, after changing .conveyor/config.yml, when a run failed for an unclear reason, or when the user says "conveyor doctor", "is this repo ready", "check my conveyor setup".
---

# Conveyor doctor

Verifies that what the config claims matches what the machine does. Blocks on
anything that would break a run at 04:00, because an unattended run can only
report failure through a ticket comment — so these discoveries belong at a
moment when someone is watching.

## Procedure

**1. Resolve the config to JSON.**

Read `.conveyor/config.yml` and write it as JSON to
`~/.conveyor/runs/_doctor/resolved-config.json`. This is not busywork: it is the
same artifact the orchestrator writes at claim time and the same one the hooks
read, so resolving it here exercises that path. Expand `~` in paths as you go.

If there is no `.conveyor/config.yml`, stop and run `init` instead.

**2. Validate it against the schema.**

Check it against `${CLAUDE_PLUGIN_ROOT}/schema/config.schema.json`. Report every
violation with its path. Two failures matter more than the rest:

- any `max_concurrent` key, or `runner.mode` other than `sequential`
- a workspace sub-block belonging to a provider other than the one named

The second almost always means the provider was changed and the rest was not,
which is why the schema rejects it rather than ignoring it.

**3. Run the probes.**

```bash
node "${CLAUDE_PLUGIN_ROOT}/skills/doctor/probe.js" \
  --config ~/.conveyor/runs/_doctor/resolved-config.json \
  --repo "$(pwd)"
```

This runs the pool script in a non-interactive shell, compares slot databases,
starts the test harness on an empty filter, checks hook line endings and
matcher syntax, and runs the guardrail conformance suite. Exit 1 means blocked.

**4. Confirm what the probe cannot.**

The probe checks files and commands. Two things need you:

- **Bound skills exist.** For each `release.contract` entry naming a skill, and
  each `stages.*.skill`, confirm that skill is actually available in this
  session. A config naming a skill nobody has is a run that stops at the push
  gate with a confusing message.
- **The MCP capabilities resolve.** Try one cheap read per capability the config
  needs — `tracker.search`, `tracker.get`, `scm.pr.create` — and report which
  concrete tool each bound to. There is no API for asking whether a server is
  connected, so probing is the only way. Report the binding table.

**5. Report.**

Lead with the verdict — ready, or not ready and how many blocking items. Then
the blocking items with their fixes, then warnings. Do not soften a blocking
item into a suggestion: the whole value of this command is that it says no.

## What counts as blocking

Anything that makes an unattended run fail, damage something, or lie:

- the pool script is unreachable from a non-interactive shell
- two workspaces share a `DB_DATABASE`, or the test database collides with a dev one
- the test command cannot start, or uses `--parallel` without `pcntl`
- a configured seeder does not exist
- `store.runs` is inside a workspace
- the release contract resolves to nothing
- a hook matcher contains an argument pattern, or the MCP write path is uncovered
- the conformance suite has any failure

Warnings are things a human could work around live: a missing `vendor/`, a slot
count that disagrees with the config, an unlocatable slot directory.
