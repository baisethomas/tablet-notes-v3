const test = require('node:test');
const assert = require('node:assert/strict');
const { spawnSync } = require('node:child_process');
const path = require('node:path');

// TAB-120 Ternary 2b: completeWithHeadingRetry lives in summaryFormat.js, but
// the retry is only useful if summarize.js actually sends the first response
// back as an assistant message and asks for a rewrite. This runs the handler
// in a child process so the OpenAI / Supabase stubs cannot poison sibling
// tests that require the real clients.

test('summarize.js retries via OpenAI when the first response is narrative', () => {
  const child = path.join(__dirname, 'summarizeHandlerRetry.child.js');
  const result = spawnSync(process.execPath, [child], {
    encoding: 'utf8',
    timeout: 20000,
    env: {
      ...process.env,
      OPENAI_API_KEY: 'test-openai-key',
      SUPABASE_URL: 'https://example.supabase.co',
      SUPABASE_SERVICE_ROLE_KEY: 'test-service-role',
      ASSEMBLYAI_WEBHOOK_SECRET: 'test-internal-secret',
      LOG_LEVEL: 'ERROR'
    }
  });

  assert.equal(result.status, 0, result.stdout + result.stderr);
  const lines = result.stdout.trim().split('\n').filter(Boolean);
  const report = JSON.parse(lines[lines.length - 1]);
  assert.equal(report.statusCode, 200);
  assert.equal(report.callCount, 2);
  assert.equal(report.secondHasAssistantFirstContent, true);
  assert.equal(report.secondHasRetryUserMessage, true);
  assert.equal(report.returnedSectionedSummary, true);
  assert.equal(report.model, 'gpt-6-luna');
  assert.equal(report.maxTokens, 5000);
  // gpt-6-luna rejects `max_tokens` on the direct OpenAI API (TAB-152).
  assert.equal(report.sentLegacyMaxTokens, false);
  assert.equal(report.passedSignal, true);
  assert.equal(report.sameRequest, true);
});

function runHandler(mode, extraEnv) {
  const child = path.join(__dirname, 'summarizeHandlerRetry.child.js');
  const result = spawnSync(process.execPath, [child], {
    encoding: 'utf8',
    timeout: 20000,
    env: {
      ...process.env,
      OPENAI_API_KEY: 'test-openai-key',
      SUPABASE_URL: 'https://example.supabase.co',
      SUPABASE_SERVICE_ROLE_KEY: 'test-service-role',
      ASSEMBLYAI_WEBHOOK_SECRET: 'test-internal-secret',
      LOG_LEVEL: 'ERROR',
      SUMMARIZE_MOCK: mode,
      ...(extraEnv || {})
    }
  });
  assert.equal(result.status, 0, result.stdout + result.stderr);
  const lines = result.stdout.trim().split('\n').filter(Boolean);
  return JSON.parse(lines[lines.length - 1]);
}

test('summarize.js returns 408 when the first completion is aborted', () => {
  const report = runHandler('abort-first');
  assert.equal(report.statusCode, 408);
  assert.equal(report.callCount, 1);
  assert.match(report.errorMessage, /timed out/);
});

test('summarize.js does not report a provider error as a timeout', () => {
  const report = runHandler('provider-error');
  assert.equal(report.statusCode, 500);
  assert.equal(report.callCount, 1);
  assert.equal(report.errorMessage, 'provider unavailable');
});

test('a deadline during the heading retry keeps the first summary', () => {
  const report = runHandler('wall-retry', {
    SUMMARIZE_BUDGET_MS: '200',
    SUMMARIZE_RETRY_FLOOR_MS: '50'
  });
  assert.equal(report.statusCode, 200, JSON.stringify(report));
  assert.equal(report.callCount, 2);
  assert.match(report.summary, /warm conversation/);
});

test('summarize.js keeps the first summary when the heading retry hits a provider error', () => {
  const report = runHandler('provider-retry');
  assert.equal(report.statusCode, 200);
  assert.equal(report.callCount, 2);
  assert.match(report.summary, /warm conversation/);
});

test('summarize.js keeps the first summary when the heading retry is aborted', () => {
  const report = runHandler('abort-second');
  assert.equal(report.statusCode, 200);
  assert.equal(report.callCount, 2);
  assert.equal(report.success, true);
  assert.match(report.summary, /warm conversation/);
});

test('summarize.js keeps the first summary when the heading retry throws 429', () => {
  const report = runHandler('retry-429');
  assert.equal(report.statusCode, 200, JSON.stringify(report));
  assert.equal(report.callCount, 2);
  assert.equal(report.success, true);
  assert.match(report.summary, /warm conversation/);
});

test('summarize.js keeps the first summary when the heading retry throws 5xx', () => {
  const report = runHandler('retry-5xx');
  assert.equal(report.statusCode, 200, JSON.stringify(report));
  assert.equal(report.callCount, 2);
  assert.equal(report.success, true);
  assert.match(report.summary, /warm conversation/);
});

// TAB-154: shipped app versions print "##" as typed.
test('summarize.js returns bold headings when the model writes hash headings', () => {
  const report = runHandler('hash-headings');
  assert.equal(report.title, 'Hope That Holds');
  assert.doesNotMatch(report.summary, /#/);
  assert.match(report.summary, /^\*\*Key Points\*\*$/m);
  assert.match(report.summary, /^- Romans 8:28$/m);
});
