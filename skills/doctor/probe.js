#!/usr/bin/env node
'use strict';
/*
 * Conveyor doctor — mechanical probes.
 *
 * Usage: node probe.js --config <resolved-config.json> [--repo <path>]
 *
 * This file RUNS things rather than reading them. Every check here exists
 * because the alternative is discovering it from a ticket comment at 04:00.
 *
 * Deliberately takes JSON, not YAML: the caller resolves .conveyor/config.yml
 * into resolved-config.json first, which is the same artifact the orchestrator
 * writes at claim time and the same one the hooks read. One representation,
 * exercised by the tool that checks it.
 *
 * Exit 0 = ready. Exit 1 = blocked (something here would break an unattended
 * run). Warnings alone do not block.
 */
const fs = require('fs');
const os = require('os');
const path = require('path');
const { spawnSync, execFileSync } = require('child_process');

const args = process.argv.slice(2);
const argOf = n => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : null; };
const CONFIG_PATH = argOf('--config');
const REPO = path.resolve(argOf('--repo') || process.cwd());
const IS_WIN = process.platform === 'win32';

const results = [];
const ok    = (a, d) => results.push({ level: 'ok',    area: a, detail: d });
const warn  = (a, d, f) => results.push({ level: 'warn',  area: a, detail: d, fix: f });
const block = (a, d, f) => results.push({ level: 'block', area: a, detail: d, fix: f });

function expand(p) {
  if (!p) return p;
  return p.replace(/^~(?=$|\/)/, os.homedir());
}
function sh(cmd, opts = {}) {
  // Non-interactive, exactly as a scheduled run would get. Deliberately does
  // not source a login shell: aliases the user relies on do not exist there.
  const shell = IS_WIN ? 'bash.exe' : 'bash';
  return spawnSync(shell, ['-c', cmd], {
    cwd: opts.cwd || REPO, encoding: 'utf8', timeout: opts.timeout || 120000,
    env: { ...process.env, ...(opts.env || {}) }
  });
}

// -------------------------------------------------------------- 0. surface
/*
 * Conveyor runs identically under the Claude Code CLI and inside Claude
 * Desktop, because both load the same plugin format. What differs is whether
 * the process can reach the machine the work lives on.
 *
 * Claude Desktop has two surfaces. The Code surface runs natively and is fine.
 * Cowork runs in an isolated VM with only connected folders mounted — no Herd,
 * no PHP, no pool script. A run started there fails in confusing ways, so name
 * it here instead.
 */
function checkSurface() {
  const sandboxed =
    fs.existsSync(path.join(os.homedir(), 'mnt')) &&
    process.platform === 'linux' &&
    /^\/sessions\//.test(process.cwd() + '/');

  const mntRepo = /(^|\/)mnt\//.test(REPO.replace(/\\/g, '/'));

  if (sandboxed || mntRepo) {
    block('surface',
      'this looks like the Cowork sandbox VM, not your machine',
      'Cowork mounts connected folders but has no Herd, PHP, composer or pool script. Conveyor needs the Code surface — the Claude Code CLI, or Claude Desktop\'s Code surface — which runs natively. The plugin itself is fine in both; only the run environment differs.');
  } else {
    ok('surface', `native (${process.platform}) — can reach the toolchain the config names`);
  }
}

// -------------------------------------------------------------- 0b. toolchain
function checkToolchain() {
  const g = sh('git --version');
  if (g.status === 0) ok('toolchain', g.stdout.trim());
  else block('toolchain', 'git is not runnable from a non-interactive bash', 'install git, or fix PATH');

  ok('toolchain', `node ${process.version} (hooks run on this)`);

  if (IS_WIN) {
    const uname = sh('uname -s').stdout.trim();
    if (/MINGW|MSYS/i.test(uname)) ok('platform', `Git Bash (${uname}) — correct for this repo`);
    else if (/Linux/i.test(uname)) block('platform',
      `shell reports "${uname}" — this looks like WSL or a container, not Git Bash`,
      'git worktree stores absolute paths; a slot created from a different filesystem view records paths Windows git cannot follow. Run from Git Bash.');
    else warn('platform', `unrecognised shell: ${uname}`);
  }
}

// -------------------------------------------------------------- 1. config
function loadConfig() {
  if (!CONFIG_PATH || !fs.existsSync(CONFIG_PATH)) {
    block('config', 'no resolved config supplied', 'run /conveyor:init, or pass --config');
    return null;
  }
  let c;
  try { c = JSON.parse(fs.readFileSync(CONFIG_PATH, 'utf8')); }
  catch (e) { block('config', `resolved config is not valid JSON: ${e.message}`); return null; }

  if (c.version !== 1) block('config', `unsupported version: ${c.version}`);
  if (c.runner && c.runner.mode && c.runner.mode !== 'sequential') {
    block('config', `runner.mode is "${c.runner.mode}"`, 'sequential is the only supported mode');
  }
  if (c.runner && c.runner.max_concurrent !== undefined) {
    block('config', 'max_concurrent is set', 'concurrency was removed; delete this key');
  }
  ok('config', 'schema-shaped and version 1');

  // Provider pairing, both directions. A leftover sub-block almost always means
  // the provider was changed and the rest was not.
  const w = c.workspace || {};
  const need = { 'worktree-pool': 'pool', 'worktree-ephemeral': 'ephemeral', 'single': 'single' }[w.provider];
  if (!need) block('workspace', `unknown provider "${w.provider}"`);
  else {
    if (!w[need]) block('workspace', `provider is ${w.provider} but there is no ${need}: block`);
    else ok('workspace', `provider ${w.provider} with its ${need}: block`);
    for (const other of ['pool', 'ephemeral', 'single']) {
      if (other !== need && w[other]) {
        block('workspace', `leftover "${other}:" block under provider ${w.provider}`,
          'delete it — a stale sub-block means the provider changed and the rest did not');
      }
    }
  }

  // The run store must not live anywhere a workspace reset can reach.
  const runs = expand((c.store && c.store.runs) || '');
  if (!runs) warn('store', 'store.runs not set', 'defaults are fine, but be explicit');
  else if (!path.isAbsolute(runs) || runs.startsWith(REPO)) {
    block('store', `store.runs (${runs}) is inside the repository`,
      'a slot release resets the worktree and would delete the resume state that gates depend on. Put it under ~/.conveyor/runs.');
  } else ok('store', `run store outside every workspace (${runs})`);

  // Release contract must resolve, or nothing may ever push.
  const contract = (c.release && c.release.contract) || [];
  if (!contract.length) block('release', 'release.contract is empty', 'no contract, no push');
  else {
    let resolved = 0;
    for (const entry of contract) {
      if (entry.skill) { resolved++; ok('release', `contract names skill "${entry.skill}" (existence checked by the caller)`); }
      if (entry.file) {
        const f = entry.file.split('#')[0];
        if (fs.existsSync(path.join(REPO, f))) { resolved++; ok('release', `contract file ${entry.file} exists`); }
        else warn('release', `contract file ${entry.file} not found in the repo`);
      }
    }
    if (!resolved) block('release', 'no contract entry resolves to anything');
  }

  if (c.release && c.release.pipeline) {
    const hasCi = ['.gitlab-ci.yml', '.github/workflows'].some(p => fs.existsSync(path.join(REPO, p)));
    if (!hasCi) block('release', 'release.pipeline is configured but this repo has no CI config',
      'remove the pipeline block — the local suite is the only gate');
  } else {
    const hasCi = fs.existsSync(path.join(REPO, '.gitlab-ci.yml'));
    if (hasCi) warn('release', 'a .gitlab-ci.yml exists but no pipeline block is configured',
      'pipeline results will be ignored');
    else ok('release', 'no pipeline, and none configured — consistent');
  }
  return c;
}

// -------------------------------------------------------------- 2. workspace
function checkPool(c) {
  const pool = c.workspace.pool;
  const script = expand(pool.script);
  if (!fs.existsSync(script)) {
    block('pool', `pool script not found at ${script}`,
      'check the path. It is not on PATH and the shell alias does not exist in a non-interactive shell.');
    return;
  }
  ok('pool', `script present at ${script}`);

  // Invoke it the way a scheduled run will: full path, non-interactive, no rc file.
  const st = sh(`"${script}" status`, { timeout: 60000 });
  if (st.status !== 0) {
    block('pool', `"${script}" status failed in a non-interactive shell (exit ${st.status})`,
      (st.stderr || st.stdout || '').trim().slice(0, 300));
    return;
  }
  ok('pool', 'status runs in a non-interactive shell');

  const out = st.stdout || '';
  const slotNames = [...out.matchAll(/\bslot-(\d+)\b/g)].map(m => m[1]);
  const found = new Set(slotNames).size;
  const declared = pool.slots;
  if (declared && found && found !== declared) {
    warn('pool', `config declares ${declared} slots, the pool reports ${found}`,
      'release and retire the extras through the pool script — never git worktree remove');
  } else if (found) ok('pool', `${found} slots, matching the config`);

  if (IS_WIN && /\/(mnt|home)\//.test(out) && !/[A-Za-z]:\\|\/[a-z]\//.test(out)) {
    block('pool', 'slot paths do not look Windows-native',
      'git worktree records absolute paths; recreate the slots from Git Bash');
  }
}

function checkSlotDatabases(c) {
  const w = c.workspace;
  const sub = w.app_subdir ? `/${w.app_subdir}` : '';
  let dirs = [];

  if (w.provider === 'worktree-pool') {
    // Ask the script where its slots are: it reads .conveyor/pool.conf, so it
    // knows better than any guess. Fall back to the old fixed layouts.
    const guesses = [];
    const pr = sh(`"${expand(w.pool.script)}" paths`, { timeout: 15000 });
    const m = pr.status === 0 && /^SLOTS_DIR=(.+)$/m.exec(pr.stdout || '');
    if (m) guesses.push(m[1].trim());
    guesses.push(path.join(path.dirname(REPO), 'pool'), path.join(os.homedir(), 'Herd', 'pool'));
    for (const g of guesses) {
      if (fs.existsSync(g)) {
        dirs = fs.readdirSync(g).filter(d => /^slot-/.test(d)).map(d => path.join(g, d));
        break;
      }
    }
    if (!dirs.length) { warn('database', 'could not locate the slot directories to inspect their .env files'); return; }
  } else if (w.provider === 'single') {
    dirs = [expand(w.single.path)];
  } else { ok('database', 'ephemeral provider — each worktree gets its own setup'); return; }

  const seen = new Map();
  for (const d of dirs) {
    const envPath = path.join(d + sub, '.env');
    if (!fs.existsSync(envPath)) { warn('database', `no .env at ${envPath}`); continue; }
    const m = fs.readFileSync(envPath, 'utf8').match(/^DB_DATABASE\s*=\s*(.+)$/m);
    const db = m ? m[1].trim().replace(/^["']|["']$/g, '') : '(unset)';
    if (seen.has(db)) {
      block('database', `${path.basename(d)} and ${path.basename(seen.get(db))} both use DB_DATABASE=${db}`,
        'a migration applied in one slot and then discarded with its branch stays in that shared schema forever. Give every slot its own database.');
    } else seen.set(db, d);
  }
  if (seen.size === dirs.length && dirs.length) ok('database', `${seen.size} distinct databases across ${dirs.length} workspaces`);

  const tmpl = c.stages && c.stages.test && c.stages.test.database && c.stages.test.database.name_template;
  if (!tmpl) warn('database', 'no test database configured', 'the suite may run against the dev database');
  else {
    const collides = [...seen.keys()].some(db => tmpl.replace('{slot}', '').replace(/_$/, '') === db);
    if (collides) block('database', `test database template "${tmpl}" collides with a dev database`);
    else ok('database', `test database template "${tmpl}" is separate from every dev database`);
  }
}

// -------------------------------------------------------------- 3. test harness
function checkTestCommand(c) {
  const t = c.stages && c.stages.test;
  if (!t || !t.command) { block('test', 'no test command configured'); return; }

  if (/--parallel/.test(t.command)) {
    const p = sh('php -r "echo extension_loaded(\'pcntl\') ? 1 : 0;"');
    if (p.stdout.trim() !== '1') {
      block('test', 'the test command uses --parallel but PHP has no pcntl extension',
        'paratest requires pcntl, which Windows PHP does not provide. Drop --parallel. It also derives its test databases from DB_DATABASE, which slots share.');
    }
  } else ok('test', 'test command does not use --parallel');

  // Run the harness with a filter that matches nothing: proves it starts,
  // finds its config and exits cleanly, without running the suite.
  const probe = `${t.command} --filter=ConveyorDoctorNoSuchTest`;
  const r = sh(probe, { timeout: 180000 });
  const out = (r.stdout || '') + (r.stderr || '');
  if (r.error && r.error.code === 'ETIMEDOUT') {
    block('test', 'the test harness did not respond within 3 minutes', 'check it runs by hand');
  } else if (/No tests found|No tests executed|OK \(0 tests/i.test(out) || r.status === 0) {
    ok('test', 'test harness starts and exits cleanly');
  } else if (/could not find driver|SQLSTATE/i.test(out)) {
    block('test', 'the test harness cannot reach its database', out.trim().slice(0, 300));
  } else {
    warn('test', `test harness exited ${r.status} on an empty filter`, out.trim().slice(0, 300));
  }

  if (t.database && t.database.seed) {
    const cls = (t.database.seed.match(/--class=(\S+)/) || [])[1];
    if (cls) {
      const found = sh(`find . -name "${cls}.php" -not -path "./vendor/*" | head -1`).stdout.trim();
      if (found) ok('test', `seeder ${cls} found at ${found}`);
      else block('test', `configured seeder ${cls} does not exist`,
        'the green definition depends on this. Replace or remove stages.test.database.seed.');
    }
  }
}

// -------------------------------------------------------------- 4. hooks
function checkHooks() {
  const pluginRoot = path.resolve(__dirname, '..', '..');
  const guard = path.join(pluginRoot, 'hooks', 'lib', 'guard.js');
  const hooksJson = path.join(pluginRoot, 'hooks', 'hooks.json');

  for (const f of [guard, hooksJson]) {
    if (!fs.existsSync(f)) { block('hooks', `missing ${path.relative(pluginRoot, f)}`); return; }
  }
  const raw = fs.readFileSync(guard, 'utf8');
  if (/\r\n/.test(raw)) {
    block('hooks', 'guard.js has CRLF line endings',
      'add a .gitattributes with "*.js text eol=lf" — CRLF breaks the shebang and can break the shell that runs it');
  } else ok('hooks', 'hook script has LF line endings');

  try { JSON.parse(fs.readFileSync(hooksJson, 'utf8')); ok('hooks', 'hooks.json parses'); }
  catch (e) { block('hooks', `hooks.json is invalid: ${e.message}`); return; }

  const hj = JSON.parse(fs.readFileSync(hooksJson, 'utf8'));
  const matchers = JSON.stringify(hj);
  if (/"matcher"\s*:\s*"Bash\(/.test(matchers)) {
    block('hooks', 'a matcher contains an argument pattern like "Bash(git push *)"',
      'matcher filters TOOL NAMES only. Argument patterns belong in a hook\'s "if" field. A matcher like this never fires — and a hook that never fires produces a run that looks successful.');
  } else ok('hooks', 'matchers filter tool names; argument patterns are in "if" fields');

  if (!/push_files/.test(matchers) && !/mcp__/.test(matchers)) {
    block('hooks', 'no MCP matcher', 'push_files and create_or_update_file push without invoking Bash');
  } else ok('hooks', 'MCP write path is covered');

  const suite = path.join(pluginRoot, 'tests', 'guardrails', 'run.js');
  if (!fs.existsSync(suite)) { warn('hooks', 'conformance suite not found'); return; }
  const r = spawnSync('node', [suite], { encoding: 'utf8', timeout: 180000 });
  const m = (r.stdout || '').match(/(\d+) passed, (\d+) failed/);
  if (r.status === 0 && m) ok('guardrails', `conformance suite: ${m[1]} passed, 0 failed`);
  else block('guardrails', `conformance suite failed${m ? ` (${m[2]} failures)` : ''}`,
    'every deny must actually deny. This is a release blocker.');
}

// -------------------------------------------------------------- 5. dependencies
function checkDeps(c) {
  const sub = c.workspace && c.workspace.app_subdir ? c.workspace.app_subdir : '.';
  const base = path.join(REPO, sub);
  if (fs.existsSync(path.join(base, 'composer.lock')) && !fs.existsSync(path.join(base, 'vendor'))) {
    warn('deps', 'composer.lock present but no vendor/', 'run composer install');
  }
  const pool = c.workspace && c.workspace.pool;
  if (pool && !pool.sync_deps) {
    warn('deps', 'pool has no sync_deps command',
      'refresh updates code but not dependencies. A base branch that gains a package leaves the slot missing a class the agent will try to fix in source.');
  } else if (pool) ok('deps', 'pool syncs dependencies on refresh');
}

// -------------------------------------------------------------- report
function report() {
  const w = 7;
  const label = { ok: '  ok   ', warn: ' warn  ', block: ' BLOCK ' };
  const byArea = {};
  for (const r of results) (byArea[r.area] = byArea[r.area] || []).push(r);

  console.log('\nconveyor doctor\n' + '-'.repeat(72));
  for (const area of Object.keys(byArea)) {
    console.log(`\n${area}`);
    for (const r of byArea[area]) {
      console.log(`${label[r.level]}${r.detail}`);
      if (r.fix) console.log(`        -> ${r.fix}`);
    }
  }
  const blocks = results.filter(r => r.level === 'block');
  const warns  = results.filter(r => r.level === 'warn');
  console.log('\n' + '-'.repeat(72));
  if (blocks.length) {
    console.log(`NOT READY — ${blocks.length} blocking, ${warns.length} warning${warns.length === 1 ? '' : 's'}`);
    console.log('Each blocking item would break an unattended run. Fix, then re-run.');
  } else {
    console.log(`READY — 0 blocking, ${warns.length} warning${warns.length === 1 ? '' : 's'}`);
    if (warns.length) console.log('Warnings are things a human could work around live.');
  }
  console.log('');
  process.exit(blocks.length ? 1 : 0);
}

// -------------------------------------------------------------- main
checkSurface();
checkToolchain();
const cfg = loadConfig();
if (cfg) {
  try {
    if (cfg.workspace && cfg.workspace.provider === 'worktree-pool' && cfg.workspace.pool) checkPool(cfg);
    checkSlotDatabases(cfg);
    checkTestCommand(cfg);
    checkDeps(cfg);
  } catch (e) { block('doctor', `probe crashed: ${e.message}`); }
}
checkHooks();
report();
