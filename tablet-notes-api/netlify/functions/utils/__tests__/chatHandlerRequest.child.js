'use strict';

// Isolated process: stubs openai / supabase before loading chat.js so the
// sibling utils tests (which require the real clients) are not poisoned via
// require.cache. Runs both chat.js call sites and prints what each one sent
// to the OpenAI client (TAB-153).

const Module = require('module');
const originalLoad = Module._load;

const openaiRequests = [];

function MockOpenAI() {
  return {
    chat: {
      completions: {
        create: async (body) => {
          openaiRequests.push(body);
          const content = body.response_format
            ? JSON.stringify({ questions: ['One?', 'Two?', 'Three?'] })
            : 'A grounded answer.';
          return { choices: [{ message: { content } }] };
        }
      }
    }
  };
}

const mockSupabase = {
  createClient: () => ({
    auth: {
      getUser: async () => ({
        data: { user: { id: '11111111-1111-4111-8111-111111111111' } },
        error: null
      })
    }
  })
};

Module._load = function (request) {
  if (request === 'openai') return MockOpenAI;
  if (request === '@supabase/supabase-js') return mockSupabase;
  return originalLoad.apply(this, arguments);
};

process.env.OPENAI_API_KEY = 'test-openai-key';
process.env.SUPABASE_URL = 'https://example.supabase.co';
process.env.SUPABASE_ANON_KEY = 'test-anon-key';
process.env.LOG_LEVEL = 'ERROR';
delete process.env.UPSTASH_REDIS_REST_URL;
delete process.env.UPSTASH_REDIS_REST_TOKEN;

const { handler } = require('../../chat');

const context = { title: 'Hope', serviceType: 'Sermon', date: '2026-12-13', summary: 'A summary.' };

function call(payload) {
  return handler(
    {
      httpMethod: 'POST',
      headers: { authorization: 'Bearer test-token', 'content-type': 'application/json' },
      body: JSON.stringify(payload)
    },
    {}
  );
}

function describe(request) {
  if (!request) return null;
  return {
    model: request.model,
    max_completion_tokens: request.max_completion_tokens,
    hasMaxTokens: 'max_tokens' in request,
    hasMaxOutputTokens: 'maxOutputTokens' in request,
    temperature: request.temperature,
    response_format: request.response_format || null,
    lastMessage: request.messages[request.messages.length - 1]
  };
}

(async () => {
  const questions = await call({ action: 'generateQuestions', context, count: 3 });
  const chat = await call({ message: 'What was the main point?', context });
  const questionsBody = JSON.parse(questions.body || '{}');
  const chatBody = JSON.parse(chat.body || '{}');

  process.stdout.write('\n' + JSON.stringify({
    callCount: openaiRequests.length,
    questions: {
      statusCode: questions.statusCode,
      returned: questionsBody.data && questionsBody.data.questions,
      request: describe(openaiRequests[0])
    },
    chat: {
      statusCode: chat.statusCode,
      returned: chatBody.data && chatBody.data.response,
      request: describe(openaiRequests[1])
    }
  }) + '\n');
})().catch((err) => {
  process.stdout.write('\n' + JSON.stringify({ crashed: String(err && err.stack || err) }) + '\n');
  process.exit(1);
});
