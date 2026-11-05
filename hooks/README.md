# The enforcement layer

Three things to know before editing anything here.

**`matcher` filters tool NAMES only.** Argument patterns belong in a hook's `if`
field, which uses permission-rule syntax. `"matcher": "Bash(git push *)"` does
not work and never fires — which is exactly the failure mode this layer exists
to prevent, since a hook that never fires produces a run that looks successful.

**The MCP rows are not optional.** `push_files`, `create_or_update_file` and
`create_branch` commit and push without invoking Bash at all. A guard that only
watches `Bash` can be walked around in one tool call.

**Everything fails closed inside a run and inert outside one.** The guard engages
only when `CONVEYOR_RUN_DIR` is set by the runner, so a human working in the same
repository is never blocked. Inside a run, anything the guard cannot positively
establish is denied — including a missing attestation, which is how an absent or
broken hook layer stops a push rather than sailing through it.

Prove all of that with `tests/guardrails/run.js` after any change. Every deny
must actually deny; one that does not is a release blocker.
