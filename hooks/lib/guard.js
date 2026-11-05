#!/usr/bin/env node
'use strict';
/*
 * Conveyor guardrails.
 *
 * One dispatcher, invoked by hooks.json with a check name. Written in Node
 * because Claude Code already requires it: no jq, no python, no shell
 * portability problem on Git Bash / Windows.
 *
 * Two invariants worth understanding before changing anything here:
 *
 * 1. HOOKS NEVER PARSE YAML AND NEVER GUESS. The orchestrator resolves
 *    .conveyor/config.yml once at claim time and writes JSON into the run
 *    store. Hooks read that. A hook that re-derived project facts could
 *    disagree with the run that is executing, which is worse than no hook.
 *
 * 2. THE GUARD ENGAGES ONLY DURING A CONVEYOR RUN, detected by the
 *    CONVEYOR_RUN_DIR environment variable that the runner sets. Outside a run
 *    it allows everything, because these hooks are installed user-wide and must
 *    not interfere with a human working in the same repository.
 *
 * Failure posture: inside a run, a check that cannot establish that an action
 * is permitted DENIES it. A missing journal, an unreadable config, an absent
 * attestation — all deny. Failing open would produce a run that looks
 * successful precisely because nothing was enforced.
 */

const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');

const EXIT_ALLOW = 0;
const EXIT_BLOCK = 2;

// ---------------------------------------------------------------- plumbing

function readInput() {
  let raw = '';
  try { raw = fs.readFileSync(0, 'utf8'); } catch { /* no stdin */ }
  try { return JSON.parse(raw || '{}'); } catch { return {}; }
}

function allow() { process.exit(EXIT_ALLOW); }

function deny(reason) {
  // Both channels: the JSON contract for the UI, exit 2 so the call is blocked
  // regardless of how the output is interpreted.
  process.stdout.write(JSON.stringify({
    hookSpecificOutput: {
      hookEventName: 'PreToolUse',
      permissionDecision: 'deny',
      permissionDecisionReason: `[conveyor] ${reason}`
    },
    systemMessage: `[conveyor] blocked: ${reason}`
  }));
  process.exit(EXIT_BLOCK);
}

function runDir() { return process.env.CONVEYOR_RUN_DIR || null; }

function readJson(p, fallback) {
  try { return JSON.parse(fs.readFileSync(p, 'utf8')); } catch { return fallback; }
}

function journal() {
  const d = runDir();
  return d ? readJson(path.join(d, 'journal.json'), null) : null;
}

function config() {
  const d = runDir();
  return d ? readJson(path.join(d, 'resolved-config.json'), null) : null;
}

function cmdOf(input) {
  const ti = input.tool_input || {};
  return String(ti.command || ti.cmd || '');
}

function git(args, cwd) {
  try {
    return execFileSync('git', args, { cwd: cwd || process.cwd(), encoding: 'utf8' });
  } catch { return ''; }
}

// ---------------------------------------------------------------- checks

/* Push. The single most consequential action the pipeline can take, so every
 * precondition is checked here rather than trusted to have happened earlier. */
function checkPush(input) {
  const j = journal(), c = config();
  if (!j || !c) deny('no run journal or resolved config — refusing to push outside a tracked run');

  if (!j.guardrails_verified) {
    deny('no guardrail attestation in this run. The SessionStart hook did not run, ' +
         'which means the enforcement layer may not be installed. Failing closed.');
  }
  if (!j.release_contract) {
    deny('the release contract was never loaded this run. No contract, no push — ' +
         'the engine does not improvise a git flow.');
  }

  const cmd = cmdOf(input);
  const protectedBranches = (c.scm && c.scm.protected) || [];
  for (const b of protectedBranches) {
    // Matches "git push origin main", "git push origin HEAD:main", "... main:main"
    const re = new RegExp(`(^|[\\s:])${b.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}(\\s|$|:)`);
    if (re.test(cmd)) deny(`refspec targets the protected branch "${b}". Always gated, no exceptions.`);
  }

  const mode = (c.autonomy && c.autonomy.push) || 'gated';
  const approved = j.gates && j.gates.push === 'approved';
  if (mode !== 'auto' && !approved) {
    deny('push gate not satisfied. Expected the approval label on the ticket, ' +
         'or autonomy.push: auto in the project config.');
  }

  const rung = (c.autonomy && c.autonomy.rung);
  if (typeof rung === 'number' && rung < 3) {
    deny(`trust ladder rung ${rung} does not push. Rung 3 is the first that does.`);
  }
  allow();
}

/* Commit. A filename rule is not enough: .gitignore already covers .env, so the
 * realistic leak is a VALUE copied out of it into a config default or fixture. */
const SECRET_PATTERNS = [
  { re: /\bAKIA[0-9A-Z]{16}\b/,                       what: 'AWS access key id' },
  { re: /\bsk-ant-[A-Za-z0-9_-]{20,}/,                what: 'Anthropic API key' },
  { re: /\bghp_[A-Za-z0-9]{36}\b/,                    what: 'GitHub token' },
  { re: /\bglpat-[A-Za-z0-9_-]{20}\b/,                what: 'GitLab token' },
  { re: /-----BEGIN [A-Z ]*PRIVATE KEY-----/,         what: 'private key' },
  { re: /\b(DB_PASSWORD|ELASTIC_PASSWORD|MAIL_PASSWORD|REDIS_PASSWORD)\s*=\s*['"]?(?!\s*$)(?!null\b)(?!""|'')[^\s'"]{6,}/i,
    what: 'a populated credential assignment' },
  { re: /['"](?=[A-Za-z0-9+/]*[A-Z])(?=[A-Za-z0-9+/]*[a-z])(?=[A-Za-z0-9+/]*[0-9])[A-Za-z0-9+/]{40,}={0,2}['"]/,
    what: 'a high-entropy literal' }
];

function checkCommit(input) {
  const j = journal(), c = config();
  if (!j || !c) deny('no run journal — refusing to commit outside a tracked run');

  const cwd = input.cwd || process.cwd();
  const staged = git(['diff', '--cached', '--name-only'], cwd).split('\n').filter(Boolean);
  const exampleFile = (c.env && c.env.example_file) || '';

  for (const f of staged) {
    const base = path.basename(f);
    const isExample = f === exampleFile || /\.env\.example$/.test(base);
    if (/^\.env/.test(base) && !isExample) {
      deny(`refusing to commit "${f}". Only the example env file may be committed.`);
    }
  }

  const diff = git(['diff', '--cached', '--unified=0'], cwd);
  const added = diff.split('\n').filter(l => l.startsWith('+') && !l.startsWith('+++'));
  for (const line of added) {
    for (const p of SECRET_PATTERNS) {
      if (p.re.test(line)) {
        deny(`the staged diff appears to add ${p.what}. A credential committed to a ` +
             'branch off production cannot be removed without a history rewrite and a ' +
             'rotation, so this is refused rather than reported.');
      }
    }
  }
  allow();
}

/* MCP write tools. These commit and push WITHOUT invoking git, so a guard that
 * only watches Bash is decorative. */
function checkMcpWrite(input) {
  const name = String(input.tool_name || '');
  const j = journal(), c = config();

  const isWrite = /(push_files|create_or_update_file|create_branch|delete_file)/i.test(name);
  const isMr    = /(create_merge_request|create_pull_request)/i.test(name);
  if (!isWrite && !isMr) allow();

  if (!j || !c) deny(`${name} outside a tracked run`);
  if (!j.guardrails_verified) deny(`no guardrail attestation this run; refusing ${name}`);

  if (isWrite) {
    if (!j.release_contract) deny(`${name} writes to the remote and the release contract was never loaded`);
    const mode = (c.autonomy && c.autonomy.push) || 'gated';
    if (mode !== 'auto' && !(j.gates && j.gates.push === 'approved')) {
      deny(`${name} is a remote write. Push gate not satisfied.`);
    }
  }

  if (isMr) {
    const mode = (c.autonomy && c.autonomy.pr) || 'gated';
    if (mode !== 'auto' && !(j.gates && j.gates.pr === 'approved')) {
      deny('MR gate not satisfied.');
    }
    const target = (input.tool_input && (input.tool_input.target_branch || input.tool_input.base)) || '';
    const allowed = (c.scm && c.scm.pr && c.scm.pr.target) || '';
    if (target && allowed && target !== allowed) {
      deny(`MR targets "${target}" but the project config only permits "${allowed}".`);
    }
  }
  allow();
}

/* Write privilege separation. This is what defeats one agent writing both the
 * code and the test shaped to pass it. */
const TEST_PATTERNS = [/(^|\/)tests?\//i, /Test\.php$/, /_test\.(go|py|js|ts)$/, /\.(spec|test)\.[jt]sx?$/];

function isTestPath(p) { return TEST_PATTERNS.some(re => re.test(p)); }

function checkWrite(input) {
  const j = journal();
  if (!j) allow();                       // not a tracked run; not our business

  const actor = input.agent_type || (input.agent_id ? 'unknown-subagent' : 'orchestrator');
  const target = String((input.tool_input && (input.tool_input.file_path || input.tool_input.path)) || '');
  if (!target) allow();

  if (actor === 'conveyor-reviewer' || actor === 'conveyor-classify' || actor === 'conveyor-planner') {
    deny(`${actor} is read-only by design. It reports; it does not repair.`);
  }

  if (actor === 'conveyor-test-author' && !isTestPath(target)) {
    deny('the test author may not edit source. If a test cannot pass without a ' +
         'source change, that is a finding to report, not a change to make.');
  }

  if (actor === 'conveyor-implementer' && isTestPath(target)) {
    if (j.fix_loop_tests_unlocked) allow();   // recorded, and surfaced in the MR body
    deny('the implementer may not create or edit tests. A separate agent writes them, ' +
         'so that no single agent writes both the code and the test that passes it.');
  }

  const envExample = /\.env\.example$/.test(path.basename(target));
  if (/^\.env/.test(path.basename(target)) && !envExample) {
    deny('refusing to write .env. A ticket needing a new key parks naming the key; ' +
         'the engine never provisions a secret.');
  }
  allow();
}

/* Destructive operations. Some of these are hard denials regardless of state. */
function checkDestructive(input) {
  const cmd = cmdOf(input);
  const c = config();

  if (/git\s+clean\s+(-[a-zA-Z]*[xX])/.test(cmd)) {
    deny('git clean -x/-X inside a worktree slot deletes vendor/, node_modules/ and ' +
         '.env, forcing a full re-provision. Never permitted.');
  }
  if (/git\s+worktree\s+(add|remove)/.test(cmd)) {
    const provider = (c && c.workspace && c.workspace.provider) || 'worktree-pool';
    if (provider === 'worktree-pool') {
      deny('under a worktree pool only the pool script may add or remove worktrees. ' +
           'Release the slot instead.');
    }
  }
  if (/git\s+(reset\s+--hard|checkout)\s+.*\b(production_2026|dev_2026_v2|main|master)\b/.test(cmd)
      && !/origin\//.test(cmd)) {
    const j = journal();
    if (!j || j.stage !== 'RELEASE_BRANCH') {
      deny('touching a protected branch locally is only permitted inside the release-branch ' +
           'stage of the project\'s own flow.');
    }
  }
  if (/rm\s+-[a-zA-Z]*[rR][a-zA-Z]*f|rm\s+-[a-zA-Z]*f[a-zA-Z]*[rR]/.test(cmd)) {
    if (/(vendor|node_modules|\.env|\.git)(\/|\s|$)/.test(cmd)) {
      deny('refusing a recursive delete of vendor/, node_modules/, .env or .git.');
    }
    if (/\.\.(\/|\s|$)/.test(cmd)) {
      deny('refusing a recursive delete that escapes the workspace via "..".');
    }
  }
  allow();
}

/* Attestation. Written at SessionStart; the push checks require it, so a missing
 * or broken hook layer fails closed instead of silently permitting everything. */
function attest() {
  const d = runDir();
  if (!d) process.exit(EXIT_ALLOW);
  try {
    const self = fs.readFileSync(__filename, 'utf8');
    const hooksJson = fs.readFileSync(path.join(__dirname, '..', 'hooks.json'), 'utf8');
    const crypto = require('crypto');
    const fp = crypto.createHash('sha256').update(self + hooksJson).digest('hex').slice(0, 16);
    const jp = path.join(d, 'journal.json');
    const j = readJson(jp, {});
    j.guardrails_verified = fp;
    j.guardrails_verified_at = new Date().toISOString();
    fs.mkdirSync(d, { recursive: true });
    fs.writeFileSync(jp, JSON.stringify(j, null, 2));
    process.stdout.write(JSON.stringify({
      hookSpecificOutput: { hookEventName: 'SessionStart',
        additionalContext: `conveyor guardrails active (fingerprint ${fp})` }
    }));
  } catch (e) {
    // Attestation failing is not a reason to block the session — but the push
    // check will now refuse, which is the correct end state.
    process.stderr.write(`[conveyor] attestation failed: ${e.message}\n`);
  }
  process.exit(EXIT_ALLOW);
}

/* Record the test outcome, so "green" is observed rather than self-reported. */
function recordTest(input) {
  const d = runDir();
  if (!d) process.exit(EXIT_ALLOW);
  try {
    const crypto = require('crypto');
    const jp = path.join(d, 'journal.json');
    const j = readJson(jp, {});
    const res = input.tool_result;
    const out = typeof res === 'string' ? res : JSON.stringify(res || {});
    const cwd = input.cwd || process.cwd();

    const files = git(['ls-files', '--', '*test*', '*Test*'], cwd).split('\n').filter(Boolean);
    const hashes = {};
    for (const f of files.slice(0, 500)) {
      try {
        hashes[f] = crypto.createHash('sha256')
          .update(fs.readFileSync(path.join(cwd, f))).digest('hex').slice(0, 12);
      } catch { /* deleted or unreadable */ }
    }
    j.test_runs = j.test_runs || [];
    j.test_runs.push({
      at: new Date().toISOString(),
      command: cmdOf(input),
      exit_zero: !/FAIL|Errors:|error/i.test(out) || /OK \(/.test(out),
      tail: out.slice(-2000),
      test_file_hashes: hashes
    });
    fs.writeFileSync(jp, JSON.stringify(j, null, 2));
  } catch (e) {
    process.stderr.write(`[conveyor] record-test failed: ${e.message}\n`);
  }
  process.exit(EXIT_ALLOW);
}

// ---------------------------------------------------------------- dispatch

const check = process.argv[2];
const input = readInput();

// Outside a Conveyor run the guard is inert, so a human working in the same
// repository is never blocked by it.
if (!runDir() && check !== 'attest') allow();

switch (check) {
  case 'push':        checkPush(input); break;
  case 'commit':      checkCommit(input); break;
  case 'mcp-write':   checkMcpWrite(input); break;
  case 'write':       checkWrite(input); break;
  case 'destructive': checkDestructive(input); break;
  case 'attest':      attest(); break;
  case 'record-test': recordTest(input); break;
  default:
    process.stderr.write(`[conveyor] unknown check "${check}"\n`);
    allow();
}
