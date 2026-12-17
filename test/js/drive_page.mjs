// drive_page.mjs <page.html> <step>...: opens a page that Lyn rendered in the fake browser and works on it.
// Steps: "click SELECTOR N" (the Nth, from 0), "type SELECTOR N TEXT", "text SELECTOR". Prints JSON: the texts, and errors.
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const require = createRequire(import.meta.url);
const here = path.dirname(fileURLToPath(import.meta.url));
const { installBrowser, settle } = require('./fake-browser.js');

const url = 'http://localhost:8080/';
const body = fs.readFileSync(process.argv[2], 'utf8');
const env = installBrowser({ [url]: { status: 200, headers: { 'Content-Type': 'text/html' }, body } }, url);
env.start(path.join(here, '../../runtime/dist/lyn.js'));
await settle();

const texts = [];
for (const step of process.argv.slice(3)) {
  const [what, selector, n = '0', value = ''] = step.split(' ');
  if (what === 'text') { texts.push(env.$$(selector).map((el) => el.textContent.trim())); continue; }
  const el = env.$$(selector)[Number(n)];
  if (what === 'type') el.value = value;
  el.dispatchEvent({ type: what === 'click' ? 'click' : 'input', target: el });
  await settle();
}
console.log(JSON.stringify({ texts, errors: env.errors.map(String) }));
process.exit(0);
