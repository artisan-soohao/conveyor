#!/usr/bin/env node
'use strict';
/*
 * Conveyor run — red/infra classification.
 *
 * A pure function, deliberately not a process-spawning test runner: the test
 * suite itself must run directly via the Bash tool, unwrapped, so
 * hooks.json's PostToolUse matcher ("Bash(*artisan test*)" /
 * "Bash(*phpunit*)") actually fires guard.js's record-test hook. Wrapping
 * the test command in a helper script would hide the real command text from
 * that matcher and silence the one independent check ("green is observed,
 * not self-reported") that record-test exists to provide.
 *
 * This script only answers: given the suite's exit code and captured output,
 * and the project's configured infra_signatures, is a non-zero result an
 * environmental failure (abort_tick — never spend a fix loop on infra) or a
 * genuine assertion failure (spend one fix-loop from the shared budget)?
 * stages.test.classify_red.on_infra/on_assertion in the schema encode exactly
 * this split; this script only does the pattern match.
 *
 * Usage: printf '%s' "$OUTPUT" | node classify-red.js --exit-code <n> --config <resolved-config.json>
 * Prints JSON {verdict: "green"|"infra"|"assertion", matchedSignature} and
 * exits 0 always (this is a classifier, not a gate — it never itself blocks).
 */
const fs = require('fs');

const args = process.argv.slice(2);
const argOf = n => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : null; };
const EXIT_CODE = parseInt(argOf('--exit-code'), 10);
const CONFIG_PATH = argOf('--config');

let output = '';
try { output = fs.readFileSync(0, 'utf8'); } catch (e) { output = ''; }

if (Number.isNaN(EXIT_CODE)) {
  process.stderr.write('classify-red: --exit-code <n> is required\n');
  process.exit(2);
}

if (EXIT_CODE === 0) {
  process.stdout.write(JSON.stringify({ verdict: 'green', matchedSignature: null }, null, 2) + '\n');
  process.exit(0);
}

let signatures = [];
if (CONFIG_PATH && fs.existsSync(CONFIG_PATH)) {
  try {
    const cfg = JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8'));
    signatures = (cfg.stages && cfg.stages.test && cfg.stages.test.classify_red &&
      cfg.stages.test.classify_red.infra_signatures) || [];
  } catch (e) { /* fall through with no signatures — treated as assertion below */ }
}

let matched = null;
for (const sig of signatures) {
  try {
    if (new RegExp(sig).test(output)) { matched = sig; break; }
  } catch (e) { /* a malformed regex in config is a config problem, not a match */ }
}

const verdict = matched ? 'infra' : 'assertion';
process.stdout.write(JSON.stringify({ verdict, matchedSignature: matched }, null, 2) + '\n');
process.exit(0);
