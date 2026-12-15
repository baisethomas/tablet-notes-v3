/**
 * The one place a chat-completion request to OpenAI is shaped (TAB-152).
 *
 * `gpt-6-luna` on the direct OpenAI API rejects `max_tokens` with a 400 and
 * asks for `max_completion_tokens`. The model swap (TAB-149) was evaluated
 * through OpenRouter, which accepts `max_tokens`, so every production summary
 * failed from the moment it deployed. Callers pass `maxOutputTokens`; only
 * this module knows the wire name.
 *
 * Reasoning models can also refuse a non-default `temperature`. That could not
 * be checked before shipping this (the production key is not readable outside
 * Netlify), so a 400 that names `temperature` is retried once without it, and
 * the model is remembered for the life of the instance so later requests do
 * not pay for a request that is known to fail. Any other error is thrown
 * unchanged: this is not a general retry.
 */

const modelsRejectingTemperature = new Set();

// OpenAI's wording for a rejected parameter: "Unsupported parameter:
// 'temperature' ..." or "Unsupported value: 'temperature' does not support
// ...". A 400 that only mentions the word must not match (TAB-153): a match
// drops temperature for this model until the instance is recycled.
const TEMPERATURE_REJECTED = /Unsupported (?:parameter|value):\s*['"`]?temperature\b/i;

function isUnsupportedTemperature(err) {
  if (!err || err.status !== 400) return false;
  if (err.param === 'temperature') return true;
  if (err.param) return false;
  return TEMPERATURE_REJECTED.test(String(err.message || ''));
}

async function createChatCompletion(openai, request, options) {
  const { maxOutputTokens, ...rest } = request;
  const body = { ...rest };
  if (maxOutputTokens !== undefined) {
    body.max_completion_tokens = maxOutputTokens;
  }
  if (modelsRejectingTemperature.has(body.model)) {
    delete body.temperature;
  }

  try {
    return await openai.chat.completions.create(body, options);
  } catch (err) {
    if (!('temperature' in body) || !isUnsupportedTemperature(err)) throw err;
    modelsRejectingTemperature.add(body.model);
    console.warn(`[chatCompletion] ${body.model} rejected temperature; retrying without it`);
    const { temperature: _dropped, ...withoutTemperature } = body;
    return openai.chat.completions.create(withoutTemperature, options);
  }
}

function _resetForTests() {
  modelsRejectingTemperature.clear();
}

module.exports = {
  createChatCompletion,
  isUnsupportedTemperature,
  _resetForTests
};
