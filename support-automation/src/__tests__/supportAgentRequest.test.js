const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const { SupportAgent } = require('../supportAgent');
const { runSupportWorkflow } = require('../supportAutomation');
const { deriveStages } = require('../agentRunRecorder');

const context = {
  productName: 'Tablet Notes',
  supportSignature: 'Tablet Notes Support',
  agentGuidance: 'Prioritize lost recordings.',
  subject: 'Question',
  customer: { firstName: 'Jordan', email: 'jordan@example.com' },
  latestCustomerMessage: 'How do I export a note?',
  detectedMetadata: {}
};

const fallbackTriage = {
  category: 'needs_review',
  priority: 3,
  labels: ['support'],
  summary: 'Fallback summary.',
  shouldCreateLinearIssue: false,
  shouldStartEngineeringWork: false
};

const decision = {
  category: 'how_to',
  priority: 4,
  labels: ['support'],
  summary: 'Customer wants to export a note.',
  shouldCreateLinearIssue: false,
  shouldStartEngineeringWork: false,
  draftReply: 'Hi Jordan,\n\nOpen the note and tap Share.\n\nThanks,\nTablet Notes Support'
};

function completion(content, finishReason = 'stop') {
  return { choices: [{ finish_reason: finishReason, message: { content } }] };
}

function fakeOpenAI(handler) {
  const calls = [];
  return {
    calls,
    chat: {
      completions: {
        create: async (body, options) => {
          calls.push({ body, options });
          return handler(body);
        }
      }
    }
  };
}

function apiError(status, message, param) {
  const error = new Error(`${status} ${message}`);
  error.status = status;
  if (param) error.param = param;
  return error;
}

test.beforeEach(() => {
  delete process.env.SUPPORT_AGENT_MODEL;
});

test('defaults to gpt-6-luna and sends the parameters it accepts (TAB-162)', async () => {
  const openAIClient = fakeOpenAI(() => completion(JSON.stringify(decision)));

  const result = await new SupportAgent({ openAIClient }).analyze(context, fallbackTriage);

  assert.equal(result.triage.category, 'how_to');
  assert.equal(openAIClient.calls.length, 1);
  const { body, options } = openAIClient.calls[0];
  assert.equal(body.model, 'gpt-6-luna');
  assert.equal(body.max_completion_tokens, 4000);
  assert.equal('max_tokens' in body, false);
  assert.equal(body.temperature, 0.2);
  assert.deepEqual(body.response_format, { type: 'json_object' });
  assert.ok(options.signal instanceof AbortSignal);
});

test('.env.example does not pin the retired model', () => {
  const example = fs.readFileSync(path.join(__dirname, '../../.env.example'), 'utf8');
  assert.match(example, /^SUPPORT_AGENT_MODEL=gpt-6-luna$/m);
});

for (const [name, error] of [
  ['param', apiError(400, 'Invalid request', 'temperature')],
  ['message', apiError(400, "Unsupported value: 'temperature' does not support 0.2 with this model.")]
]) {
  test(`a 400 rejecting temperature (by ${name}) is retried once without it`, async () => {
    const openAIClient = fakeOpenAI((body) => {
      if ('temperature' in body) throw error;
      return completion(JSON.stringify(decision));
    });

    const result = await new SupportAgent({ openAIClient }).analyze(context, fallbackTriage);

    assert.equal(result.triage.category, 'how_to');
    assert.equal(openAIClient.calls.length, 2);
    const [first, second] = openAIClient.calls;
    const { temperature, ...withoutTemperature } = first.body;
    assert.equal(temperature, 0.2);
    assert.deepEqual(second.body, withoutTemperature);
    assert.equal(second.options.signal, first.options.signal);
  });
}

for (const [name, error] of [
  ['a 400 about another parameter', apiError(400, 'temperature note', 'max_completion_tokens')],
  ['a 400 that only mentions temperature', apiError(400, 'Invalid prompt: what temperature is it')],
  ['a retired model', apiError(404, 'The model does not exist')],
  ['a rate limit', apiError(429, 'temperature')]
]) {
  test(`${name} is thrown without a retry`, async () => {
    const openAIClient = fakeOpenAI(() => { throw error; });

    await assert.rejects(new SupportAgent({ openAIClient }).analyze(context, fallbackTriage), error);
    assert.equal(openAIClient.calls.length, 1);
  });
}

// normalizeAgentDecision turns '{}' into the keyword fallback, so without an
// error these runs would be recorded as a working AI call.
for (const [name, response, pattern] of [
  ['an empty reply', completion(''), /empty reply/],
  ['a reply cut off during reasoning', completion('', 'length'), /cut off/],
  ['a reply cut off mid-answer', completion('{"category":"how_to"', 'length'), /cut off/],
  ['an empty object', completion('{}'), /no usable decision/],
  ['a null reply', completion('null'), /no usable decision/],
  ['an unknown category', completion('{"category":"not-real","priority":1}'), /no usable decision/]
]) {
  test(`${name} is an error, not a silent fallback`, async () => {
    const openAIClient = fakeOpenAI(() => response);

    await assert.rejects(new SupportAgent({ openAIClient }).analyze(context, fallbackTriage), pattern);
  });
}

test('a partial reply keeps its usable fields and fills the rest from the fallback', async () => {
  const openAIClient = fakeOpenAI(() => completion('{"category":"how_to","priority":4}'));

  const { triage, draftReply } = await new SupportAgent({ openAIClient }).analyze(context, fallbackTriage);

  assert.deepEqual(triage, { ...fallbackTriage, category: 'how_to', priority: 4 });
  assert.ok(draftReply.length > 20);
});

test('an empty object still drafts the fallback reply and is recorded as llm:fail', async () => {
  const supportAgent = new SupportAgent({ openAIClient: fakeOpenAI(() => completion('{}')) });
  const drafts = [];

  const result = await runSupportWorkflow({
    eventName: 'convo.created',
    payload: { id: 123 },
    helpScoutClient: {
      getConversation: async () => ({
        id: 123,
        subject: 'Question',
        mailbox: { id: 100 },
        customer: { id: 456, firstName: 'Jordan', email: 'jordan@example.com' },
        _embedded: { threads: [{ type: 'customer', body: 'How do I export a note?' }] }
      }),
      createDraftReply: async (_conversationId, input) => {
        drafts.push(input.text);
        return { id: 999 };
      },
      createNote: async () => ({ id: 1000 })
    },
    linearClient: { createIssue: async () => ({ id: 'issue-id' }) },
    supportAgent,
    config: {
      inboxRoutes: {
        100: {
          productName: 'Tablet Notes',
          mailboxName: 'TabletNotes-support',
          supportEmail: 'support@tabletnotes.io',
          supportSignature: 'Tablet Notes Support',
          agentGuidance: 'Prioritize lost recordings.',
          linearTeamId: 'tablet-notes-team'
        }
      }
    }
  });

  assert.equal(drafts.length, 1);
  assert.match(drafts[0], /Tablet Notes Support/);
  assert.match(result.agentError, /no usable decision/);
  assert.match(deriveStages(result, { llmEnabled: true }), /llm:fail/);
});
