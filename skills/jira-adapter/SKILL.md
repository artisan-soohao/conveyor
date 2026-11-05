---
name: jira-adapter
description: Binds Conveyor's tracker capabilities to concrete Jira tools, with fallbacks. Use when a Conveyor run needs to read a queue, claim a ticket, transition it, or comment on it, and the tracker provider is jira.
---

# Jira adapter

Conveyor stages call **capabilities**, never tool names. This file is the only
place that knows Jira exists.

## Capability bindings

**Match by tool-name SUFFIX, never by an assumed connector prefix.** The
Atlassian MCP connector's prefix is installation-specific (e.g.
`mcp__Atlassian__...` in one install, `mcp__<some-uuid>__...` in another —
the UUID is the connector instance, not a stable name). A binding that
hardcodes `mcp__Atlassian__searchJiraIssuesUsingJql` silently resolves to
nothing the moment it's installed anywhere that prefix doesn't match, and a
capability that resolves to nothing must be treated as unresolved (see
"Resolve once per run" below), not skipped quietly. At the start of a run,
list the available tools and bind each capability to whichever one ends with
the exact suffix named below.

| Capability | Bind to any tool ending in... | Fallback 1 | Fallback 2 |
|---|---|---|---|
| `tracker.search` | `__searchJiraIssuesUsingJql` | `acli jira issue search` | REST `/rest/api/3/search` |
| `tracker.get` | `__getJiraIssue` | `acli` | REST `/rest/api/3/issue/{key}` |
| `tracker.transition` | `__transitionJiraIssue` | `acli` | REST `/transitions` |
| `tracker.comment` | `__addCommentToJiraIssue` | `acli` | REST `/comment` |
| `tracker.label` | `__editJiraIssue` | `acli` | REST `/issue/{key}` |
| `tracker.transitions_for` | `__getTransitionsForJiraIssue` | — | REST |

Resolve once per run and cache the bindings in the journal (store the actual
resolved tool name, not just the capability name — that's what makes the
suffix-match a one-time cost per run rather than a search before every call).
There is no documented way to ask whether an MCP server is connected, so
resolution is a cheap read that either works or doesn't — which is also why
`doctor` prints the binding table before you trust a schedule. If a
capability's suffix matches more than one connected tool, that is a park with
a clear reason ("ambiguous binding for tracker.X — N tools match"), not a
guess at which one is meant.

## Amending one comment instead of appending many

The progress comment is a single comment, edited in place, identified by the
marker in `tracker.progress_comment.marker`. Fetch the ticket's comments, find
the one containing the marker, and edit it. Only create a new comment when none
carries the marker. A run that appends produces forty comments on a ticket that
took four ticks.

## Transitions are not statuses

`tracker.states` maps an engine state to a **transition name**, and a transition
that isn't available from the ticket's current status will fail. Always read the
available transitions first and match by name; if the mapped transition isn't
offered, that is a park with a clear reason, not something to force.

## Redaction is mandatory

Everything written to Jira goes through the redaction pass first. Test output and
exception traces routinely carry `DB_PASSWORD`, an Elasticsearch credential, or
an API token, and a Jira comment is visible to the whole project — often
including people outside the team. Never post raw command output, and cap every
excerpt.

## What this adapter must never do

- Transition a ticket it did not claim.
- Remove another runner's claim label.
- Edit the ticket description, the acceptance criteria, or the estimate. Conveyor
  reports on tickets; it does not rewrite them.
- Comment more than once per skipped ticket. The needs-detail label exists to
  stop exactly that.
