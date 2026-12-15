const test = require('node:test');
const assert = require('node:assert/strict');

const {
  createChatCompletion,
  isUnsupportedTemperature,
  _resetForTests
} = require('../chatCompletion');

function fakeOpenAI(handler) {
  const calls = [];
  return {
    calls,
    chat: {
      completions: {
        create: async (body, options) => {
          calls.push({ body, options });
          return handler(body, calls.length);
        }
      }
    }
  };
}

function apiError(status, message, param) {
  const err = new Error(`${status} ${message}`);
  err.status = status;
  if (param) err.param = param;
  return err;
}

test.beforeEach(() => _resetForTests());

test('sends the cap as max_completion_tokens and never as max_tokens (TAB-152)', async () => {
  const openai = fakeOpenAI(() => ({ ok: true }));
  const signal = { aborted: false };

  const result = await createChatCompletion(openai, {
    model: 'gpt-6-luna',
    messages: [{ role: 'user', content: 'hi' }],
    maxOutputTokens: 5000,
    temperature: 0.7,
    response_format: { type: 'json_object' }
  }, { signal });

  assert.deepEqual(result, { ok: true });
  assert.equal(openai.calls.length, 1);
  const { body, options } = openai.calls[0];
  assert.equal(body.max_completion_tokens, 5000);
  assert.equal('max_tokens' in body, false);
  assert.equal('maxOutputTokens' in body, false);
  assert.equal(body.temperature, 0.7);
  assert.deepEqual(body.response_format, { type: 'json_object' });
  assert.equal(body.model, 'gpt-6-luna');
  assert.equal(options.signal, signal);
});

test('a rejected temperature is retried once without it, and the answer is returned', async () => {
  const openai = fakeOpenAI((body) => {
    if ('temperature' in body) {
      throw apiError(400, "Unsupported value: 'temperature' does not support 0.7 with this model. Only the default (1) value is supported.", 'temperature');
    }
    return { ok: 'without temperature' };
  });

  const result = await createChatCompletion(openai, {
    model: 'gpt-6-luna', messages: [], maxOutputTokens: 1000, temperature: 0.7
  });

  assert.deepEqual(result, { ok: 'without temperature' });
  assert.equal(openai.calls.length, 2);
  assert.equal('temperature' in openai.calls[1].body, false);
  assert.equal(openai.calls[1].body.max_completion_tokens, 1000);
});

test('once a model has rejected temperature, later calls to it skip the doomed first request', async () => {
  const openai = fakeOpenAI((body) => {
    if ('temperature' in body) throw apiError(400, "Unsupported parameter: 'temperature' is not supported with this model.");
    return { ok: true };
  });
  const request = { model: 'gpt-6-luna', messages: [], maxOutputTokens: 500, temperature: 0.7 };

  await createChatCompletion(openai, request);
  await createChatCompletion(openai, request);

  assert.equal(openai.calls.length, 3);
  assert.equal('temperature' in openai.calls[2].body, false);

  // Another model is unaffected.
  const other = fakeOpenAI(() => ({ ok: true }));
  await createChatCompletion(other, { ...request, model: 'some-other-model' });
  assert.equal(other.calls[0].body.temperature, 0.7);
});

test('errors that are not about temperature are thrown unchanged and not retried', async () => {
  const cases = [
    apiError(400, "Unsupported parameter: 'max_tokens' is not supported with this model. Use 'max_completion_tokens' instead.", 'max_tokens'),
    apiError(429, 'Rate limit reached'),
    apiError(500, 'The server had an error'),
    // A 500 that merely mentions the word must not be mistaken for a rejected parameter.
    apiError(500, 'temperature service unavailable'),
    Object.assign(new Error('Request was aborted.'), { name: 'APIUserAbortError' })
  ];
  for (const err of cases) {
    const openai = fakeOpenAI(() => { throw err; });
    await assert.rejects(
      createChatCompletion(openai, { model: 'gpt-6-luna', messages: [], maxOutputTokens: 5000, temperature: 0.3 }),
      (thrown) => thrown === err
    );
    assert.equal(openai.calls.length, 1, err.message);
  }
});

test('if the retry without temperature also fails, that error is thrown', async () => {
  const second = apiError(500, 'The server had an error');
  const openai = fakeOpenAI((body) => {
    if ('temperature' in body) throw apiError(400, "Unsupported value: 'temperature'", 'temperature');
    throw second;
  });
  await assert.rejects(
    createChatCompletion(openai, { model: 'gpt-6-luna', messages: [], maxOutputTokens: 5000, temperature: 0.7 }),
    (thrown) => thrown === second
  );
  assert.equal(openai.calls.length, 2);
});

test('a request with no temperature is sent as-is and a temperature error is not retried', async () => {
  const err = apiError(400, "Unsupported value: 'temperature'", 'temperature');
  const openai = fakeOpenAI(() => { throw err; });
  await assert.rejects(
    createChatCompletion(openai, { model: 'gpt-6-luna', messages: [], maxOutputTokens: 5000 }),
    (thrown) => thrown === err
  );
  assert.equal(openai.calls.length, 1);
});

test('a 400 that mentions temperature for another reason is not retried and not remembered (TAB-153)', async () => {
  const err = apiError(400, 'Invalid request: the temperature sensor reading in your message could not be parsed.');
  let fail = true;
  const openai = fakeOpenAI(() => {
    if (fail) throw err;
    return { ok: true };
  });
  const request = { model: 'gpt-6-luna', messages: [], maxOutputTokens: 5000, temperature: 0.3 };

  await assert.rejects(createChatCompletion(openai, request), (thrown) => thrown === err);
  assert.equal(openai.calls.length, 1);

  // The model must not have been marked: the next call still sends temperature.
  fail = false;
  await createChatCompletion(openai, request);
  assert.equal(openai.calls[1].body.temperature, 0.3);
});

test('isUnsupportedTemperature only matches a 400 that rejects the temperature parameter', () => {
  assert.equal(isUnsupportedTemperature(apiError(400, "Unsupported value: 'temperature' does not support 0.7 with this model. Only the default (1) value is supported.")), true);
  assert.equal(isUnsupportedTemperature(apiError(400, "Unsupported parameter: 'temperature' is not supported with this model.")), true);
  assert.equal(isUnsupportedTemperature(apiError(400, 'temperature must be between 0 and 2')), false);
  assert.equal(isUnsupportedTemperature(apiError(400, "Unsupported parameter: 'max_tokens' is not supported. See the temperature docs.")), false);
  assert.equal(isUnsupportedTemperature(apiError(400, 'no message match', 'max_tokens')), false);

  assert.equal(isUnsupportedTemperature(apiError(400, 'bad', 'temperature')), true);
  assert.equal(isUnsupportedTemperature(apiError(400, "Unsupported value: 'temperature' does not support 0.2")), true);
  assert.equal(isUnsupportedTemperature(apiError(400, "Unsupported parameter: 'max_tokens'")), false);
  assert.equal(isUnsupportedTemperature(apiError(500, "Unsupported value: 'temperature'")), false);
  assert.equal(isUnsupportedTemperature(null), false);
  assert.equal(isUnsupportedTemperature(new Error('temperature')), false);
});
