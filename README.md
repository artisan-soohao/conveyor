# Conveyor

Takes tickets assigned to you off a tracker queue and walks each one to an open
merge request — one at a time — stopping loudly whenever it should not proceed.

**M0 status.** Skeleton, config schema, guardrail hooks, agent definitions and a
probing `doctor`. Nothing pushes. Nothing writes to the tracker except the
`needs-detail` comment. The orchestrator (`run`) is a stub.

## Install

Conveyor works in both the Claude Code CLI and Claude Desktop. While developing, load it off disk:

```bash
claude --plugin-dir /path/to/conveyor
```

Once stable, install it properly — this repo is its own marketplace:

```bash
/plugin marketplace add https://gitlab.com/<your-group>/conveyor.git
/plugin install conveyor
```

A scheduled task inherits no flags, so it needs the installed form. See
`INSTALL.md`.

## Set up a repo

```
/conveyor:init      # interview + probe, writes .conveyor/config.yml
/conveyor:doctor    # runs the checks. must pass before anything else.
```

`doctor` blocks on anything that would break an unattended run. That is the
point of it: an unattended run at 04:00 can only tell you it failed through a
ticket comment, so the discoveries belong at a moment when you are watching.

## Layout

```
.claude-plugin/plugin.json   manifest
schema/config.schema.json    the contract for .conveyor/config.yml
starters/                    per-stack config templates
agents/                      the five stage agents
hooks/hooks.json             the enforcement layer
hooks/lib/                   hook scripts
skills/conveyor-doctor/      the probing self-check
skills/conveyor-init/        repo interview
skills/conveyor-run/         orchestrator (stub in M0)
skills/adapters/jira/        capability -> tool bindings
tests/guardrails/            conformance suite: every deny must deny
```

## Design

The engine holds no project facts. Everything specific to a repo lives in that
repo's `.conveyor/config.yml`, and where a procedure is needed the config names
a skill the repo already owns rather than describing it. See the architecture
proposal for the reasoning.

Two rules worth knowing before reading further:

- **Sequential, always.** One ticket in flight, no parallel agents. This is a
  token-budget decision but it also deletes the claim race, index-lock
  contention and cross-agent file collisions outright.
- **No release contract, no push.** If the config's `release.contract` does not
  resolve, the run stops. The engine never improvises a git flow.
