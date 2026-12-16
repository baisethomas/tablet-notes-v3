const test = require('node:test');
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const path = require('node:path');

// TAB-153: chat.js has two OpenAI call sites and neither was executed by any
// test. gpt-6-luna rejects `max_tokens` (TAB-152), so a call site that sent it
// again, or dropped the cap, would only show up in production. This runs the
// real handler in a child process with the OpenAI and Supabase clients stubbed.

function runChild() {
  const child = path.join(__dirname, 'chatHandlerRequest.child.js');
  const result = spawnSync(process.execPath, [child], { encoding: 'utf8', timeout: 20000 });
  assert.equal(result.status, 0, result.stdout + result.stderr);
  const lines = result.stdout.trim().split('\n').filter(Boolean);
  return JSON.parse(lines[lines.length - 1]);
}

test('chat.js sends both requests with max_completion_tokens and never max_tokens', () => {
  const report = runChild();
  assert.equal(report.callCount, 2, JSON.stringify(report));

  const q = report.questions;
  assert.equal(q.statusCode, 200);
  assert.deepEqual(q.returned, ['One?', 'Two?', 'Three?']);
  assert.equal(q.request.model, 'gpt-6-luna');
  assert.equal(q.request.max_completion_tokens, 500);
  assert.equal(q.request.hasMaxTokens, false);
  assert.equal(q.request.hasMaxOutputTokens, false);
  assert.equal(q.request.temperature, 0.7);
  assert.deepEqual(q.request.response_format, { type: 'json_object' });

  const c = report.chat;
  assert.equal(c.statusCode, 200);
  assert.equal(c.returned, 'A grounded answer.');
  assert.equal(c.request.model, 'gpt-6-luna');
  assert.equal(c.request.max_completion_tokens, 1000);
  assert.equal(c.request.hasMaxTokens, false);
  assert.equal(c.request.hasMaxOutputTokens, false);
  assert.equal(c.request.temperature, 0.7);
  assert.equal(c.request.response_format, null);
  assert.deepEqual(c.request.lastMessage, { role: 'user', content: 'What was the main point?' });
});
