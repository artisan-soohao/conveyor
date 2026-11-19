// Stub of `claude -p --output-format stream-json` for engine tests. Picks its role from the
// prompt and replays a scripted answer from FAKE_CLAUDE_SCRIPT (JSON: { verifier, auditor, reviewer }),
// each { bash: [{command, output, is_error}], out: <structured_output> }.
'use strict';
const fs = require('fs');
let prompt = '';
process.stdin.on('data', d => (prompt += d)).on('end', () => {
  const script = JSON.parse(fs.readFileSync(process.env.FAKE_CLAUDE_SCRIPT, 'utf8'));
  const role = /PROOF AUDITOR/.test(prompt) ? 'auditor' : /VERIFIER/.test(prompt) ? 'verifier' : 'reviewer';
  fs.appendFileSync(process.env.FAKE_CLAUDE_SCRIPT + '.calls', role + '\n');
  const s = script[role] || { bash: [], out: role === 'reviewer' ? { findings: [], least_confident: [] } : { items: [], audits: [] } };
  const emit = o => process.stdout.write(JSON.stringify(o) + '\n');
  (s.bash || []).forEach((b, i) => {
    emit({ type: 'assistant', message: { content: [{ type: 'tool_use', id: 't' + i, name: 'Bash', input: { command: b.command } }] } });
    emit({ type: 'user', message: { content: [{ type: 'tool_result', tool_use_id: 't' + i, content: b.output, is_error: !!b.is_error }] } });
  });
  emit({ type: 'result', is_error: false, structured_output: s.out });
});
