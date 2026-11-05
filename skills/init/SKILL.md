---
name: init
description: Set up Conveyor in a repository — probe what can be inferred, interview the user about the rest, and write .conveyor/config.yml. Use when adding Conveyor to a new repo, or when the user says "conveyor init", "set up conveyor here", "onboard this repo".
---

# Conveyor init

Produces a `.conveyor/config.yml` for this repository. Infer everything you can;
ask only about what you cannot.

## First, probe

Do this before asking anything. Most of the config is discoverable, and asking
about something sitting in the repo reads as not having looked.

| Field | Where it comes from |
|---|---|
| stack, `app_subdir` | `composer.json` / `package.json` location, `artisan` |
| `scm.provider`, remote | `git remote -v` |
| `scm.default_base` | the most-merged-into branch in `git log --merges` |
| `scm.protected` | base branch plus anything matching `main\|master\|prod\|release` |
| `scm.branch_template` | the dominant shape in `git branch -r`, e.g. `agmo/kb-40` → `agmo/{ticket_lower}` |
| test command | `composer.json` scripts, `phpunit.xml`, `package.json` scripts |
| `release.contract` | a `.claude/skills/*` skill whose name suggests release or git flow; a `CLAUDE.md` section |
| `release.pipeline` | present only if `.gitlab-ci.yml` or `.github/workflows` exists |
| existing tooling | a worktree pool script, a `.env.example`, a seeder class |

Then pick a starter from `${CLAUDE_PLUGIN_ROOT}/starters/` and fill it in.

## Then interview — only the gaps

Ask about these, one at a time, with a recommendation each time:

1. **The tracker query.** Which project, and which statuses count as available.
   Default to everything assigned to the user that is not Done — issue type is
   deliberately not filtered, because teams use types differently and
   `tracker.classify` sorts by evidence instead.
2. **The workspace provider.** Recommend `worktree-pool` when a dependency
   install takes minutes; `worktree-ephemeral` when it takes seconds;
   `single` only for a repo nobody works in. If they choose `single`, insist on
   a dedicated clone — never the checkout they use.
3. **The ops ticket.** One fixed ticket key for run-by-run reporting. If they
   don't have one, offer to create it.
4. **The git identity.** A service account, not the user's own identity —
   otherwise they cannot approve their own MR and `git blame` credits them with
   code they never read.
5. **Anything the probe flagged as ambiguous**, such as two plausible base
   branches.

## Then write, and verify

Write `.conveyor/config.yml`. Set `autonomy.rung: 0` and every gate to `gated`
regardless of what they say — rung 0 writes nothing anywhere, and it is the only
honest starting point. Add `.conveyor/STOP` to `.gitignore`.

Then run `doctor` and report its verdict. Init is not finished until
doctor passes; a config that has never been checked against the machine is a
guess.

## Do not

Do not invent a value to fill a field. An absent `release.contract` means no push
will ever happen, which is correct and safe — inventing a plausible-looking git
flow is the one thing this whole design refuses to do.
