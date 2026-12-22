// drive_live.mjs <http://host:port> <path> <step>...: opens a page of a running Lyn app in the fake browser and works on
// it. What the page fetches (server functions) goes to the app. Steps: "click SELECTOR N" (the Nth, from 0),
// "type SELECTOR N TEXT", "check SELECTOR N", "submit SELECTOR N", "scroll SELECTOR N TOP", "text SELECTOR".
// Prints JSON: the texts, and errors.
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const require = createRequire(import.meta.url);
const here = path.dirname(fileURLToPath(import.meta.url));
const { installBrowser } = require('./fake-browser.js');
const [base, start, ...steps] = process.argv.slice(2);
const http = globalThis.fetch;

const first = await http(base + start);
const page = { status: first.status, headers: { 'Content-Type': 'text/html' }, body: await first.text() };
const env = installBrowser({ [start]: page }, start);
let waiting = 0;
globalThis.fetch = async (url, options = {}) => {
  waiting++;
  try {
    const to = new URL(url, base);
    const answer = await http(base + to.pathname + to.search, { method: options.method, headers: options.headers, body: options.body });
    const text = await answer.text();
    return { ok: answer.ok, status: answer.status, url: to.href, headers: answer.headers, text: async () => text, json: async () => JSON.parse(text) };
  } finally { waiting--; }
};
env.start(path.join(here, '../../runtime/dist/lyn.js'));

const settle = async () => {
  for (let quiet = 0; quiet < 3; quiet = waiting ? 0 : quiet + 1) await new Promise(r => setTimeout(r, 10));
};
await settle();

const texts = [];
for (const step of steps) {
  const [what, selector, n = '0', ...rest] = step.split(' ');
  const value = rest.join(' ');
  if (what === 'text') { texts.push(env.$$(selector).map(el => el.textContent.replace(/\s+/g, ' ').trim())); continue; }
  const el = env.$$(selector)[Number(n)];
  if (!el) { console.log(JSON.stringify({ texts, errors: [`no ${selector} ${n}`] })); process.exit(0); }
  if (what === 'type') el.value = value;
  if (what === 'check') el.checked = !el.checked;
  if (what === 'scroll') el.scrollTop = Number(value);
  el.dispatchEvent({ type: { type: 'input', check: 'change' }[what] || what, target: el });
  await settle();
}
console.log(JSON.stringify({ texts, errors: env.errors.map(e => String(e?.message || e?.error || e)) }));
process.exit(0);
