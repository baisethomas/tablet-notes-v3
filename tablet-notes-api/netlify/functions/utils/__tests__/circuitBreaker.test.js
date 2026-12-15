const test = require('node:test');
const assert = require('node:assert/strict');
const { CircuitBreaker } = require('../security');

function abortError() {
  const err = new Error('Request was aborted.');
  err.name = 'APIUserAbortError';
  err.circuitNeutral = true;
  return err;
}

test('five real failures open the breaker', async () => {
  const breaker = new CircuitBreaker(5, 30000);
  for (let i = 0; i < 5; i++) {
    await assert.rejects(() => breaker.execute(async () => {
      throw new Error('provider down');
    }));
  }
  assert.equal(breaker.state, 'OPEN');
  assert.equal(breaker.failureCount, 5);
});

test('deadline aborts do not count as breaker failures', async () => {
  const breaker = new CircuitBreaker(5, 30000);
  for (let i = 0; i < 5; i++) {
    await assert.rejects(() => breaker.execute(async () => {
      throw abortError();
    }), (err) => err.circuitNeutral === true);
  }
  assert.equal(breaker.state, 'CLOSED');
  assert.equal(breaker.failureCount, 0);
  await breaker.execute(async () => 'ok');
  assert.equal(breaker.state, 'CLOSED');
});
