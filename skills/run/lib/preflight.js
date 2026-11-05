#!/usr/bin/env node
'use strict';
/*
 * Conveyor run — per-ticket preflight.
 *
 * Deliberately a SMALLER check than doctor's probe.js: doctor also runs the
 * 180s guardrail conformance suite, the pool-status/slot-database audit and
 * the test-harness startup probe — one-time setup concerns that belong at
 * install time, not on every ticket. This script only re-checks what can
 * change firing to firing: are the configured services actually up right
 * now, and is there a free workspace slot to claim.
 *
 * Failure here is a tick no-op ("abort_tick"): release nothing, claim
 * nothing, report the environment. Never park a ticket for an environment
 * problem — that's what preflight.on_fail: abort_tick means in the schema.
 *
 * Usage: node preflight.js --config <resolved-config.json> [--repo <path>]
 * Exit 0 = clear to proceed. Exit 1 = abort_tick this firing.
 * Always prints a JSON report to stdout so the caller (the /conveyor:run
 * skill, reasoning about the result) can decide whether a `start` command
 * that names a Claude skill ("skill:<name>") needs to be invoked by it
 * before retrying — this script cannot invoke a Claude skill itself.
 */
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync } = require('child_process');

const args = process.argv.slice(2);
const argOf = n => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : null; };
const CONFIG_PATH = argOf('--config');
const REPO = path.resolve(argOf('--repo') || process.cwd());
const IS_WIN = process.platform === 'win32';

function expand(p) {
  if (!p) return p;
  return p.replace(/^~(?=$|\/)/, os.homedir());
}
function sh(cmd, opts = {}) {
  const shell = IS_WIN ? 'bash.exe' : 'bash';
  return spawnSync(shell, ['-c', cmd], {
    cwd: opts.cwd || REPO, encoding: 'utf8', timeout: opts.timeout || 60000,
    env: { ...process.env, ...(opts.env || {}) }
  });
}

if (!CONFIG_PATH || !fs.existsSync(CONFIG_PATH)) {
  process.stdout.write(JSON.stringify({ ok: false, reason: 'no resolved config supplied' }, null, 2) + '\n');
  process.exit(1);
}
let cfg;
try { cfg = JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8')); }
catch (e) {
  process.stdout.write(JSON.stringify({ ok: false, reason: `resolved config is not valid JSON: ${e.message}` }, null, 2) + '\n');
  process.exit(1);
}

const services = [];
let servicesOk = true;
for (const svc of ((cfg.preflight && cfg.preflight.services) || [])) {
  const r = sh(svc.probe, { timeout: 30000 });
  let entry = { name: svc.name, ok: r.status === 0 };
  if (r.status !== 0) {
    servicesOk = false;
    entry.detail = ((r.stdout || '') + (r.stderr || '')).trim().slice(0, 300);
    if (svc.start) {
      if (/^skill:/.test(svc.start)) {
        entry.needsSkill = svc.start.slice('skill:'.length);
      } else {
        const startR = sh(svc.start, { timeout: 60000 });
        entry.startAttempted = svc.start;
        entry.startExit = startR.status;
        if (startR.status === 0) {
          const retry = sh(svc.probe, { timeout: 30000 });
          entry.ok = retry.status === 0;
          if (entry.ok) { servicesOk = servicesOk || true; delete entry.detail; }
        }
      }
    }
  }
  services.push(entry);
}
// Recompute overall service health after any inline start/retry above.
const anyServiceDown = services.some(s => !s.ok);

let slot = { checked: false, free: null, declared: null, found: null };
const w = cfg.workspace || {};
if (w.provider === 'worktree-pool' && w.pool && w.pool.script) {
  const script = expand(w.pool.script);
  if (!fs.existsSync(script)) {
    slot = { checked: true, free: false, reason: `pool script not found at ${script}` };
  } else {
    const st = sh(`"${script}" status`, { timeout: 30000 });
    slot.checked = true;
    if (st.status !== 0) {
      slot.free = false;
      slot.reason = `pool status failed (exit ${st.status}): ${((st.stderr || st.stdout || '')).trim().slice(0, 200)}`;
    } else {
      const out = st.stdout || '';
      // A slot counts as free if the pool's own status output marks it idle/available.
      // We look for lines naming a slot together with a plainly-idle word, rather than
      // assuming a specific column format the pool script doesn't document here.
      const slotLines = out.split('\n').filter(l => /\bslot-\d+\b/.test(l));
      const freeLines = slotLines.filter(l => /\b(free|idle|available|unclaimed)\b/i.test(l));
      slot.declared = w.pool.slots || null;
      slot.found = slotLines.length;
      slot.free = freeLines.length > 0;
      slot.freeCount = freeLines.length;
      if (!slotLines.length) {
        // Status format didn't match what we expected; don't block on a guess.
        slot.free = null;
        slot.reason = 'could not parse pool status output for free/claimed slots — inspect manually';
      }
    }
  }
} else {
  slot = { checked: false, free: true, reason: `workspace.provider is "${w.provider}", not worktree-pool` };
}

const ok = servicesOk && !anyServiceDown && slot.free !== false;
process.stdout.write(JSON.stringify({ ok, services, slot }, null, 2) + '\n');
process.exit(ok ? 0 : 1);
