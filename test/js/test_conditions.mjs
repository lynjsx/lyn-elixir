#!/usr/bin/env node
// Every page of test/fixtures/conditions.exs, clicked through: for each n the browser has to show what the server
// renders for that n. For a guest and for an admin, from n = 0 up and down again, and from n = 3 down.
//   node test/js/test_conditions.mjs [name ...]      (or PAGES=file.json for pages that are already rendered)
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const require = createRequire(import.meta.url);
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
const dist = path.join(root, 'runtime', 'dist');
const { installBrowser, settle } = require('./fake-browser.js');
const SECRET = 'S3CRET';

let file = process.env.PAGES;
if (!file) {
  file = path.join(os.tmpdir(), `lyn-conditions-${process.pid}.json`);
  execFileSync('mix', ['run', 'test/fixtures/render_conditions.exs', file, ...process.argv.slice(2)], { cwd: root, stdio: 'inherit' });
}
const pages = JSON.parse(fs.readFileSync(file, 'utf8'));
if (!process.env.PAGES) fs.rmSync(file);

function open(html) {
  for (const key of Object.keys(require.cache)) if (key.includes(path.join('runtime', 'dist'))) delete require.cache[key];
  delete global.window; delete global.__lyn; delete global.__pe;
  const url = 'http://localhost:8080/';
  const json = { 'Content-Type': 'application/json' };
  const env = installBrowser({
    [url]: { status: 200, headers: { 'Content-Type': 'text/html' }, body: html },
    // The server functions of the fixtures
    '/_lyn/rpc': (req) => {
      const { fn, args } = JSON.parse(req.body);
      if (!fn.endsWith('.save')) return { status: 200, headers: json, body: '{"ok":true,"result":true}' };
      if (args[0] === 'bad') return { status: 400, headers: json, body: '{"ok":false,"error":"no bad"}' };
      return { status: 200, headers: json, body: JSON.stringify({ ok: true, result: `saved ${args[0]}` }) };
    }
  }, url);
  env.start(path.join(dist, 'lyn.js'));
  return env;
}

// What a visitor sees: text, the attributes that were given a value, the head
const NOISE = /^(data-pe-|style$)/;
function look(node) {
  if (node.nodeType === 3) return node.nodeValue;
  if (node.nodeType !== 1 || node.tagName === 'SCRIPT') return '';
  if ((node.getAttribute('style') || '') === 'display:contents') return node.childNodes.map(look).join('');
  const attrs = node.attributes.filter((a) => !NOISE.test(a.name) && a.name !== 'id' && a.name !== 'value').map((a) => ` ${a.name}=${a.value}`).sort().join('');
  const value = node.tagName === 'INPUT' ? ` value=${node.value}` : '';
  return `<${node.tagName.toLowerCase()}${attrs}${value}>${node.childNodes.map(look).join('')}</>`;
}
const shown = () => {
  const metas = global.document.head.children.filter((m) => m.tagName === 'META' && m.getAttribute('name') === 'description').map((m) => m.getAttribute('content'));
  return `${global.document.title} | ${metas} | ${look(global.document.querySelector('article')).replace(/\s+/g, ' ')}`;
};
const served = (html) => { open(html.replace(/<script data-lyn-components>[\s\S]*?<\/script>/, '')); return shown(); };

let bad = 0;
let checks = 0;
const problem = (page, who, what) => { bad++; console.error(`FAIL ${page.name} (${who}): ${what}`); };

for (const page of pages) {
  for (const who of ['guest', 'admin']) {
    const want = page[who].map(served);
    const compare = (n, how, env) => {
      checks++;
      const got = shown();
      if (got !== want[n]) problem(page, who, `${how}, n = ${n}\n     shows ${got}\n    should ${want[n]}`);
      if (env.errors.length) problem(page, who, `${how}, n = ${n}: ${env.errors.map((e) => e.message || e).join('; ')}`);
      env.errors.length = 0;
      return got === want[n];
    };
    for (const [from, steps] of [[0, '+++---'], [3, '---+']]) {
      const env = open(page[who][from]);
      await settle();
      let n = from;
      let ok = compare(n, `loaded at ${from}`, env);
      for (const step of steps) {
        if (!ok) break;
        const button = env.$(step === '+' ? 'button[id="inc"]' : 'button[id="dec"]');
        if (!button) break; // (a page that shows nothing has no buttons either)
        button.dispatchEvent({ type: 'click' });
        await settle();
        n += step === '+' ? 1 : -1;
        ok = compare(n, `from ${from}, after ${step}`, env);
      }
    }
    // A handler: what it shows on a click
    const env = open(page[who][1]);
    await settle();
    const x = env.$('button[id="x"]');
    if (page.click && !x) problem(page, who, 'no button to click');
    if (x) {
      checks++;
      x.dispatchEvent({ type: 'click' });
      await settle(12);
      if (page.click && x.textContent !== page.click && env.$('button[id="x"]').textContent !== page.click) problem(page, who, `the click shows "${env.$('button[id="x"]').textContent}", not "${page.click}"`);
      const sees = shown().includes(SECRET);
      if (sees !== (who === 'admin') && page.group === 'guarded') problem(page, who, `after the click the page shows ${shown()}`);
      if (env.errors.length) problem(page, who, `the click: ${env.errors.map((e) => e.message || e).join('; ')}`);
    }
  }
}

console.log(`Conditions: ${pages.length} pages, ${checks} checks, ${bad} failed`);
process.exit(bad ? 1 : 0);
