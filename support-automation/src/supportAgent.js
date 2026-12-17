const OpenAI = require('openai');
const { buildHelpScoutDraftReply } = require('./supportAutomation');

const VALID_CATEGORIES = new Set([
  'bug',
  'billing',
  'feature_request',
  'how_to',
  'needs_review',
  'account',
  'app_store_review'
]);

const DEFAULT_MODEL = 'gpt-6-luna';

// Reasoning tokens count against this cap. The TAB-149 run saw up to 1552 of
// them on summaries; the JSON answer, with its draft reply, needs under 1000.
const MAX_OUTPUT_TOKENS = 4000;

// Covers every attempt, SDK retries included. The function is killed at 60s
// (vercel.json), and the fallback draft, note and Linear issue still have to
// be written after a slow model call is given up on.
const REQUEST_TIMEOUT_MS = 35000;

// Same rule as tablet-notes-api/netlify/functions/utils/chatCompletion.js,
// which this separately deployed project cannot import.
const TEMPERATURE_REJECTED = /Unsupported (?:parameter|value):\s*['"`]?temperature\b/i;

class SupportAgent {
  constructor({
    apiKey = process.env.OPENAI_API_KEY,
    model = process.env.SUPPORT_AGENT_MODEL || DEFAULT_MODEL,
    openAIClient = null
  } = {}) {
    if (!openAIClient && !apiKey) {
      throw new Error('OpenAI API key is required for SupportAgent');
    }

    this.model = model;
    this.openAIClient = openAIClient || new OpenAI({ apiKey });
  }

  async analyze(context, fallbackTriage) {
    const { productName, supportSignature, agentGuidance } = context;
    const response = await this.createCompletion({
      model: this.model,
      messages: [
        {
          role: 'system',
          content: [
            `You are the ${productName} support triage agent.`,
            'Return only JSON. Do not send customer replies directly.',
            'Keep replies as drafts for human review.',
            agentGuidance,
            'Use priority 1 urgent, 2 high, 3 medium, 4 low.',
            'Create Linear issues for product bugs and feature requests. Do not create Linear issues for ordinary how-to or billing requests unless engineering is needed.'
          ].join('\n')
        },
        {
          role: 'user',
          content: JSON.stringify({
            expectedJsonShape: {
              category: 'bug | billing | feature_request | how_to | needs_review | account | app_store_review',
              priority: '1 | 2 | 3 | 4',
              labels: ['support', 'bug'],
              summary: 'one sentence internal summary',
              shouldCreateLinearIssue: true,
              shouldStartEngineeringWork: true,
              draftReply: `customer-facing draft reply signed ${supportSignature}`
            },
            fallbackTriage,
            ticket: context
          })
        }
      ],
      temperature: 0.2,
      max_completion_tokens: MAX_OUTPUT_TOKENS,
      response_format: { type: 'json_object' }
    });

    const choice = response.choices?.[0];
    if (choice?.finish_reason === 'length') {
      throw new Error(`${this.model} reply was cut off at ${MAX_OUTPUT_TOKENS} tokens`);
    }
    if (!choice?.message?.content) {
      throw new Error(`${this.model} returned an empty reply`);
    }

    const rawDecision = JSON.parse(choice.message.content);
    if (!hasUsableDecision(rawDecision)) {
      throw new Error(`${this.model} reply had no usable decision`);
    }

    return normalizeAgentDecision(rawDecision, fallbackTriage, context);
  }

  async createCompletion(body) {
    const completions = this.openAIClient.chat.completions;
    const options = { signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS) };

    try {
      return await completions.create(body, options);
    } catch (error) {
      if (!isUnsupportedTemperature(error)) throw error;
      console.warn(`[supportAgent] ${body.model} rejected temperature; retrying without it`);
      const { temperature: _dropped, ...withoutTemperature } = body;
      return completions.create(withoutTemperature, options);
    }
  }
}

function isUnsupportedTemperature(error) {
  if (error?.status !== 400) return false;
  if (error.param) return error.param === 'temperature';
  return TEMPERATURE_REJECTED.test(String(error.message || ''));
}

// Without a known category, normalizeAgentDecision uses nothing from the reply.
// Any other missing field is filled from the fallback.
function hasUsableDecision(rawDecision) {
  return VALID_CATEGORIES.has(rawDecision?.category);
}

function normalizeAgentDecision(rawDecision, fallbackTriage, context) {
  const fallbackDraft = buildHelpScoutDraftReply(context, fallbackTriage);

  if (!hasUsableDecision(rawDecision)) {
    return {
      triage: fallbackTriage,
      draftReply: fallbackDraft
    };
  }

  const category = rawDecision.category;
  const priority = normalizePriority(rawDecision.priority, fallbackTriage.priority);
  const labels = normalizeLabels(rawDecision.labels, fallbackTriage.labels);
  const summary = normalizeSummary(rawDecision.summary, fallbackTriage.summary);
  const shouldCreateLinearIssue = typeof rawDecision.shouldCreateLinearIssue === 'boolean'
    ? rawDecision.shouldCreateLinearIssue
    : fallbackTriage.shouldCreateLinearIssue;
  const shouldStartEngineeringWork = typeof rawDecision.shouldStartEngineeringWork === 'boolean'
    ? rawDecision.shouldStartEngineeringWork
    : fallbackTriage.shouldStartEngineeringWork;
  const draftReply = normalizeDraftReply(rawDecision.draftReply, fallbackDraft);

  return {
    triage: {
      category,
      priority,
      labels,
      summary,
      shouldCreateLinearIssue,
      shouldStartEngineeringWork
    },
    draftReply
  };
}

function normalizePriority(priority, fallbackPriority) {
  const numericPriority = Number(priority);
  if (!Number.isInteger(numericPriority)) {
    return fallbackPriority;
  }

  return Math.min(4, Math.max(1, numericPriority));
}

function normalizeLabels(labels, fallbackLabels) {
  if (!Array.isArray(labels)) {
    return fallbackLabels;
  }

  const normalized = labels
    .filter((label) => typeof label === 'string')
    .map((label) => label.trim().toLowerCase())
    .filter(Boolean)
    .slice(0, 8);

  return normalized.length > 0 ? Array.from(new Set(normalized)) : fallbackLabels;
}

function normalizeSummary(summary, fallbackSummary) {
  if (typeof summary !== 'string' || !summary.trim()) {
    return fallbackSummary;
  }

  return summary.trim().slice(0, 500);
}

function normalizeDraftReply(draftReply, fallbackDraft) {
  if (typeof draftReply !== 'string' || draftReply.trim().length < 20) {
    return fallbackDraft;
  }

  return draftReply.trim().slice(0, 3000);
}

module.exports = {
  SupportAgent,
  normalizeAgentDecision
};
