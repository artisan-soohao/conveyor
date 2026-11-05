#!/usr/bin/env node
'use strict';
/*
 * Conveyor run — journal bookkeeping.
 *
 * Two tiers, because CONVEYOR_RUN_DIR is fixed for the lifetime of ONE
 * firing (one `claude -p` process, one ticket attempt), but a gate — the
 * plan-approval gate above all — must survive across separate firings, each
 * with a different CONVEYOR_RUN_DIR, potentially days apart:
 *
 *   ephemeral: $CONVEYOR_RUN_DIR/journal.json
 *     The only file hooks/lib/guard.js ever reads. Its shape must stay
 *     exactly what guard.js expects: guardrails_verified (written by the
 *     SessionStart attest hook), release_contract, gates, stage,
 *     fix_loop_tests_unlocked, test_runs[] (appended by record-test) — plus
 *     whatever fields this script adds on top (ticket_key, workspace,
 *     fix_loops_used, parked, parked_reason).
 *
 *   durable: <store.runs>/<runner.id>/tickets/<TICKET-KEY>/journal.json
 *     Checkpointed at every stage boundary. This is what actually survives
 *     between firings and is what makes a gate resumable. It is never read
 *     by any hook — only by this script, and only for the ticket named on
 *     the command line, so a run can never accidentally pick up another
 *     ticket's state.
 *
 * checkpoint-in MERGES durable fields over live ones rather than replacing
 * the ephemeral file outright, and always keeps the CURRENT session's own
 * guardrails_verified / guardrails_verified_at — never a stale value copied
 * in from a durable journal written by an earlier firing's attestation.
 * Overwriting those would make this session's hooks trust a fingerprint that
 * isn't actually this session's.
 *
 * Usage:
 *   node journal.js init
 *   node journal.js read
 *   node journal.js set <dotted.path> <json-or-string-value>
 *   node journal.js checkpoint-out <TICKET-KEY>
 *   node journal.js checkpoint-in <TICKET-KEY>
 *   node journal.js list-parked
 *
 * init/read/set operate on the ephemeral journal only and require
 * CONVEYOR_RUN_DIR. checkpoint-* and list-parked additionally need
 * $CONVEYOR_RUN_DIR/resolved-config.json to resolve store.runs and runner.id.
 */
const fs = require('fs');
const os = require('os');
const path = require('path');

function expand(p) {
  if (!p) return p;
  return p.replace(/^~(?=$|\/)/, os.homedir());
}

function fail(msg) {
  process.stderr.write(`journal: ${msg}\n`);
  process.exit(1);
}

const runDir = process.env.CONVEYOR_RUN_DIR;
if (!runDir) fail('CONVEYOR_RUN_DIR is not set');

const ephemeralPath = path.join(runDir, 'journal.json');

function readJson(p, fallback) {
  try { return JSON.parse(fs.readFileSync(p, 'utf8')); } catch (e) { return fallback; }
}
function writeJson(p, obj) {
  fs.mkdirSync(path.dirname(p), { recursive: true });
  fs.writeFileSync(p, JSON.stringify(obj, null, 2));
}
function readEphemeral() { return readJson(ephemeralPath, {}); }
function writeEphemeral(obj) { writeJson(ephemeralPath, obj); }

function setPath(obj, dotted, value) {
  const parts = dotted.split('.');
  let cur = obj;
  for (let i = 0; i < parts.length - 1; i++) {
    const k = parts[i];
    if (typeof cur[k] !== 'object' || cur[k] === null) cur[k] = {};
    cur = cur[k];
  }
  cur[parts[parts.length - 1]] = value;
  return obj;
}

// Shallow-merge b over a, one level deep for known object-valued fields
// (gates, workspace), otherwise a plain top-level overwrite. Deliberately not
// a generic deep merge — the journal's shape is small and known, and a
// generic deep merge would silently do the wrong thing the day a field's
// shape changes.
function mergeDurableOverLive(live, durable) {
  const merged = { ...live, ...durable };
  merged.guardrails_verified = live.guardrails_verified;
  merged.guardrails_verified_at = live.guardrails_verified_at;
  if (live.gates || durable.gates) merged.gates = { ...(live.gates || {}), ...(durable.gates || {}) };
  if (live.workspace || durable.workspace) merged.workspace = { ...(live.workspace || {}), ...(durable.workspace || {}) };
  // test_runs is per-firing evidence (written by the PostToolUse hook in
  // *this* process); a resumed firing starts a fresh list rather than
  // inheriting a previous firing's runs under a new CONVEYOR_RUN_DIR.
  merged.test_runs = live.test_runs || [];
  return merged;
}

function resolvedConfig() {
  const p = path.join(runDir, 'resolved-config.json');
  const c = readJson(p, null);
  if (!c) fail(`resolved-config.json not found at ${p} — run resolve-config.js first`);
  return c;
}

function durableTicketPath(ticketKey, cfg) {
  const runsRoot = expand((cfg.store && cfg.store.runs) || '~/.conveyor/runs');
  const runnerId = (cfg.runner && cfg.runner.id) || 'default';
  return path.join(runsRoot, runnerId, 'tickets', ticketKey, 'journal.json');
}

const cmd = process.argv[2];

switch (cmd) {
  case 'init': {
    const j = readEphemeral();
    j.ticket_key = j.ticket_key || null;
    j.stage = j.stage || 'INIT';
    j.gates = j.gates || {};
    j.workspace = j.workspace || {};
    j.fix_loops_used = j.fix_loops_used || 0;
    j.fix_loop_tests_unlocked = j.fix_loop_tests_unlocked || false;
    j.test_runs = j.test_runs || [];
    j.parked = j.parked || false;
    j.parked_reason = j.parked_reason || null;
    writeEphemeral(j);
    process.stdout.write(JSON.stringify(j, null, 2) + '\n');
    break;
  }

  case 'read': {
    process.stdout.write(JSON.stringify(readEphemeral(), null, 2) + '\n');
    break;
  }

  case 'set': {
    const dotted = process.argv[3];
    const rawVal = process.argv[4];
    if (!dotted || rawVal === undefined) fail('usage: journal.js set <dotted.path> <value>');
    let value;
    try { value = JSON.parse(rawVal); } catch (e) { value = rawVal; }
    const j = readEphemeral();
    setPath(j, dotted, value);
    writeEphemeral(j);
    process.stdout.write(JSON.stringify(j, null, 2) + '\n');
    break;
  }

  case 'checkpoint-out': {
    const ticketKey = process.argv[3];
    if (!ticketKey) fail('usage: journal.js checkpoint-out <TICKET-KEY>');
    const cfg = resolvedConfig();
    const live = readEphemeral();
    live.ticket_key = ticketKey;
    writeEphemeral(live);
    writeJson(durableTicketPath(ticketKey, cfg), live);
    process.stdout.write(JSON.stringify({ ok: true, path: durableTicketPath(ticketKey, cfg) }, null, 2) + '\n');
    break;
  }

  case 'checkpoint-in': {
    const ticketKey = process.argv[3];
    if (!ticketKey) fail('usage: journal.js checkpoint-in <TICKET-KEY>');
    const cfg = resolvedConfig();
    const durablePath = durableTicketPath(ticketKey, cfg);
    const durable = readJson(durablePath, null);
    if (!durable) fail(`no durable journal for ${ticketKey} at ${durablePath}`);
    const live = readEphemeral();
    const merged = mergeDurableOverLive(live, durable);
    writeEphemeral(merged);
    process.stdout.write(JSON.stringify(merged, null, 2) + '\n');
    break;
  }

  case 'list-parked': {
    const cfg = resolvedConfig();
    const runsRoot = expand((cfg.store && cfg.store.runs) || '~/.conveyor/runs');
    const runnerId = (cfg.runner && cfg.runner.id) || 'default';
    const ticketsDir = path.join(runsRoot, runnerId, 'tickets');
    const out = [];
    if (fs.existsSync(ticketsDir)) {
      for (const key of fs.readdirSync(ticketsDir)) {
        const p = path.join(ticketsDir, key, 'journal.json');
        const j = readJson(p, null);
        if (j && j.parked) {
          out.push({ ticket_key: j.ticket_key || key, stage: j.stage, parked_reason: j.parked_reason, gates: j.gates || {} });
        }
      }
    }
    process.stdout.write(JSON.stringify(out, null, 2) + '\n');
    break;
  }

  default:
    fail(`unknown command "${cmd}" (expected init|read|set|checkpoint-out|checkpoint-in|list-parked)`);
}
