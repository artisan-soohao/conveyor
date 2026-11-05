#!/usr/bin/env node
'use strict';
/*
 * Conveyor run — launch-check.
 *
 * The very first thing /conveyor:run does, before touching a ticket, a
 * workspace, or a tracker. hooks/lib/guard.js is inert unless
 * process.env.CONVEYOR_RUN_DIR was set in the process Claude Code itself was
 * launched from — a Bash tool's `export` mid-session does not reach the hook
 * subprocess tree, so nothing this skill does can arm its own guardrails
 * retroactively. If this check fails, the run must refuse to do anything
 * real: continuing anyway would mean writes, commits and agent invocations
 * happen with the write-privilege-separation and secret-scanning hooks
 * completely unenforced, which is a worse failure than doing nothing.
 *
 * Usage: node session-check.js
 * Exit 0 + JSON {ok:true, runDir, guardrailsVerified} on success.
 * Exit 1 + JSON {ok:false, reason} otherwise.
 */
const fs = require('fs');
const path = require('path');

function fail(reason) {
  process.stdout.write(JSON.stringify({ ok: false, reason }, null, 2) + '\n');
  process.exit(1);
}

const runDir = process.env.CONVEYOR_RUN_DIR;
if (!runDir) {
  fail(
    'CONVEYOR_RUN_DIR is not set in this process. That means guard.js is ' +
    'inert for this session — no write-privilege separation, no secret ' +
    'scanning, no push protection. Do not proceed. Invoke this run through ' +
    'bin/conveyor-launch.sh (or conveyor-launch.ps1 on Windows) instead of ' +
    'typing /conveyor:run in an ad hoc session.'
  );
}

if (!fs.existsSync(runDir)) {
  fail(`CONVEYOR_RUN_DIR (${runDir}) does not exist. The launcher should have created it.`);
}

let writable = true;
try {
  const probe = path.join(runDir, '.write-probe');
  fs.writeFileSync(probe, '');
  fs.unlinkSync(probe);
} catch (e) {
  writable = false;
}
if (!writable) {
  fail(`CONVEYOR_RUN_DIR (${runDir}) is not writable.`);
}

const journalPath = path.join(runDir, 'journal.json');
let journal = null;
try { journal = JSON.parse(fs.readFileSync(journalPath, 'utf8')); } catch (e) { journal = null; }

if (!journal || !journal.guardrails_verified) {
  fail(
    'No guardrail attestation found in journal.json. The SessionStart attest ' +
    'hook did not run, or ran before hooks.json/guard.js existed at this path ' +
    '— which means the enforcement layer may not actually be installed for ' +
    'this session. Do not proceed; this mirrors checkPush\'s own fail-closed ' +
    'posture in guard.js.'
  );
}

process.stdout.write(JSON.stringify({
  ok: true,
  runDir,
  guardrailsVerified: journal.guardrails_verified,
  guardrailsVerifiedAt: journal.guardrails_verified_at || null
}, null, 2) + '\n');
process.exit(0);
