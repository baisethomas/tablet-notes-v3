// Turns a Help Scout thread body into the text the customer wrote.
//
// Email replies carry the message they answer. Triage looks for words like
// "crash", so quoted text must go first: Apple's TestFlight footer alone says
// "Beta versions of apps may crash" (TAB-161).
//
// Dropping a real report is worse than keeping a quote, so anything that is
// not clearly a quoted email stays, and a message that would end up empty is
// kept whole.

const ATTRIBUTION = /^On\b.*\b20\d{2}\b.*\bwrote:$/;
const ATTRIBUTION_TIME = /\d{1,2}:\d{2}/;
const ATTRIBUTION_MAX_LINES = 3;
const ORIGINAL_MESSAGE = /^-{2,}\s*Original Message\s*-{2,}$/i;

function extractCustomerText(body) {
  const text = markBlockquotes(String(body || ''));
  return withoutQuotedEmail(text) || text;
}

function withoutQuotedEmail(text) {
  const lines = text.split('\n').map((line) => line.trim());

  for (let index = 0; index < lines.length; index += 1) {
    const headerLength = quoteHeaderLength(lines, index);
    if (headerLength === 0) continue;

    const before = lines.slice(0, index);
    const after = lines.slice(index + headerLength);
    const firstLine = after.find(Boolean) || '';
    // With ">" markers the quote's end is known, so a reply typed below it is
    // kept. Without them, everything under the header is the quoted email.
    const below = firstLine.startsWith('>') ? after.filter((line) => !line.startsWith('>')) : [];
    return [...before, ...below].join('\n').replace(/\n{3,}/g, '\n\n').trim();
  }

  return text;
}

/** How many lines the quote header at `index` takes up, or 0 if there is none. */
function quoteHeaderLength(lines, index) {
  if (ORIGINAL_MESSAGE.test(lines[index])) return 1;
  if (!lines[index].startsWith('On ')) return 0;

  // Mail apps wrap "On <date>, <name> <address> wrote:" over several lines.
  for (let length = 1; length <= ATTRIBUTION_MAX_LINES; length += 1) {
    const header = lines.slice(index, index + length).join(' ');
    if (ATTRIBUTION.test(header) && ATTRIBUTION_TIME.test(header)) return length;
  }
  return 0;
}

/** Cleans the HTML, prefixing the lines inside <blockquote> with ">". */
function markBlockquotes(html) {
  const parts = [];
  let depth = 0;
  let start = 0;

  for (const tag of html.matchAll(/<(\/?)blockquote\b[^>]*>/gi)) {
    const isClosing = tag[1] === '/';
    if (isClosing && depth === 0) return cleanText(html);

    if (depth === 0 || (isClosing && depth === 1)) {
      parts.push({ quoted: depth > 0, text: cleanText(html.slice(start, tag.index)) });
      start = tag.index + tag[0].length;
    }
    depth += isClosing ? -1 : 1;
  }

  if (depth !== 0) return cleanText(html);
  parts.push({ quoted: false, text: cleanText(html.slice(start)) });

  return parts
    .filter((part) => part.text)
    .map((part) => (part.quoted ? part.text.replace(/^/gm, '> ') : part.text))
    .join('\n');
}

function cleanText(value) {
  return String(value || '')
    .replace(/<br\s*\/?>/gi, '\n')
    .replace(/<\/(?:p|div)>/gi, '\n')
    .replace(/<[^>]+>/g, '')
    .replace(/&nbsp;/g, ' ')
    .replace(/&amp;/g, '&')
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&#39;/g, "'")
    .replace(/\s+\n/g, '\n')
    .replace(/\n{3,}/g, '\n\n')
    .trim();
}

module.exports = { extractCustomerText };
