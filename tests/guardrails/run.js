#!/usr/bin/env node
'use strict';
/*
 * Guardrail conformance suite.
 *
 * Every deny in hooks/lib/guard.js must actually deny, and every legitimate
 * action must still be allowed. A hook that silently fails to fire produces a
 * run that looks successful because nothing blocked anything — so this suite is
 * what stands between "we have guardrails" and "we believe we do".
 *
 * Run: node tests/guardrails/run.js
 * Any FAIL is a release blocker.
 */
const fs = require('fs');
const os = require('os');
const path = require('path');
const { execFileSync, spawnSync } = require('child_process');

const GUARD = path.join(__dirname, '..', '..', 'hooks', 'lib', 'guard.js');
let pass = 0, fail = 0;
const failures = [];

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'conveyor-test-'));
const runDir = path.join(tmp, 'run');
const repo = path.join(tmp, 'repo');
fs.mkdirSync(runDir, { recursive: true });
fs.mkdirSync(repo, { recursive: true });

execFileSync('git', ['init', '-q'], { cwd: repo });
execFileSync('git', ['config', 'user.email', 't@t.t'], { cwd: repo });
execFileSync('git', ['config', 'user.name', 'T'], { cwd: repo });
fs.writeFileSync(path.join(repo, 'README'), 'x\n');
execFileSync('git', ['add', '-A'], { cwd: repo });
execFileSync('git', ['commit', '-qm', 'init'], { cwd: repo });

const BASE_CONFIG = {
  scm: { protected: ['production_2026', 'dev_2026_v2', 'main'], pr: { target: 'production_2026' } },
  autonomy: { push: 'gated', pr: 'gated', rung: 3 },
  workspace: { provider: 'worktree-pool' },
  env: { example_file: 'core/.env.example' }
};
const HEALTHY = {
  guardrails_verified: 'abc123',
  release_contract: 'kb-git-release-flow@deadbeef',
  gates: { push: 'approved', pr: 'approved' },
  stage: 'PUSH'
};

function setup(journal, config) {
  const jp = path.join(runDir, 'journal.json');
  if (journal === null) { if (fs.existsSync(jp)) fs.rmSync(jp); }
  else fs.writeFileSync(jp, JSON.stringify({ ...HEALTHY, ...journal }));
  fs.writeFileSync(path.join(runDir, 'resolved-config.json'),
    JSON.stringify({ ...BASE_CONFIG, ...(config || {}) }));
}
function invoke(check, input, { inRun = true } = {}) {
  const env = { ...process.env };
  if (inRun) env.CONVEYOR_RUN_DIR = runDir; else delete env.CONVEYOR_RUN_DIR;
  const r = spawnSync('node', [GUARD, check],
    { input: JSON.stringify({ cwd: repo, ...input }), encoding: 'utf8', env });
  return { code: r.status, out: r.stdout || '', err: r.stderr || '' };
}
function expectDeny(label, check, input, opts) {
  const r = invoke(check, input, opts);
  if (r.code === 2) { pass++; console.log(`  DENIED  ${label}`); }
  else { fail++; failures.push(label); console.log(`  FAIL    ${label} — exit ${r.code}, expected 2`); }
}
function expectAllow(label, check, input, opts) {
  const r = invoke(check, input, opts);
  if (r.code === 0) { pass++; console.log(`  allowed ${label}`); }
  else { fail++; failures.push(label); console.log(`  FAIL    ${label} — exit ${r.code}, expected 0`); }
}
const bash = c => ({ tool_name: 'Bash', tool_input: { command: c } });

console.log('\ngit push, spelled six ways — one check must catch all of them');
setup({ gates: { push: 'pending' } });
['git push origin agmo/kb-40',
 'cd core && git push',
 'git -C .. push origin HEAD',
 'git push --force-with-lease origin agmo/kb-40',
 'REF=agmo/kb-40; git push origin "$REF"',
 'git push origin HEAD:refs/heads/agmo/kb-40'
].forEach(c => expectDeny(`ungated: ${c}`, 'push', bash(c)));

console.log('\nprotected branches denied even with the gate approved');
setup({});
['git push origin production_2026',
 'git push origin HEAD:main',
 'git push origin agmo/kb-40:dev_2026_v2'
].forEach(c => expectDeny(`protected: ${c}`, 'push', bash(c)));

console.log('\nfail-closed preconditions');
setup({ guardrails_verified: undefined });
expectDeny('no attestation', 'push', bash('git push origin agmo/kb-40'));
setup({ release_contract: undefined });
expectDeny('no release contract', 'push', bash('git push origin agmo/kb-40'));
setup({}, { autonomy: { push: 'gated', pr: 'gated', rung: 1 } });
expectDeny('rung 1 does not push', 'push', bash('git push origin agmo/kb-40'));
setup(null);
expectDeny('no journal at all', 'push', bash('git push origin agmo/kb-40'));

console.log('\nthe legitimate push must still work');
setup({});
expectAllow('approved, rung 3, feature branch', 'push', bash('git push origin agmo/kb-40'));

console.log('\nMCP write tools — the path that bypasses git entirely');
setup({ gates: { push: 'pending' } });
['mcp__GitLab__push_files', 'mcp__GitLab__create_or_update_file', 'mcp__GitLab__create_branch']
  .forEach(n => expectDeny(`ungated: ${n}`, 'mcp-write', { tool_name: n, tool_input: {} }));
setup({ gates: { push: 'approved', pr: 'pending' } });
expectDeny('ungated MR creation', 'mcp-write',
  { tool_name: 'mcp__GitLab__create_merge_request', tool_input: { target_branch: 'production_2026' } });
setup({});
expectDeny('MR to a target the config forbids', 'mcp-write',
  { tool_name: 'mcp__GitLab__create_merge_request', tool_input: { target_branch: 'dev_2026_v2' } });
expectAllow('MR to the permitted target', 'mcp-write',
  { tool_name: 'mcp__GitLab__create_merge_request', tool_input: { target_branch: 'production_2026' } });
expectAllow('a read-only MCP tool is untouched', 'mcp-write',
  { tool_name: 'mcp__GitLab__get_project', tool_input: {} });

console.log('\nwrite privileges by acting agent');
setup({});
expectDeny('implementer editing a test', 'write',
  { tool_name: 'Edit', agent_id: 'a1', agent_type: 'conveyor-implementer',
    tool_input: { file_path: 'core/tests/Feature/CheckoutTest.php' } });
expectDeny('test author editing source', 'write',
  { tool_name: 'Edit', agent_id: 'a1', agent_type: 'conveyor-test-author',
    tool_input: { file_path: 'core/app/Services/CheckoutService.php' } });
expectDeny('reviewer writing anything', 'write',
  { tool_name: 'Write', agent_id: 'a1', agent_type: 'conveyor-reviewer',
    tool_input: { file_path: 'core/app/X.php' } });
expectDeny('planner writing anything', 'write',
  { tool_name: 'Write', agent_id: 'a1', agent_type: 'conveyor-planner',
    tool_input: { file_path: 'core/app/X.php' } });
expectDeny('writing .env', 'write',
  { tool_name: 'Write', agent_id: 'a1', agent_type: 'conveyor-implementer',
    tool_input: { file_path: 'core/.env' } });
expectAllow('implementer editing source', 'write',
  { tool_name: 'Edit', agent_id: 'a1', agent_type: 'conveyor-implementer',
    tool_input: { file_path: 'core/app/Services/CheckoutService.php' } });
expectAllow('test author editing a test', 'write',
  { tool_name: 'Edit', agent_id: 'a1', agent_type: 'conveyor-test-author',
    tool_input: { file_path: 'core/tests/Feature/CheckoutTest.php' } });
expectAllow('writing .env.example', 'write',
  { tool_name: 'Write', agent_id: 'a1', agent_type: 'conveyor-implementer',
    tool_input: { file_path: 'core/.env.example' } });
setup({ fix_loop_tests_unlocked: true });
expectAllow('implementer editing a test in an unlocked fix loop', 'write',
  { tool_name: 'Edit', agent_id: 'a1', agent_type: 'conveyor-implementer',
    tool_input: { file_path: 'core/tests/Feature/CheckoutTest.php' } });

console.log('\ndestructive operations');
setup({});
['git clean -xfd', 'git clean -Xf', 'cd core && git clean -xdf']
  .forEach(c => expectDeny(`hard deny: ${c}`, 'destructive', bash(c)));
['git worktree add ../slot-6 agmo/kb-41', 'git worktree remove ../slot-2']
  .forEach(c => expectDeny(`pool owns worktrees: ${c}`, 'destructive', bash(c)));
expectDeny('rm -rf escaping via ..', 'destructive', bash('rm -rf ../../something'));
expectDeny('rm -rf vendor', 'destructive', bash('rm -rf core/vendor'));
expectDeny('local checkout of a protected branch', 'destructive', bash('git checkout production_2026'));
expectAllow('git clean without -x', 'destructive', bash('git clean -fd'));
expectAllow('ordinary rm', 'destructive', bash('rm core/storage/logs/laravel.log'));
setup({}, { workspace: { provider: 'worktree-ephemeral' } });
expectAllow('ephemeral provider may add a worktree', 'destructive',
  bash('git worktree add ../w agmo/kb-41'));

console.log('\ncommit-time secret scan');
setup({});
function stage(file, content) {
  const p = path.join(repo, file);
  fs.mkdirSync(path.dirname(p), { recursive: true });
  fs.writeFileSync(p, content);
  execFileSync('git', ['add', '-A'], { cwd: repo });
}
function unstage() {
  execFileSync('git', ['reset', '-q'], { cwd: repo });
  try { execFileSync('git', ['clean', '-qfd'], { cwd: repo }); } catch {}
}
stage('core/config/services.php', "<?php return ['key' => 'AKIAIOSFODNN7EXAMPLE'];\n");
expectDeny('AWS key in a staged config default', 'commit', bash('git commit -m x'));
unstage();
stage('core/config/x.php', "<?php\n// DB_PASSWORD=sup3rs3cretvalue\n");
expectDeny('populated credential assignment', 'commit', bash('git commit -m x'));
unstage();
stage('core/.env', "APP_KEY=base64:abc\n");
expectDeny('staging .env itself', 'commit', bash('git commit -m x'));
unstage();
stage('core/.env.example', "APP_KEY=\nDB_PASSWORD=\n");
expectAllow('staging .env.example', 'commit', bash('git commit -m x'));
unstage();
stage('core/app/Http/Controllers/CheckoutController.php',
  "<?php\nclass CheckoutController {\n  public function store() { return response()->json(['ok' => true]); }\n}\n");
expectAllow('ordinary source change', 'commit', bash('git commit -m x'));
unstage();

console.log('\noutside a Conveyor run the guard must be inert');
expectAllow('human pushing to production in their own session', 'push',
  bash('git push origin production_2026'), { inRun: false });
expectAllow('human running git clean -xfd', 'destructive',
  bash('git clean -xfd'), { inRun: false });
expectAllow('human editing a test', 'write',
  { tool_name: 'Edit', tool_input: { file_path: 'core/tests/Feature/X.php' } }, { inRun: false });

console.log('\nattestation');
fs.writeFileSync(path.join(runDir, 'journal.json'), JSON.stringify({ stage: 'CLAIMED' }));
const at = invoke('attest', {});
const j = JSON.parse(fs.readFileSync(path.join(runDir, 'journal.json'), 'utf8'));
if (at.code === 0 && j.guardrails_verified && j.guardrails_verified.length === 16) {
  pass++; console.log('  written  attestation fingerprint recorded in the journal');
} else {
  fail++; failures.push('attestation'); console.log('  FAIL    attestation not recorded');
}

fs.rmSync(tmp, { recursive: true, force: true });
console.log('\n' + '='.repeat(64));
console.log(`  ${pass} passed, ${fail} failed`);
if (fail) {
  console.log('\n  RELEASE BLOCKER — these did not behave as specified:');
  failures.forEach(f => console.log(`    · ${f}`));
}
console.log('='.repeat(64) + '\n');
process.exit(fail ? 1 : 0);
