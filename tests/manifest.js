#!/usr/bin/env node
'use strict';
/*
 * Plugin structure validation, against the documented manifest schema and
 * layout rules. Exists because two install failures — "agents: Invalid input"
 * and a skill that registered as /conveyor:conveyor-doctor — were both things
 * a check like this would have caught before the installer did.
 *
 * Run: node tests/manifest.js
 */
const fs = require('fs');
const path = require('path');
const root = path.join(__dirname, '..');

let fail = 0;
const bad = m => { console.log('  FAIL  ' + m); fail++; };
const warn = m => console.log('  warn  ' + m);
const ok   = m => console.log('  ok    ' + m);

const read = p => fs.readFileSync(path.join(root, p), 'utf8');
const exists = p => fs.existsSync(path.join(root, p));
const frontmatter = (t) => {
  const m = /^---\r?\n([\s\S]*?)\r?\n---/.exec(t);
  if (!m) return null;
  const o = {};
  for (const line of m[1].split(/\r?\n/)) {
    const kv = /^([A-Za-z-]+):\s*(.*)$/.exec(line);
    if (kv) o[kv[1]] = kv[2].trim();
  }
  return o;
};

// ---- 1. manifest ----
let plugin;
try { plugin = JSON.parse(read('.claude-plugin/plugin.json')); ok('plugin.json parses'); }
catch (e) { bad('plugin.json: ' + e.message); process.exit(1); }

if (!plugin.name) bad('plugin.json has no name');
else if (!/^[a-z0-9]+(-[a-z0-9]+)*$/.test(plugin.name)) bad(`name "${plugin.name}" is not kebab-case`);
else ok(`name "${plugin.name}" is kebab-case`);

const KNOWN = new Set(['name','displayName','version','description','author','homepage','repository',
  'license','keywords','metadata','skills','commands','agents','workflows','hooks','mcpServers',
  'outputStyles','lspServers','experimental','userConfig','channels','dependencies','defaultEnabled','types']);
for (const k of Object.keys(plugin)) if (!KNOWN.has(k)) bad(`unknown manifest key "${k}"`);

// These take FILE paths and REPLACE the default directory — the exact trap that
// produced "agents: Invalid input" when set to "./agents/".
for (const key of ['agents','commands','workflows','outputStyles']) {
  if (plugin[key] === undefined) { ok(`no "${key}" key — the default ${key}/ directory is scanned`); continue; }
  const vals = Array.isArray(plugin[key]) ? plugin[key] : [plugin[key]];
  for (const v of vals) {
    if (typeof v !== 'string') { bad(`${key}: entries must be strings`); continue; }
    if (v.endsWith('/')) bad(`${key}: "${v}" is a directory. This field takes FILE paths and replaces the default ${key}/ — omit the key to use the default.`);
    else if (!exists(v)) bad(`${key}: "${v}" does not exist`);
    else ok(`${key}: ${v}`);
  }
  if (vals.every(v => typeof v === 'string' && !v.endsWith('/')))
    warn(`"${key}" REPLACES the default ${key}/ directory — anything not listed is not loaded`);
}

// ---- 2. layout ----
for (const d of ['commands','agents','skills','hooks'])
  if (exists(path.join('.claude-plugin', d)))
    bad(`${d}/ is inside .claude-plugin/. Only plugin.json belongs there; components go at the plugin root.`);
ok('no component directories inside .claude-plugin/');

// ---- 3. skills, and the names they will actually register as ----
const skillsDir = path.join(root, 'skills');
const predicted = [];
if (fs.existsSync(skillsDir)) {
  const walk = (dir, rel) => {
    for (const e of fs.readdirSync(dir, { withFileTypes: true })) {
      if (!e.isDirectory()) continue;
      const abs = path.join(dir, e.name), r = rel ? `${rel}/${e.name}` : e.name;
      if (fs.existsSync(path.join(abs, 'SKILL.md'))) {
        const fm = frontmatter(fs.readFileSync(path.join(abs, 'SKILL.md'), 'utf8'));
        if (!fm) { bad(`skills/${r}/SKILL.md has no frontmatter`); continue; }
        if (!fm.description) bad(`skills/${r}/SKILL.md has no description — Claude cannot know when to use it`);
        const name = fm.name || e.name;
        if (rel) bad(`skills/${r}/ is nested. Skills must sit directly under skills/.`);
        if (name.startsWith(plugin.name + '-'))
          bad(`skill "${name}" repeats the plugin name — it would register as /${plugin.name}:${name}`);
        predicted.push(`/${plugin.name}:${name}`);
      } else walk(abs, r);
    }
  };
  walk(skillsDir, '');
  if (!predicted.length) bad('skills/ exists but contains no <name>/SKILL.md');
  else ok(`${predicted.length} skills: ` + predicted.join('  '));
}

// ---- 4. agents ----
const agentsDir = path.join(root, 'agents');
if (fs.existsSync(agentsDir)) {
  const files = fs.readdirSync(agentsDir).filter(f => f.endsWith('.md'));
  for (const f of files) {
    const fm = frontmatter(fs.readFileSync(path.join(agentsDir, f), 'utf8'));
    if (!fm) { bad(`agents/${f} has no frontmatter`); continue; }
    if (!fm.name) bad(`agents/${f} has no name`);
    if (!fm.description) bad(`agents/${f} has no description`);
  }
  ok(`${files.length} agents, all with name + description`);
}

// ---- 5. hooks ----
if (exists('hooks/hooks.json')) {
  let hj;
  try { hj = JSON.parse(read('hooks/hooks.json')); ok('hooks/hooks.json parses'); }
  catch (e) { bad('hooks/hooks.json: ' + e.message); }
  if (hj) {
    const s = JSON.stringify(hj);
    if (/"matcher"\s*:\s*"[A-Za-z]+\(/.test(s))
      bad('a matcher contains an argument pattern. matcher filters TOOL NAMES only; argument patterns belong in a hook\'s "if" field, and a matcher like this never fires.');
    else ok('matchers filter tool names only');
    if (!/mcp__/.test(s)) bad('no MCP matcher — push_files and create_or_update_file write without invoking Bash');
    else ok('MCP write path covered');
  }
}

// ---- 6. marketplace agreement ----
if (exists('.claude-plugin/marketplace.json')) {
  const m = JSON.parse(read('.claude-plugin/marketplace.json'));
  const entry = (m.plugins || []).find(x => x.name === plugin.name);
  if (!entry) bad(`marketplace.json does not list "${plugin.name}"`);
  else if (entry.version !== plugin.version)
    bad(`version drift: plugin.json ${plugin.version} vs marketplace.json ${entry.version}`);
  else ok(`marketplace "${m.name}" lists ${plugin.name} ${entry.version}`);
}

// ---- 7. LF endings on anything executable ----
for (const f of ['hooks/lib/guard.js','skills/doctor/probe.js','tests/guardrails/run.js'])
  if (exists(f) && /\r\n/.test(read(f)))
    bad(`${f} has CRLF endings — breaks the shebang under Git Bash`);
ok('scripts have LF endings');

console.log('\n' + (fail ? `  ${fail} problem(s) — the installer will reject this` : '  plugin structure is valid'));
process.exit(fail ? 1 : 0);
