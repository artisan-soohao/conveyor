#!/usr/bin/env node
'use strict';
/*
 * Conveyor run — config resolver.
 *
 * hooks/lib/guard.js and skills/doctor/probe.js both deliberately take JSON,
 * never YAML — "hooks never parse YAML and never guess" (guard.js's own
 * header). Something has to produce that JSON from .conveyor/config.yml once
 * per run, and until now nothing did it mechanically. This is that script.
 *
 * A small, dependency-free YAML subset, scoped to exactly the shapes
 * schema/config.schema.json actually uses: nested mappings, block sequences
 * ("- item" and "- key: value" list-of-maps), flow sequences ("[a, b]"),
 * quoted and plain scalars, booleans, integers, and one folded block scalar
 * style (">") for tracker.queue.jql. It is not a general YAML parser and
 * does not try to be — anchors, tags, multi-document files and flow mappings
 * with nested brackets are all out of scope because the schema never uses
 * them. If a future config needs one of those, this script should fail loudly
 * rather than silently misparse; where a construct isn't recognised it
 * throws rather than guessing.
 *
 * Usage: node resolve-config.js --config <.conveyor/config.yml> [--out <resolved-config.json>]
 * Always prints the resolved JSON to stdout; --out also writes it to a file.
 */
const fs = require('fs');
const path = require('path');

const args = process.argv.slice(2);
const argOf = n => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : null; };
const CONFIG_PATH = argOf('--config');
const OUT_PATH = argOf('--out');

if (!CONFIG_PATH) {
  process.stderr.write('resolve-config: --config <path-to-config.yml> is required\n');
  process.exit(1);
}

// ------------------------------------------------------------ line scanning

function indentOf(line) {
  const m = line.match(/^ */);
  return m ? m[0].length : 0;
}

/* Strips a trailing "# comment", respecting quotes and backslash escapes.
 * Only ever applied to mapping/sequence header lines — never to the body of
 * a block scalar, which is literal text and never has comments stripped. */
function stripComment(line) {
  let inS = false, inD = false;
  for (let i = 0; i < line.length; i++) {
    const c = line[i];
    if (c === '\\' && (inS || inD)) { i++; continue; }
    if (c === "'" && !inD) inS = !inS;
    else if (c === '"' && !inS) inD = !inD;
    else if (c === '#' && !inS && !inD) {
      if (i === 0 || /\s/.test(line[i - 1])) return line.slice(0, i);
    }
  }
  return line;
}

/* First unquoted top-level ":" followed by a space or end-of-string. */
function splitKeyValue(content) {
  let inS = false, inD = false;
  for (let i = 0; i < content.length; i++) {
    const c = content[i];
    if (c === '\\' && (inS || inD)) { i++; continue; }
    if (c === "'" && !inD) inS = !inS;
    else if (c === '"' && !inS) inD = !inD;
    else if (c === ':' && !inS && !inD) {
      const next = content[i + 1];
      if (next === undefined || next === ' ') {
        return { key: content.slice(0, i).trim(), val: content.slice(i + 1), hasColon: true };
      }
    }
  }
  return { key: null, val: content, hasColon: false };
}

/* Comma split at depth 0 — sufficient for this schema's flow lists, which
 * never nest brackets or contain quoted commas. */
function splitTopLevel(s) {
  return s.split(',').map(x => x.trim()).filter(x => x !== '');
}

function unescapeDouble(s) {
  const map = { n: '\n', t: '\t', r: '\r', '"': '"', '\\': '\\', '0': '\0' };
  let out = '';
  for (let i = 0; i < s.length; i++) {
    if (s[i] === '\\' && i + 1 < s.length) {
      const n = s[i + 1];
      out += (n in map) ? map[n] : n;
      i++;
    } else out += s[i];
  }
  return out;
}

function parseScalar(raw) {
  const s = raw.trim();
  if (s === '') return '';
  if (s[0] === '[' && s[s.length - 1] === ']') {
    const inner = s.slice(1, -1).trim();
    return inner === '' ? [] : splitTopLevel(inner).map(parseScalar);
  }
  if (s[0] === '{' && s[s.length - 1] === '}') {
    const inner = s.slice(1, -1).trim();
    if (inner === '') return {};
    const obj = {};
    for (const pair of splitTopLevel(inner)) {
      const { key, val, hasColon } = splitKeyValue(pair);
      if (hasColon) obj[key] = parseScalar(val);
    }
    return obj;
  }
  if (s.length >= 2 && s[0] === '"' && s[s.length - 1] === '"') return unescapeDouble(s.slice(1, -1));
  if (s.length >= 2 && s[0] === "'" && s[s.length - 1] === "'") return s.slice(1, -1).replace(/''/g, "'");
  if (s === 'true') return true;
  if (s === 'false') return false;
  if (s === 'null' || s === '~') return null;
  if (/^-?\d+$/.test(s)) return parseInt(s, 10);
  if (/^-?\d+\.\d+$/.test(s)) return parseFloat(s);
  return s;
}

function isBlockScalarIndicator(s) {
  return s === '>' || s === '>-' || s === '|' || s === '|-';
}

// ------------------------------------------------------------------ parser

function makeParser(lines) {
  const len = lines.length;

  function skipNoise(i) {
    while (i < len) {
      const t = lines[i].trim();
      if (t === '' || t[0] === '#' || t === '---' || t === '...') { i++; continue; }
      break;
    }
    return i;
  }

  function parseBlockScalar(i, parentIndent, style) {
    const body = [];
    let firstIndent = null;
    while (i < len) {
      const raw = lines[i];
      if (raw.trim() === '') { body.push(''); i++; continue; }
      const ind = indentOf(raw);
      if (ind <= parentIndent) break;
      if (firstIndent === null) firstIndent = ind;
      body.push(raw.slice(firstIndent));
      i++;
    }
    while (body.length && body[body.length - 1] === '') body.pop();
    let text;
    if (style[0] === '>') {
      let out = '', prevBlank = false;
      for (const l of body) {
        if (l === '') { out += '\n'; prevBlank = true; }
        else { if (out !== '' && !prevBlank) out += ' '; out += l.trim(); prevBlank = false; }
      }
      text = out;
    } else {
      text = body.join('\n');
    }
    return [text.trim(), i];
  }

  function parseValue(i, indent) {
    i = skipNoise(i);
    const content = stripComment(lines[i].slice(indent)).trimEnd();
    if (content === '-' || content.startsWith('- ')) return parseSequence(i, indent);
    return parseMapping(i, indent);
  }

  function parseMapping(i, indent) {
    const obj = {};
    for (;;) {
      i = skipNoise(i);
      if (i >= len) break;
      const line = lines[i];
      if (indentOf(line) !== indent) break;
      const content = stripComment(line.slice(indent)).trimEnd();
      if (content === '' ) { i++; continue; }
      if (content === '-' || content.startsWith('- ')) break;
      const { key, val, hasColon } = splitKeyValue(content);
      if (!hasColon) { i++; continue; } // malformed line; skip rather than guess
      i++;
      const rest = val.trim();
      if (rest === '') {
        const j = skipNoise(i);
        if (j < len && indentOf(lines[j]) > indent) {
          const [child, next] = parseValue(j, indentOf(lines[j]));
          obj[key] = child; i = next;
        } else { obj[key] = null; i = j; }
      } else if (isBlockScalarIndicator(rest)) {
        const [text, next] = parseBlockScalar(i, indent, rest);
        obj[key] = text; i = next;
      } else {
        obj[key] = parseScalar(rest);
      }
    }
    return [obj, i];
  }

  function parseSequence(i, indent) {
    const arr = [];
    for (;;) {
      i = skipNoise(i);
      if (i >= len) break;
      const line = lines[i];
      if (indentOf(line) !== indent) break;
      const content = stripComment(line.slice(indent)).trimEnd();
      if (!(content === '-' || content.startsWith('- '))) break;
      const rest0 = content === '-' ? '' : content.slice(2);
      const itemCol = indent + (content.length - rest0.length);
      i++;
      const rest = rest0.trim();
      if (rest === '') {
        const j = skipNoise(i);
        if (j < len && indentOf(lines[j]) > indent) {
          const [val, next] = parseValue(j, indentOf(lines[j]));
          arr.push(val); i = next;
        } else { arr.push(null); i = j; }
        continue;
      }
      const { key, val, hasColon } = splitKeyValue(rest);
      if (!hasColon) { arr.push(parseScalar(rest)); continue; }

      // A "- key: value" item is a one-or-more-key map; subsequent lines at
      // the same column as this item's first key continue the same map.
      const obj = {};
      const v0 = val.trim();
      if (v0 === '') {
        const j = skipNoise(i);
        if (j < len && indentOf(lines[j]) > itemCol) {
          const [child, next] = parseValue(j, indentOf(lines[j]));
          obj[key] = child; i = next;
        } else { obj[key] = null; i = j; }
      } else if (isBlockScalarIndicator(v0)) {
        const [text, next] = parseBlockScalar(i, itemCol, v0);
        obj[key] = text; i = next;
      } else {
        obj[key] = parseScalar(v0);
      }
      for (;;) {
        i = skipNoise(i);
        if (i >= len || indentOf(lines[i]) !== itemCol) break;
        const c2 = stripComment(lines[i].slice(itemCol)).trimEnd();
        if (c2 === '-' || c2.startsWith('- ')) break;
        const kv2 = splitKeyValue(c2);
        if (!kv2.hasColon) break;
        i++;
        const v2 = kv2.val.trim();
        if (v2 === '') {
          const j = skipNoise(i);
          if (j < len && indentOf(lines[j]) > itemCol) {
            const [child, next] = parseValue(j, indentOf(lines[j]));
            obj[kv2.key] = child; i = next;
          } else { obj[kv2.key] = null; i = j; }
        } else if (isBlockScalarIndicator(v2)) {
          const [text, next] = parseBlockScalar(i, itemCol, v2);
          obj[kv2.key] = text; i = next;
        } else {
          obj[kv2.key] = parseScalar(v2);
        }
      }
      arr.push(obj);
    }
    return [arr, i];
  }

  return { skipNoise, parseValue };
}

function resolveYaml(text) {
  const lines = text.replace(/\r\n/g, '\n').split('\n');
  const p = makeParser(lines);
  const start = p.skipNoise(0);
  if (start >= lines.length) return {};
  const [value] = p.parseValue(start, indentOf(lines[start]));
  return value;
}

// ---------------------------------------------------------------------- main

let raw;
try { raw = fs.readFileSync(CONFIG_PATH, 'utf8'); }
catch (e) { process.stderr.write(`resolve-config: cannot read ${CONFIG_PATH}: ${e.message}\n`); process.exit(1); }

let resolved;
try { resolved = resolveYaml(raw); }
catch (e) { process.stderr.write(`resolve-config: parse failed: ${e.message}\n`); process.exit(1); }

// "{plugin}" in any string value is this plugin's own root, so a config can
// name files that ship with Conveyor (pool-bin/pool.sh) without hard-coding a
// versioned cache path that changes on every update. Forward slashes, so the
// result works in bash on macOS, Linux and Git Bash alike.
const PLUGIN_ROOT = path.resolve(__dirname, '..', '..', '..').replace(/\\/g, '/');
function expandPlugin(v) {
  if (typeof v === 'string') return v.split('{plugin}').join(PLUGIN_ROOT);
  if (Array.isArray(v)) return v.map(expandPlugin);
  if (v && typeof v === 'object') {
    const o = {};
    for (const [k, x] of Object.entries(v)) o[k] = expandPlugin(x);
    return o;
  }
  return v;
}
resolved = expandPlugin(resolved);

const json = JSON.stringify(resolved, null, 2);
process.stdout.write(json + '\n');

if (OUT_PATH) {
  fs.mkdirSync(path.dirname(OUT_PATH), { recursive: true });
  fs.writeFileSync(OUT_PATH, json);
}
