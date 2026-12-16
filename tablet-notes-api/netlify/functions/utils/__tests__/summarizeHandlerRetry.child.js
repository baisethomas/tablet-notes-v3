'use strict';

// Isolated process: stubs openai / supabase before loading summarize.js so
// the sibling utils tests (which require the real @supabase/supabase-js) are
// not poisoned via require.cache.

const Module = require('module');
const originalLoad = Module._load;

const NARRATIVE = `TITLE: A Message of Hope

This sermon was a warm conversation about trusting God when life is hard.
The speaker told stories and encouraged the congregation to keep going.
There was no list of passages and no section headings at all.
`;

const SECTIONED = `TITLE: Hope That Holds

**Main Scripture Text**
Romans 8:28

**Brief Summary**
The speaker taught that hope is disciplined remembrance of God's faithfulness.

**Key Points**
- Trust God's hands before the story makes sense.

**Memorable Elements**
Hope is not denial. Hope is disciplined remembrance.

**Scripture References**
- Romans 8:28
`;

// The same summary with the "##" headings gpt-6-luna writes (TAB-154).
const HASHED = `# ${SECTIONED.replace(/\*\*(.+?)\*\*/g, '## $1')}`;

const openaiCalls = [];
const openaiRequests = [];

function MockOpenAI() {
  return {
    chat: {
      completions: {
        create: async (body, options) => {
          openaiCalls.push(body.messages);
          openaiRequests.push({
            model: body.model,
            max_completion_tokens: body.max_completion_tokens,
            legacy_max_tokens: body.max_tokens,
            hasSignal: Boolean(options && options.signal)
          });
          const mode = process.env.SUMMARIZE_MOCK || 'retry';
          if (mode === 'abort-first' || (mode === 'abort-second' && openaiCalls.length === 2)) {
            const err = new Error('Request was aborted.');
            err.name = 'APIUserAbortError';
            throw err;
          }
          if (mode === 'provider-retry' && openaiCalls.length === 2) {
            const err = new Error('provider unavailable');
            err.name = 'APIError';
            throw err;
          }
          if (mode === 'provider-error') {
            const err = new Error('provider unavailable');
            err.name = 'APIError';
            throw err;
          }
          if (mode === 'retry-429' && openaiCalls.length === 2) {
            const err = new Error('429 Rate limit exceeded. Please try again in 1.23s');
            err.name = 'RateLimitError';
            err.code = 'rate_limit_exceeded';
            err.status = 429;
            err.response = { status: 429, statusText: 'Too Many Requests' };
            throw err;
          }
          if (mode === 'retry-5xx' && openaiCalls.length === 2) {
            const err = new Error('Internal server error');
            err.name = 'InternalServerError';
            err.status = 500;
            err.response = { status: 500, statusText: 'Internal Server Error' };
            throw err;
          }
          // Production aborts only when the wall timer fires, and that
          // rejection is synchronous. The SDK's abort error arrives later.
          if (mode === 'wall-retry' && openaiCalls.length === 2) {
            return await new Promise((_, reject) => {
              const fail = () => {
                const err = new Error('Request was aborted.');
                err.name = 'APIUserAbortError';
                reject(err);
              };
              const signal = options && options.signal;
              if (signal && signal.aborted) {
                setTimeout(fail, 0);
                return;
              }
              if (signal) signal.addEventListener('abort', () => setTimeout(fail, 0));
            });
          }
          const content = mode === 'hash-headings' ? HASHED : openaiCalls.length === 1 ? NARRATIVE : SECTIONED;
          return {
            choices: [{ message: { content } }],
            usage: { total_tokens: openaiCalls.length === 1 ? 10 : 20 }
          };
        }
      }
    }
  };
}

const mockSupabase = {
  createClient: () => ({
    from: () => ({
      select: () => ({
        eq: () => ({
          single: async () => ({
            data: {
              subscription_tier: 'free',
              subscription_status: 'free',
              subscription_expiry: null
            },
            error: null
          })
        })
      })
    })
  })
};

Module._load = function (request, parent, isMain) {
  if (request === 'openai') return MockOpenAI;
  if (request === '@supabase/supabase-js') return mockSupabase;
  return originalLoad.apply(this, arguments);
};

process.env.OPENAI_API_KEY = process.env.OPENAI_API_KEY || 'test-openai-key';
process.env.SUPABASE_URL = process.env.SUPABASE_URL || 'https://example.supabase.co';
process.env.SUPABASE_SERVICE_ROLE_KEY = process.env.SUPABASE_SERVICE_ROLE_KEY || 'test-service-role';
process.env.ASSEMBLYAI_WEBHOOK_SECRET = process.env.ASSEMBLYAI_WEBHOOK_SECRET || 'test-internal-secret';
process.env.LOG_LEVEL = process.env.LOG_LEVEL || 'ERROR';

const { handler } = require('../../summarize');
const { buildRetryUserMessage, missingRequiredHeadings } = require('../summaryFormat');

const USER_ID = '11111111-1111-4111-8111-111111111111';
const transcript = 'The pastor taught from Romans 8:28 that God works all things for good for those who love him. '.repeat(2);

(async () => {
  const response = await handler(
    {
      httpMethod: 'POST',
      headers: {
        'x-tabletnotes-internal-secret': process.env.ASSEMBLYAI_WEBHOOK_SECRET,
        'content-type': 'application/json'
      },
      body: JSON.stringify({
        userId: USER_ID,
        text: transcript,
        serviceType: 'Sermon',
        length: 'medium',
        tone: 'conversational'
      })
    },
    {}
  );

  const body = JSON.parse(response.body || '{}');
  const mode = process.env.SUMMARIZE_MOCK || 'retry';
  const retryUser = buildRetryUserMessage(missingRequiredHeadings(NARRATIVE));
  const secondMessages = openaiCalls[1] || [];
  const assistant = secondMessages.find((m) => m.role === 'assistant');
  const lastUser = [...secondMessages].reverse().find((m) => m.role === 'user');

  const report = {
    statusCode: response.statusCode,
    callCount: openaiCalls.length,
    success: body.success === true,
    summary: body.data && body.data.summary,
    title: body.data && body.data.title,
    secondHasAssistantFirstContent: Boolean(assistant && assistant.content === NARRATIVE),
    secondHasRetryUserMessage: Boolean(lastUser && lastUser.content === retryUser),
    returnedSectionedSummary: Boolean(body.data && String(body.data.summary).includes('**Brief Summary**')),
    model: openaiRequests[0] && openaiRequests[0].model,
    maxTokens: openaiRequests[0] && openaiRequests[0].max_completion_tokens,
    sentLegacyMaxTokens: openaiRequests.some((r) => r.legacy_max_tokens !== undefined),
    passedSignal: openaiRequests.every((r) => r.hasSignal),
    sameRequest: openaiRequests.every((r) => r.model === 'gpt-6-luna' && r.max_completion_tokens === 5000),
    mode,
    errorMessage: body.message || null
  };

  process.stdout.write(`${JSON.stringify(report)}\n`);
  const happy =
    report.statusCode === 200 &&
    report.callCount === 2 &&
    report.success &&
    report.secondHasAssistantFirstContent &&
    report.secondHasRetryUserMessage &&
    report.returnedSectionedSummary &&
    report.model === 'gpt-6-luna' &&
    report.maxTokens === 5000 &&
    report.passedSignal &&
    report.sameRequest;
  const abortFirst = report.statusCode === 408 && report.callCount === 1 && typeof report.errorMessage === 'string' && report.errorMessage.includes('timed out');
  const abortSecond = report.statusCode === 200 && report.callCount === 2 && report.success && typeof report.summary === 'string' && report.summary.includes('warm conversation');
  const providerError = report.statusCode === 500 && report.callCount === 1 && report.errorMessage === 'provider unavailable';
  const wallRetry = report.statusCode === 200 && report.callCount === 2 && report.success && typeof report.summary === 'string' && report.summary.includes('warm conversation');
  const retryKeptFirst = wallRetry;
  const hashHeadings = report.statusCode === 200 && report.callCount === 1 && report.success;
  const ok = mode === 'abort-first' ? abortFirst
    : mode === 'hash-headings' ? hashHeadings
    : mode === 'abort-second' ? abortSecond
    : mode === 'provider-error' ? providerError
    : mode === 'wall-retry' ? wallRetry
    : mode === 'provider-retry' || mode === 'retry-429' || mode === 'retry-5xx' ? retryKeptFirst
    : happy;
  process.exit(ok ? 0 : 1);
})().catch((err) => {
  process.stderr.write(`${err && err.stack ? err.stack : err}\n`);
  process.exit(1);
});
