---
name: run
description: Work one ticket from the queue end to end — claim, classify, plan, implement, review, test — then stop cleanly before any push, MR, or release-contract step. Use when the user says "conveyor run", "work the next ticket", "run conveyor on KB-40", when a launched Conveyor task fires, or when invoked with "--fixture <path>" for a dry run against a local ticket fixture instead of a real tracker.
---

# Conveyor run — M1

**M1 scope.** This orchestrator does real work — classify, claim, triage,
plan(+gate), implement, test-author, review⇄fix, run the suite, classify
red/green — for one ticket, end to end. It **never pushes, never opens an
MR, and never executes the release contract.** That slice depends on the
separate release-flow skill named in `release.contract` and is the highest
blast-radius part of the whole pipeline; it's deliberately out of scope here
and arrives in M2. Concretely: this skill never sets `journal.release_contract`,
which means `hooks/lib/guard.js`'s `checkPush`/`checkMcpWrite` already deny
any push or MR attempt with zero changes to the hook layer — that boundary is
free, not something this skill has to enforce itself.

On green, M1 stops after committing the diff locally, having written a full
report to the ticket and applied a `conveyor:m1-stopped` label (not
`tracker.labels.awaiting_push` — that name is reserved for the real push gate
M2 introduces).

## Before anything else: the launch-check

```bash
node "${CLAUDE_PLUGIN_ROOT}/skills/run/lib/session-check.js"
```

If this exits non-zero, **stop immediately** and tell the user to invoke
through `bin/conveyor-launch.sh` (or `.ps1` on Windows) instead of typing
`/conveyor:run` in an ad hoc session. `CONVEYOR_RUN_DIR` has to be set in the
process Claude Code itself was launched from — `hooks/lib/guard.js`'s hooks
are children of that host process, not of anything this skill does mid-session,
so nothing here can arm its own guardrails retroactively. Proceeding without
this check passing means every write-privilege-separation and secret-scanning
hook is silently inert for the whole run.

## Fixture mode

If invoked with `--fixture <path>`, this is a **dry run**: read the JSON at
that path (see `fixtures/README.md` for its shape) as the ticket instead of
querying a tracker, and skip every tracker capability for the rest of the
run — `tracker.search/get/transition/comment/label` are never called. Anywhere
this procedure says to transition, label, or comment, in fixture mode instead
**log what would have happened** (capability name, arguments) to the journal
under `journal.fixture_log[]` and print it. This is what makes repeated
fixture runs safe before any real Jira ticket or real worktree-pool slot is
ever touched — see the plan's "Decisions locked in."

In fixture mode, "claim a workspace slot" means: use the `--repo` the launcher
was given directly (already expected to be a throwaway clone, per
`fixtures/README.md`) rather than calling `workspace.pool.claim`. Skip the
pool-slot-free preflight check entirely.

## 1. Preflight

```bash
node "${CLAUDE_PLUGIN_ROOT}/skills/run/lib/resolve-config.js" \
  --config .conveyor/config.yml --out "$CONVEYOR_RUN_DIR/resolved-config.json"
node "${CLAUDE_PLUGIN_ROOT}/skills/run/lib/journal.js" init
node "${CLAUDE_PLUGIN_ROOT}/skills/run/lib/preflight.js" \
  --config "$CONVEYOR_RUN_DIR/resolved-config.json" --repo "$(pwd)"
```

If `preflight.js` exits non-zero: this is a **tick no-op** (`abort_tick`) —
claim nothing, release nothing, report the environment and stop. Never park a
ticket for an environment problem. If a service entry in its JSON output
carries `needsSkill`, invoke that skill (via the Skill tool) and re-run
`preflight.js` once; if it still fails, abort the tick.

Not in fixture mode: if `slot.free === false`, that is also an `abort_tick` —
treat "no free workspace slot" the same as MySQL or Elasticsearch being down,
not as a reason to park a ticket.

## 2. Stop check

Before this stage and again before every subsequent stage, check:
- `limits.stop_file` resolved once against the invoking `cwd` (it's
  gitignored, so it is **not** shared across worktree-pool slots — resolve it
  here, store the absolute path in the journal via `journal.js set
  stop_file_abs "<path>"`, and re-check that same absolute path from inside a
  slot later, never a relative one).
- `limits.stop_label` on the ticket (skip this check entirely in fixture mode).

A stop found at either point means: finish nothing further, checkpoint the
journal, and exit. This is a clean stop, not an error.

## 3. Select a ticket

One of, in order:
1. **Fixture mode** — use the fixture ticket. Always fresh; there is nothing to resume.
2. **Explicit ticket key** was passed to `/conveyor:run` — use it.
3. **Resume a parked ticket**:
   ```bash
   node "${CLAUDE_PLUGIN_ROOT}/skills/run/lib/journal.js" list-parked
   ```
   For each entry, check whether its gate condition is now satisfied — read
   the ticket's current labels via `tracker.get` and compare against
   `tracker.labels.approve_plan` (or check `autonomy.plan_approval: auto`).
   If satisfied, resume it:
   ```bash
   node "${CLAUDE_PLUGIN_ROOT}/skills/run/lib/journal.js" checkpoint-in <TICKET-KEY>
   ```
   then re-claim the **same** workspace slot recorded in
   `journal.workspace.slot` — never a fresh one — and continue from
   `journal.stage`. Only one parked ticket resumes per firing.
4. **Next off the queue** — `tracker.search` with `tracker.queue.jql`, most
   relevant first (`ORDER BY` is already in the JQL). Take the first ticket
   not already claimed by another runner (label `tracker.labels.claim_prefix +
   runner.id` distinguishes this).

If none of the above yields a ticket, this firing has nothing to do — report
that on the ops ticket (§11) and stop. This is normal, not a failure.

## 4. Classify

Render the ticket's summary, description, labels, and any linked-issue text
as plain text (this is exactly what `conveyor-classify` expects — text only,
never repo access) and invoke the `conveyor-classify` agent.

- `shape: "neither"` → post a comment once naming what's missing (from
  `missing[]`), apply `tracker.classify.needs_detail_label`, skip this
  ticket, stop this firing's ticket-work (still write the ops-ticket report).
- Non-empty `blocked_by` naming an issue not yet resolved → skip quietly, no
  comment (the needs-detail label exists for the "neither" case specifically;
  don't reuse it here).
- Otherwise: record `shape`, `confidence`, `parent_key` in the journal and
  continue.

## 5. Claim

Not in fixture mode:
1. Refresh the workspace pool base **unconditionally** first
   (`workspace.pool.refresh`), even if this ticket turns out to be a skip —
   a stale base is worse than one wasted refresh.
2. Claim a slot (`workspace.pool.claim`).
3. Transition the ticket to `tracker.states.claimed` and apply
   `tracker.labels.claim_prefix + runner.id` — **read the ticket's available
   transitions first** (`tracker.transitions_for`) and match by name; if the
   mapped transition isn't offered, that's a park with a clear reason, not
   something to force.
4. `journal.js set ticket_key "<KEY>"`, `set stage CLAIMED`, `set
   workspace.slot "<slot>"`, `set workspace.branch "<branch>"`, then
   `checkpoint-out <KEY>`.

In fixture mode, skip 1–3 entirely; just set `stage CLAIMED` and
`workspace.slot` to the `--repo` path given.

## 6. Triage

`triage.mode`:
- `always_plan` — always plan (recommended for M1; see the human checklist
  in §12 — `plan_when`'s heuristics need repo signal that doesn't exist
  before a plan already does, so `auto` is a chicken-and-egg problem this
  skill does not try to solve).
- `never_plan` — skip straight to implement.
- `auto` — apply `triage.plan_when` if you can evaluate it from what's
  already known (story points, existing labels); when a criterion needs repo
  state you don't have yet, treat that criterion as unmet rather than
  guessing.

## 7. Plan (+ independent review + gate)

Invoke `conveyor-planner`.

If `abstain` is null (the planner didn't abstain on its own), before doing
anything else with the plan, invoke `conveyor-plan-reviewer` with the ticket
text and the planner's JSON — an independent check that the plan actually
answers the ticket, run **before** any code gets written, not after. It is
read-only and cannot fix anything it finds; it can only report.

- `aligned: false` → treat exactly like a planner abstain (below): stop as
  needs-human, but comment the reviewer's `gaps`/`scope_concerns` /
  `reasoning` instead of an abstain reason, so whoever picks it up sees
  concretely what didn't line up. This is not a fix-loop — M1 does not send
  the plan back to `conveyor-planner` for a revision; a misaligned plan is a
  human decision, same as an abstain.
- `aligned: true` → continue to the gate logic below. Note any
  `scope_concerns` in the plan comment posted at the gate even when aligned,
  so a human approving the plan sees them too.

- `abstain` is set → stop as **needs-human**. This is not a gate — nothing
  about it is resumable by re-running later, since it names a decision only a
  human can make. Comment the abstain reason, label `tracker.states.needs_human`,
  **leave the slot claimed** (see the slot rule below), checkpoint, exit.
- `abstain` is null and `autonomy.plan_approval: gated` → post the plan to the
  ticket, label `tracker.labels.awaiting_plan`, `journal.js set stage
  PLAN_GATE`, `set parked true`, `set parked_reason "awaiting plan approval"`,
  `checkpoint-out <KEY>`, **leave the slot claimed**, and exit cleanly. Gates
  are asynchronous: one firing that reaches a gate exits, it does not block
  waiting for a human. Releasing here would also break resume itself — a
  released slot goes back into the pool for *any* ticket, so the later firing
  that resumes this one would have nothing of its own left to re-claim.
- `autonomy.plan_approval: auto` → continue immediately.

## 8. Implement

Invoke `conveyor-implementer` with the plan and ticket. It cannot touch test
files (hook-enforced). On `needs_env` or `blocked`: stop as needs-human,
comment naming what's needed, **hold the slot** (source may already be
partially written — see §10's slot-hold rule), checkpoint, exit.

## 9. Test-author

Invoke `conveyor-test-author`. It can only touch test-path files
(hook-enforced). On `blocked`: stop as needs-human, same as above.

## 10. Review ⇄ fix — the proof-ledger loop (shared budget, max `stages.review.max_fix_loops`)

**Device switch — check first.** Review spends the account of whoever runs
Conveyor, so it is OFF unless this machine opted in (`~/.conveyor2/review.on`,
toggled from the `/conveyor-review` pane; `CONVEYOR_REVIEW=1`/`0` overrides):

```bash
node -e "const f=require('path').join(require('os').homedir(),'.conveyor2','review.on');const v=process.env.CONVEYOR_REVIEW;console.log(v==='1'||(v!=='0'&&require('fs').existsSync(f))?'REVIEW_ON':'REVIEW_OFF')"
```

- `REVIEW_OFF` → **skip all of §10**: `journal.js set review skipped-device`,
  go to §11. There, an `assertion` red goes straight to the owning agent
  (implementer for source, test-author for tests) and still spends the shared
  fix-loop budget, and green condition 3 is waived. The §12 report says
  "review: skipped (disabled on this device)". (The engine itself also exits 0
  with `verdict: "skipped"` when off, so the pre-push hook skips too.)
- `REVIEW_ON` → run §10 as written below.

Review here is the **same engine the KB pre-push hook runs**
(`${CLAUDE_PLUGIN_ROOT}/review/engine.js`). There is one review loop, not two:
the ledger this stage builds is the ledger the push gate later re-checks, and a
tree that passes here passes the push instantly (the pass cache is keyed by git
tree, so the §12 squash doesn't invalidate it).

A round never ends on "the reviewer found nothing". It ends when a separate
verifier has **proven**, with evidence, that every earlier finding is fixed and
every ticket goal is delivered. Evidence is a filtered test the verifier
actually ran and saw pass (the engine checks this against the agent's real
command transcript, not its claim), or exact head-code lines for a code proof.

**10a. Goals, once, before the first round.** Turn the ticket into a goal
ledger — one goal per acceptance criterion (`has_ac`) or one for the
reproduction (`has_repro`), from the classify output and the plan:

```json
{ "source": "KB-40 AC + plan", "goals": [
  { "id": "G1", "claim": "AC1 in the ticket's words",
    "proof": { "type": "test", "detail": "which test must pass and what it must assert" } } ] }
```

Write it to `$CONVEYOR_RUN_DIR/goals.json`, then
`node "${CLAUDE_PLUGIN_ROOT}/review/engine.js" goals --repo "$SLOT" --ticket <KEY> --file "$CONVEYOR_RUN_DIR/goals.json"`.
Use `proof.type: "test"` for every behavioural goal; `code` only for things no
test can observe. Record `journal.js set review.start_sha "$(git rev-parse HEAD)"`
(the commit the run started from) if it isn't set yet.

**10b. Each round.**
1. Commit the round locally (`git add` the touch-set,
   `git commit -m "conveyor: <KEY> review round N"`) — the engine reviews
   commits, and the ledger records which head each verdict was for.
2. Run:
   ```bash
   node "${CLAUDE_PLUGIN_ROOT}/review/engine.js" run --repo "$SLOT" \
     --base "$(git merge-base HEAD origin/<base branch>)" --head HEAD \
     --key "<branch>" --ticket <KEY> --require-goals \
     --json "$CONVEYOR_RUN_DIR/review-rN.json"
   ```
   It verifies every open ledger item first, then has an independent auditor
   check that each new proof is **correct** (exercises the scenario, would fail
   with the fix reverted, really ran and passed, matches what was required — a
   rejected proof puts the item back to unproven). Code is reviewed for new
   problems only in the first round; a round after a block is a fix round,
   judged on its proofs, not re-reviewed. Then it decides.
3. Exit `0` (pass) → continue to §11.
4. Exit `2` → a timeout or environment failure is `abort_tick`, like any infra
   failure. Anything else: stop as needs-human.
5. Exit `1` (blocked) → if the JSON's `env_problems` is non-empty, items failed
   to verify because the environment is broken: `abort_tick`, spend no budget.
   Otherwise, for each item in `blockers` (status open / unproven / regressed),
   hand the item **with its `proof` requirement and the verifier's `evidence`
   text** to the agent that owns the work:
   - a finding on a source path → `conveyor-implementer`;
   - a finding on a test path, or a goal whose evidence says the test is missing,
     was never run, or doesn't assert the scenario → `conveyor-test-author`;
   - a goal whose test ran and failed → `conveyor-implementer`;
   - an item whose evidence starts "auditor rejected the proof" → `conveyor-test-author`
     when the gap is in the test (wrong scenario, too weak, missing case), else
     `conveyor-implementer` (the code still allows the scenario).
   Never let one agent's fix touch the other's files in the same pass. Tell each
   agent the item closes only when the verifier can prove it — a fix without
   the proof the item names comes straight back. This spends one unit from
   the **shared** fix-loop budget (one `max_fix_loops` field; a red-suite
   assertion failure in §11 spends from the same budget).
   `fix_loop_tests_unlocked` is never set `true` in M1. Go to step 1.
- Budget exhausted with no pass → stop as needs-human: post the engine's last
  report (the ledger table: every item, its status and evidence) plus
  `least_confident`, hold the slot, checkpoint, exit.

Never run `engine.js waive` — waiving a ledger item is a human decision.

**Slot rule, restated because it matters everywhere, not just here**: M1
**never releases a workspace slot, at any stop, for any reason** — not at
preflight abort (nothing was claimed yet, so moot), not at classify-skip,
not at planner-abstain, not at the plan gate, not here, and not even on the
green stop in §12. There is no WIP-ref-push mechanism yet (that's M2) to
protect work in a slot before releasing it, and M1 has no reliable way to
know a slot held nothing of value before this firing touched it — today's
run might be resuming a slot a human claimed and worked by hand before M1
ever saw it. Releasing a workspace slot is a decision only a human makes
(via `kb-pool.sh release`/`park` directly), never something this skill
decides on its own. Every stop simply leaves the slot's claim exactly as it
was and says so in the journal and the report.

## 11. Run the suite

Run `stages.test.command` **directly via the Bash tool, exactly as
configured — do not wrap it in a helper script.** `hooks/hooks.json`'s
PostToolUse matcher (`Bash(*artisan test*)` / `Bash(*phpunit*)`) only fires
`guard.js`'s `record-test` hook when the literal command text matches; a
wrapper would hide that text and silence the one independent check on
"green" the hook comment describes ("observed, not self-reported").

Capture the command's own stdout+stderr and exit code, then:

```bash
printf '%s' "$CAPTURED_OUTPUT" | node "${CLAUDE_PLUGIN_ROOT}/skills/run/lib/classify-red.js" \
  --exit-code "$EXIT_CODE" --config "$CONVEYOR_RUN_DIR/resolved-config.json"
```

Cross-check this against `journal.test_runs[-1].exit_zero` (read via
`journal.js read` — that field was written independently by the
`record-test` PostToolUse hook). A mismatch between your own exit code and
the hook's recorded one is treated conservatively as **red**, never trusting
either source alone — that mismatch is exactly the scenario `record-test`
exists to catch.

- `verdict: "infra"` → `stages.test.classify_red.on_infra` (`abort_tick`) —
  never spend a fix loop on an environmental failure. Report and stop; this
  does not count against the review fix-loop budget.
- `verdict: "assertion"` → spends one unit from §10's shared budget; go back
  to review with the new state (re-enter review each retry, same budget).
- `verdict: "green"` (exit 0) → this is **necessary but not sufficient**.
  Green requires all three, together:
  1. the suite exits 0 (this check),
  2. every AC/repro is covered — `conveyor-test-author`'s `uncovered[]` is
     empty, and for a `has_repro` ticket the regression test's base-vs-branch
     verification (fails on base, passes on branch) was actually done,
  3. the end goal is proven — the last `review-rN.json` has `verdict: "pass"`,
     `goals_present: true`, every `kind: "goal"` item `proven`, and the
     reviewer's `test_quality` is `"adequate"` (no test weakened). Waived
     when §10 was skipped by the device switch.

  If any of the three is unmet even with exit 0, this is **not** green: stop
  as needs-human, naming which of the three failed. Only if all three hold,
  continue to §12.

## 12. On green: commit, report, stop

1. Squash the review rounds into one commit: `git reset --soft <review.start_sha>`,
   then `git commit` using `git.identity` (name/email)
   and `Co-authored-by: <git.co_author>` in the message trailer. The tree is
   unchanged by the squash, so the push gate's per-tree pass cache still hits. Commit is
   not rung-gated (`checkCommit` only checks for secrets and `.env`), so this
   is safe at any `autonomy.rung`; push/MR still require rung 3 and stay
   blocked regardless.
2. Not in fixture mode: write the full report (diff summary, review verdict +
   `least_confident`, test outcome) to the amended progress comment
   (`tracker.progress_comment.marker` — edit the existing comment, never
   append a new one), including the engine's ledger table so the human
   reviewer sees what was proven and how, through the redaction pass (§13). Apply label
   `conveyor:m1-stopped`. **Hold the slot.**
3. `journal.js set stage READY_FOR_RELEASE_M1_STOP`, `checkpoint-out <KEY>`.
4. Print the hand-off: slot path, branch, how to inspect the commit. Exit.

## 13. Redaction (mandatory on every tracker write)

Everything written to the tracker — the progress comment, the ops-ticket
report, a needs-human comment — goes through a redaction pass first. Test
output and exception traces routinely carry `DB_PASSWORD`, an Elasticsearch
credential, or an API token, and a comment is visible to the whole project.
Never post raw command output; cap every excerpt. (Fixture mode never writes
to a tracker at all, so this doesn't apply there — the `journal.fixture_log[]`
entries can be as verbose as useful for local debugging.)

## What this does NOT do (by design, not oversight)

- Never sets `journal.release_contract` — so `checkPush`/`checkMcpWrite` deny
  any push or MR attempt outright, with zero hook changes needed for M1.
- Never executes `release.contract` (the `kb-git-release-flow` skill, or any
  release flow) — that's M2.
- Never sets `fix_loop_tests_unlocked: true` — the implementer never touches
  tests in M1, even mid-fix-loop.
- Never claims more than one ticket per firing (`runner.mode: sequential`
  is the only supported mode).
- Never releases a workspace slot, at any stop, for any reason — see §10's
  slot rule. Freeing a slot is always a human's call.

## Reporting (every firing, fixture mode included — printed instead of posted)

Append one comment to `tracker.ops_ticket`: which ticket (or "none"), what
happened, and when the next run is due. The "next run due" field has no real
scheduling source yet in M1 — use a literal placeholder ("not yet scheduled")
rather than inventing a time.

## Human checklist (verify before trusting a schedule)

- `tracker.ops_ticket` in `.conveyor/config.yml` is still the starter's `"KB-1"`
  placeholder — replace it with a real ticket, or ops-ticket reporting posts
  to the wrong place.
- `stages.test.database.seed` names `TestSeeder` — confirm it exists (`doctor`
  already flags this; it is repeated here because a green definition depends
  on it).
- Consider setting `triage.mode: always_plan` (see §6) to sidestep the
  `plan_when` chicken-and-egg problem rather than relying on `auto`.
