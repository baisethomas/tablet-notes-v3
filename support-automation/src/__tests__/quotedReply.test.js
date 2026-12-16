const test = require('node:test');
const assert = require('node:assert/strict');

const { buildSupportContext, runSupportWorkflow, triageSupportContext } = require('../supportAutomation');

// TAB-161: the bot read the email quoted under a reply as if the customer had
// written it. Apple's TestFlight footer says "Beta versions of apps may crash",
// so a thank-you became an urgent crash ticket (TAB-159).

const TESTFLIGHT_EMAIL = [
  'Tablet Notes 1.0.2 (1) is ready to test on iOS.',
  'To test this app, open TestFlight on your iOS device using iOS 17.6 or later and install the update.',
  'Beta versions of apps may crash or result in data loss.'
];
const ATTRIBUTION = 'On Tue, Dec 15, 2026, 5:14 PM Pat Lee via TestFlight &lt;no_reply@example.com&gt; wrote:';

function contextFor(...bodies) {
  return buildSupportContext({
    id: 1,
    subject: 'Re: Tablet Notes 1.0.2 (1) for iOS is now available to test.',
    customer: { id: 2, firstName: 'Jordan', email: 'jordan@example.com' },
    mailbox: { id: 42 },
    _embedded: {
      threads: bodies.map((body, index) => ({
        type: 'customer',
        body,
        createdAt: `2026-12-16T03:0${index}:00Z`
      }))
    }
  });
}

const replyFormats = {
  'unmarked text': ['Thanks, I\'ll update.', ATTRIBUTION, ...TESTFLIGHT_EMAIL].join('<br>'),
  'plain text with > markers': ['Thanks, I\'ll update.', '', ATTRIBUTION, ...TESTFLIGHT_EMAIL.map((line) => `&gt; ${line}`)].join('\n'),
  'an attribution wrapped over two lines': ['Thanks, I\'ll update.', 'On Tue, Dec 15, 2026 at 5:14 PM Pat Lee via TestFlight', '&lt;no_reply@example.com&gt; wrote:', ...TESTFLIGHT_EMAIL].join('\n'),
  'Gmail HTML': `<div>Thanks, I'll update.</div><div class="gmail_quote"><div>${ATTRIBUTION}<br></div><blockquote class="gmail_quote"><p>${TESTFLIGHT_EMAIL.join('</p><p>')}</p></blockquote></div>`,
  'iPhone Mail HTML, with the attribution inside its own quote': `Thanks, I'll update.<div><br><blockquote type="cite">${ATTRIBUTION}<br><br></blockquote></div><blockquote type="cite"><div>${TESTFLIGHT_EMAIL.join('</div><div>')}</div></blockquote>`,
  'plain text with the attribution marked too': ['Thanks, I\'ll update.', `&gt; ${ATTRIBUTION}`, ...TESTFLIGHT_EMAIL.map((line) => `&gt; ${line}`)].join('\n'),
  'nested HTML quotes': `<p>Thanks, I'll update.</p><p>${ATTRIBUTION}</p><blockquote>Hello<blockquote>${TESTFLIGHT_EMAIL.join('<br>')}</blockquote>It may crash.</blockquote>`,
  'an Outlook original-message divider': ['Thanks, I\'ll update.', '-----Original Message-----', ...TESTFLIGHT_EMAIL].join('\n')
};

for (const [name, body] of Object.entries(replyFormats)) {
  test(`a thank-you above a quoted TestFlight email is not a crash report: ${name}`, () => {
    const context = contextFor(body);

    assert.equal(context.latestCustomerMessage, 'Thanks, I\'ll update.');
    assert.equal(context.allCustomerText, 'Thanks, I\'ll update.');
    assert.equal(context.detectedMetadata.osVersion, undefined);

    const triage = triageSupportContext(context);
    assert.equal(triage.category, 'needs_review');
    assert.equal(triage.shouldCreateLinearIssue, false);
  });
}

test('a real crash report above a quoted email is still urgent', () => {
  const context = contextFor(['It crashes when I open a sermon.', ATTRIBUTION, ...TESTFLIGHT_EMAIL].join('<br>'));

  assert.equal(context.latestCustomerMessage, 'It crashes when I open a sermon.');
  assert.equal(triageSupportContext(context).priority, 1);
});

test('a crash in an earlier customer message still counts after a later thank-you', () => {
  const context = contextFor('The app crashes on launch.', replyFormats['Gmail HTML']);

  assert.equal(triageSupportContext(context).priority, 1);
});

test('a reply typed below a marked quote is kept', () => {
  const below = 'The app crashes on launch.';
  const plain = contextFor([ATTRIBUTION, '&gt; How is the update?', '', below].join('\n'));
  const html = contextFor(`<p>${ATTRIBUTION}</p><blockquote>How is the update?</blockquote><p>${below}</p>`);

  const headerInside = contextFor(`<blockquote>${ATTRIBUTION}<br>How is the update?</blockquote><p>${below}</p>`);

  for (const context of [plain, html, headerInside]) {
    assert.equal(context.latestCustomerMessage, below);
    assert.equal(triageSupportContext(context).priority, 1);
  }
});

// Accepted limit: with no markers, a reply typed below the quote looks the same
// as the quoted email, which has blank lines of its own. Keeping it would bring
// back the false crash. The ticket still gets a draft and a note for a person.
test('text below an unmarked quote is dropped when there is also text above it', () => {
  const context = contextFor(['Hi,', ATTRIBUTION, ...TESTFLIGHT_EMAIL, '', 'It crashes.'].join('\n'));

  assert.equal(context.latestCustomerMessage, 'Hi,');
  assert.equal(triageSupportContext(context).category, 'needs_review');
});

test('a message that is nothing but a quote is kept whole', () => {
  const context = contextFor([ATTRIBUTION, 'The app crashes on launch.'].join('\n'));

  assert.match(context.latestCustomerMessage, /The app crashes on launch\./);
  assert.equal(triageSupportContext(context).priority, 1);
});

test('ordinary wording and an unclosed blockquote are not cut', () => {
  const wording = 'On Sunday my assistant wrote:\nthe app crashes at 9:30.';
  assert.equal(contextFor(wording).latestCustomerMessage, wording);

  const unclosed = contextFor('Hello<blockquote>the app crashes');
  assert.match(unclosed.latestCustomerMessage, /the app crashes/);
});

test('a thank-you above a quoted TestFlight email files no Linear issue', async () => {
  const created = [];
  const result = await runSupportWorkflow({
    eventName: 'convo.customer.reply.created',
    payload: { id: 1 },
    helpScoutClient: {
      getConversation: async () => ({
        id: 1,
        subject: 'Re: Tablet Notes 1.0.2 (1) for iOS is now available to test.',
        customer: { id: 2, firstName: 'Jordan' },
        mailbox: { id: 42 },
        _embedded: { threads: [{ type: 'customer', body: replyFormats['unmarked text'], createdAt: '2026-12-16T03:00:00Z' }] }
      }),
      createDraftReply: async () => ({}),
      createNote: async () => ({})
    },
    linearClient: { createIssue: async (input) => { created.push(input); return { id: 'x' }; } },
    config: {
      inboxRoutes: {
        42: {
          productName: 'Tablet Notes',
          mailboxName: 'TabletNotes-support',
          supportEmail: 'support@tabletnotes.io',
          supportSignature: 'Tablet Notes Support',
          agentGuidance: 'Prioritize crashes.',
          linearTeamId: 'team'
        }
      }
    }
  });

  assert.equal(result.processed, true);
  assert.deepEqual(created, []);
});
