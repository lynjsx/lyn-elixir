#!/usr/bin/env node
// live(), call() with upload progress, and navigation, each on its own: the parts of runtime/dist in the fake browser.
//   node test/js/test_runtime_parts.mjs
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const require = createRequire(import.meta.url);
const dist = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..', 'runtime', 'dist');
const { installBrowser, settle } = require('./fake-browser.js');

let passed = 0;
let failed = 0;
const cleanups = []; // of the test that is running
async function test(name, fn) {
  try { await fn(); passed++; console.log(`  PASS  ${name}`); } catch (err) { failed++; console.error(`  FAIL  ${name}\n        ${err.stack || err.message}`); }
  for (const cleanup of cleanups.splice(0)) await cleanup();
}

// Loads runtime/dist/<name>.js and gives what the core would have got from it
function part(name, api) {
  const before = global.__lyn;
  let made;
  global.__lyn = { extend: (_, factory) => { made = factory(api); } };
  (0, eval)(fs.readFileSync(path.join(dist, `${name}.js`), 'utf8'));
  global.__lyn = before;
  return made;
}

// --- live() ------------------------------------------------------------------------------------------------------------

const elements = [];

// One tab: answers are what the server gives for the next polls, asked is what it was asked
function tab(answers = []) {
  const asked = [];
  const channels = [];
  const sources = [];
  global.document = { hidden: false, addEventListener() {} };
  global.BroadcastChannel = class { constructor() { channels.push(this); this.sent = []; } postMessage(m) { this.sent.push(JSON.parse(JSON.stringify(m))); } };
  global.EventSource = class { constructor(url) { this.url = url; sources.push(this); } close() { this.closed = true; } };
  global.fetch = async (url) => {
    const u = new URL(url, 'http://x');
    asked.push({ since: Number(u.searchParams.get('since')), channels: u.searchParams.get('channels').split(',') });
    const next = answers.shift() || {};
    const body = typeof next === 'function' ? await next() : next;
    return { ok: true, status: 200, headers: { get: () => '' }, json: async () => ({ cursor: 0, events: [], ...body }) };
  };
  const lyn = { callServer: async () => null };
  const live = part('live', { lyn, report() {} });
  const elements = [];
  const el = (connected = true) => { elements.push({ isConnected: connected }); return elements[elements.length - 1]; };
  // Closes the tab: it goes on polling every second or so otherwise, and asks the fetch() of whichever test runs then
  const close = async () => { for (const e of elements) e.isConnected = false; await lyn.live.refresh(); };
  cleanups.push(close);
  const follow = (channel, cursor, state = {}, element = el()) => { live.bind(state, { v: { channel, cursor } }, element); return { state, el: element }; };
  return { lyn, live, asked, sources, follow, el, close, poll: () => lyn.live.refresh(), bc: () => channels[0], hear: (m) => channels[0].onmessage({ data: m }) };
}
const event = (id, channel, payload = id) => ({ id, channel, event: 'change', payload });

await test('live: what another tab heard about its own channels moves nothing here, so no event of ours is lost', async () => {
  const t = tab([{ cursor: 12, events: [event(11, 'b'), event(12, 'a')] }]);
  const a = t.follow('a', 10);
  const b = t.follow('b', 10);
  // The other tab follows only a. Event 11 was about b, and nobody told it
  t.hear({ since: 10, cursor: 12, channels: ['a'], events: [event(12, 'a')] });
  await settle();
  assert.equal(a.state.v, 12);
  await t.poll();
  assert.equal(t.asked[0].since, 10);
  assert.equal(b.state.v, 11);
  // A message as older versions send it says nothing about its channels
  const old = tab();
  old.follow('a', 10);
  old.hear({ cursor: 12, events: [event(12, 'a')] });
  await old.poll();
  assert.equal(old.asked[0].since, 10);
});

await test('live: a tab that follows the same and asked from where we are saves us asking', async () => {
  const t = tab();
  t.follow('a', 10);
  t.hear({ since: 9, cursor: 12, channels: ['a', 'b'], events: [event(12, 'a')] });
  await t.poll();
  assert.equal(t.asked[0].since, 12);
  // But one that started later may have missed what we did
  t.hear({ since: 14, cursor: 15, channels: ['a'], events: [event(15, 'a')] });
  await t.poll();
  assert.equal(t.asked[1].since, 12);
});

await test('live: what is sent to other tabs says for which channels, and since when', async () => {
  const t = tab([{ cursor: 12, events: [event(12, 'a')] }]);
  t.follow('a', 10);
  await t.poll();
  assert.deepEqual(t.bc().sent, [{ since: 10, cursor: 12, etag: '', channels: ['a'], events: [event(12, 'a')] }]);
});

await test('live: a new page next to a kept layout, or one that comes during a request, loses nothing', async () => {
  let answer;
  const t = tab([{}, () => new Promise((r) => { answer = r; })]);
  t.follow('layout', 10);
  t.follow('page', 15); // rendered later: events 11 to 15 may be the layout's
  await t.poll();
  assert.equal(t.asked[0].since, 10);
  const asking = t.poll();
  await settle();
  t.follow('third', 10);
  answer({ cursor: 30, events: [] });
  await asking;
  await t.poll();
  assert.equal(t.asked[2].since, 10);
  assert.deepEqual(t.asked[2].channels, ['layout', 'page', 'third']);
});

await test('live: a page that replaces the last one starts where it was rendered', async () => {
  const t = tab();
  const first = t.follow('a', 10);
  first.el.isConnected = false;
  t.follow('b', 20);
  await t.poll();
  assert.deepEqual(t.asked[0], { since: 20, channels: ['b'] });
});

await test('live: pushed events come over the address the server gave, and a channel that it lacks is asked for', async () => {
  const t = tab([{ cursor: 10, hubUrl: '/_lyn/live?stream=1&channels=a&since=10' }]);
  const a = t.follow('a', 10);
  await t.poll();
  assert.equal(t.sources.length, 1);
  assert.equal(t.sources[0].url, '/_lyn/live?stream=1&channels=a&since=10');
  t.sources[0].onmessage({ data: JSON.stringify(event(11, 'a', 'pushed')) });
  await settle();
  assert.equal(a.state.v, 'pushed');
  await t.poll();
  assert.equal(t.asked.length, 1, 'no polling while events are pushed');

  t.follow('b', 11);
  assert.equal(t.sources[0].closed, true);
  await t.poll();
  assert.deepEqual(t.asked[1], { since: 11, channels: ['a', 'b'] });
});

await test('live: an event that comes while the last one is being fetched is fetched too', async () => {
  const t = tab();
  let calls = 0;
  const done = [];
  const el = t.el();
  t.lyn.callServer = () => { calls++; return new Promise((r) => done.push(r)); };
  const state = {};
  t.live.bind(state, { v: { channel: 'a', cursor: 1, rpc: 'list' } }, el);
  t.hear({ since: 1, cursor: 2, channels: ['a'], events: [event(2, 'a')] });
  await settle(200);
  assert.equal(calls, 1);
  t.hear({ since: 2, cursor: 3, channels: ['a'], events: [event(3, 'a')] });
  t.hear({ since: 3, cursor: 4, channels: ['a'], events: [event(4, 'a')] });
  done[0]('old');
  await settle(200);
  assert.equal(calls, 2);
  done[1]('new');
  await settle();
  assert.equal(state.v, 'new');
});

await test('live: a new page that was rendered before the last pushed event hears of it', async () => {
  const t = tab([{ cursor: 10, hubUrl: '/x' }, { cursor: 11, events: [event(11, 'a')] }]);
  t.follow('a', 10);
  await t.poll();
  t.sources[0].onmessage({ data: JSON.stringify(event(11, 'a')) });
  const late = t.follow('a', 10);
  await settle(60);
  assert.equal(t.asked[1].since, 10);
  assert.equal(late.state.v, 11);
});

await test('live: a tab asks again by itself, and no more once what it showed is gone', async () => {
  const open = tab();
  open.follow('a', 10);
  const closed = tab();
  closed.follow('a', 10);
  await closed.close();
  // (both use the fetch() of the last one; the first wait is 1 s, give or take 15%)
  await settle(1300);
  assert.deepEqual(closed.asked, [{ since: 10, channels: ['a'] }], 'the open tab asked, the closed one did not');
});

// --- call() ------------------------------------------------------------------------------------------------------------

await test('call: an upload goes out as a form, shows its progress, and the last one wins', async () => {
  const sent = [];
  global.XMLHttpRequest = class {
    constructor() { this.upload = {}; this.headers = {}; sent.push(this); }
    open(method, url) { this.method = method; this.url = url; }
    setRequestHeader(k, v) { this.headers[k] = v; }
    getResponseHeader() { return 'application/json'; }
    send(body) { this.body = body; }
    abort() { this.aborted = true; this.onabort(); }
    answer(status, data) { this.status = status; this.responseText = JSON.stringify(data); this.onload(); }
  };
  const php = { strval: String, bool: Boolean };
  const errors = [];
  const call = part('call', { php, report: (e) => errors.push(e.message) });
  const state = {};
  const spec = { vars: { data: 'd', status: 's', error: 'e', loading: 'l', progress: 'p' }, lazy: true, url: () => '/api/photos', method: () => 'POST', headers: () => ({ 'X-A': 1, 'X-B': null }) };
  const bound = call.bind(state, state, {}, [spec], { isConnected: true }, 'Photos');
  bound.start();
  assert.equal(sent.length, 0, 'lazy');

  const file = new File(['bytes'], 'cat.png', { type: 'image/png' });
  const first = state.__call(0, file);
  assert.deepEqual([state.s, state.l, state.p], ['loading', true, 0]);
  const [x] = sent;
  assert.deepEqual([x.method, x.url, x.headers], ['POST', '/api/photos', { 'X-A': '1' }]);
  assert.equal(x.body.get('file').name, 'cat.png');
  x.upload.onprogress({ lengthComputable: true, loaded: 1, total: 3 });
  assert.equal(state.p, 33);
  x.upload.onprogress({ lengthComputable: false, loaded: 2 });
  assert.equal(state.p, 33);

  // A second one before the first is done
  const second = state.__call(0, file);
  assert.equal(x.aborted, true);
  assert.equal(await first, null);
  assert.equal(state.p, 0);
  x.upload.onprogress({ lengthComputable: true, loaded: 3, total: 3 });
  assert.equal(state.p, 0, 'the first one is no longer shown');
  sent[1].answer(200, { path: 'photos/1.png' });
  assert.deepEqual(await second, { path: 'photos/1.png' });
  assert.deepEqual([state.s, state.l, state.p, state.d], ['success', false, 100, { path: 'photos/1.png' }]);

  const third = state.__call(0, file);
  sent[2].answer(413, { error: 'Payload Too Large' });
  await third;
  assert.deepEqual([state.s, state.e, state.l], ['error', 'Payload Too Large', false]);
  assert.deepEqual(errors, ['Payload Too Large']);

  state.__call(0, file);
  bound.stop();
  assert.equal(sent[3].aborted, true);
  delete global.XMLHttpRequest;
});

// The tabs above go on polling, with whatever global.fetch is by then: a late poll was the first request that the tests
// below saw. Without elements on the page they stop
for (const el of elements) el.isConnected = false;

// --- nav ---------------------------------------------------------------------------------------------------------------

function page(title, body, { layout = 'Layout', extra = '' } = {}) {
  return `<!doctype html><html><head><title>${title}</title><meta name="lyn-navigation" content="spa"><meta name="lyn-layouts" content="${layout}">${extra}</head>` +
    `<body><nav id="kept"><a id="to-a" href="/a">A</a><a id="to-b" href="/b">B</a><a id="out" href="https://else.where/">Out</a></nav>` +
    `<lyn-slot data-pe-slot=""><lyn-slot data-pe-slot="${layout}">${body}</lyn-slot></lyn-slot>` +
    '<script data-lyn-runtime src="/_lyn/lyn.js"></script><script data-lyn-runtime src="/_lyn/lyn.js?part=nav"></script></body></html>';
}
const html = (body, status = 200) => ({ status, headers: { 'Content-Type': 'text/html' }, body });

function site(pages, start = '/a') {
  for (const key of Object.keys(require.cache)) if (key.includes(path.join('runtime', 'dist'))) delete require.cache[key];
  delete global.window; delete global.__lyn; delete global.__pe;
  delete global.BroadcastChannel; delete global.EventSource;
  const env = installBrowser(pages, start);
  env.start(path.join(dist, 'lyn.js'));
  return env;
}
const pages = () => ({
  '/a': html(page('Page A', '<h1>A</h1>')),
  '/b': html(page('Page B', '<h1>B</h1>', { extra: '<meta name="description" content="about b">' })),
  '/b?tab=2': html(page('Page B2', '<h1>B2</h1>')),
  '/moved': { status: 302, headers: { Location: '/b' }, body: '' },
  '/file': { status: 200, headers: { 'Content-Type': 'application/pdf' }, body: '%PDF' },
});

await test('nav: a link swaps the page inside its layout, with title, address and the way back', async () => {
  const env = site(pages());
  await settle();
  const kept = env.$('nav[id="kept"]');
  const click = { type: 'click' };
  assert.equal(env.$('a[id="to-b"]').dispatchEvent(click), false, 'the browser is told not to follow it');
  await settle(30);
  assert.equal(env.$('h1').textContent, 'B');
  assert.equal(env.$('nav[id="kept"]'), kept, 'the layout is the same element');
  assert.deepEqual([document.title, location.pathname, env.fullLoads], ['Page B', '/b', []]);
  assert.equal(env.$('meta[name="description"]').getAttribute('content'), 'about b');
  assert.equal(env.$('a[id="to-b"]').getAttribute('aria-current'), 'page');
  assert.equal(env.$('a[id="to-a"]').getAttribute('aria-current'), null);
  assert.equal(env.fetches[0].headers['X-Lyn-Navigate'], '1');

  env.history.back();
  await settle(30);
  assert.deepEqual([env.$('h1').textContent, location.pathname], ['A', '/a']);
});

await test('nav: links elsewhere, with a modifier key or a new tab are the browser\'s', async () => {
  const env = site(pages());
  await settle();
  assert.equal(env.$('a[id="out"]').dispatchEvent({ type: 'click' }), true);
  assert.equal(env.$('a[id="to-b"]').dispatchEvent({ type: 'click', metaKey: true }), true);
  env.$('a[id="to-b"]').setAttribute('target', '_blank');
  assert.equal(env.$('a[id="to-b"]').dispatchEvent({ type: 'click' }), true);
  await settle(20);
  assert.deepEqual([env.fetches.length, location.pathname], [0, '/a']);
});

await test('nav: navigate() with replace and shallow, redirects, and what isn\'t a page', async () => {
  const env = site(pages());
  await settle();
  await global.__lyn.navigate('/b', { replace: true });
  await settle(30);
  assert.deepEqual([location.pathname, env.history.length, env.$('h1').textContent], ['/b', 1, 'B']);

  await global.__lyn.navigate('/b?tab=2', { shallow: true });
  await settle(30);
  assert.deepEqual([location.search, env.$('h1').textContent, env.fetches.length], ['?tab=2', 'B', 1], 'shallow changes only the address');

  await global.__lyn.navigate('/a');
  await settle(30);
  await global.__lyn.navigate('/moved');
  await settle(30);
  assert.deepEqual([location.pathname, env.$('h1').textContent], ['/b', 'B'], 'the address is that of the page that came');

  await global.__lyn.navigate('/file');
  await settle(30);
  assert.deepEqual(env.fullLoads, ['https://app.test/file']);
  assert.deepEqual(env.errors, []);
});

console.log(`\nRuntime parts: ${passed}/${passed + failed} passed`);
process.exit(failed ? 1 : 0);
