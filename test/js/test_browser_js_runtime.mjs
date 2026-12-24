#!/usr/bin/env node
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const require = createRequire(import.meta.url);
const __dirname = path.dirname(fileURLToPath(import.meta.url));
const rootDir = path.resolve(__dirname, '..', '..');
const distDir = path.join(rootDir, 'runtime', 'dist');

const { installBrowser, settle } = require('./fake-browser.js');

const elixirManifest = JSON.parse(fs.readFileSync(path.join(distDir, 'elixir.json'), 'utf8'));

function stdlibBundle(roots) {
  const seen = new Set();
  const stack = [...roots];
  while (stack.length) {
    const k = stack.pop();
    if (seen.has(k)) continue;
    seen.add(k);
    for (const dep of (elixirManifest.needs[k] || [])) stack.push(dep);
  }
  const helpers = Object.keys(elixirManifest.helpers)
    .filter((k) => seen.has(k))
    .sort()
    .map((k) => elixirManifest.helpers[k])
    .join('');
  const fns = Object.keys(elixirManifest.functions)
    .filter((k) => seen.has(k))
    .sort()
    .map((k) => elixirManifest.functions[k])
    .join(',');
  return `__pe.php.extend((${elixirManifest.params})=>{${helpers}return{${fns}}});`;
}

function bootPage(html, extraPages = {}) {
  // Clear cached runtime modules so every test starts with a fresh __lyn runtime
  for (const key of Object.keys(require.cache)) {
    if (key.includes(path.join('runtime', 'dist'))) delete require.cache[key];
  }
  delete global.window;
  delete global.__lyn;
  delete global.__pe;

  const url = 'http://localhost:8080/';
  const pages = { [url]: { status: 200, headers: { 'Content-Type': 'text/html' }, body: html }, ...extraPages };
  const env = installBrowser(pages, url);
  env.start(path.join(distDir, 'lyn.js'));
  return env;
}

let passed = 0;
let failed = 0;

async function test(name, fn) {
  try {
    await fn();
    passed++;
    console.log(`  PASS  ${name}`);
  } catch (err) {
    failed++;
    console.error(`  FAIL  ${name}\n        ${err.stack || err.message}`);
  }
}

console.log('Running Lyn Elixir Browser JS Runtime Tests...');

await test('1. runtime/dist assets, manifest.json & elixir.json are valid', async () => {
  const manifest = JSON.parse(fs.readFileSync(path.join(distDir, 'manifest.json'), 'utf8'));
  assert.ok(manifest.sources && typeof manifest.sources['lyn.js'] === 'string');
  assert.ok(typeof manifest.sources['elixir.js'] === 'string');
  for (const part of ['lyn', 'nav', 'hmr', 'blocks', 'components', 'context', 'live', 'call', 'server']) {
    assert.ok(fs.existsSync(path.join(distDir, `${part}.js`)), `Missing dist/${part}.js`);
  }
  for (const fn of ['string_upcase', 'string_downcase', 'string_trim', 'enum_map', 'enum_filter', 'enum_count', 'map_put', 'ex_get', 'ex_truthy', 'z_index', 'is_allowed']) {
    assert.ok(typeof elixirManifest.functions[fn] === 'string', `Missing elixir.json function ${fn}`);
  }
});

await test('2. hydrates reactive island, updates state/text on click, and runs Elixir stdlib', async () => {
  const html = `<!doctype html><html><head></head><body>
    <div data-pe-id="pe-1" data-pe-comp="Test.Counter">
      <span id="val"><!--pe:t:0-->0<!--/pe:t:0--></span>
      <span id="label"><!--pe:t:1-->ADA<!--/pe:t:1--></span>
      <span id="z"><!--pe:t:2-->500<!--/pe:t:2--></span>
      <button id="inc" data-pe-e="0">+</button>
    </div>
    <script type="application/json" data-pe-state="pe-1">{"component":"Test.Counter","props":{"name":"ada"},"state":{"count":0}}</script>
    <script data-lyn-runtime src="/_lyn/lyn.js"></script>
    <script data-lyn-components>
      ${stdlibBundle(['string_upcase', 'z_index'])}
      window.__lyn.register("Test.Counter", {
        events: [{el: 0, event: "click", fn: (s, p, _e) => { s["count"] = s["count"] + 1; }}],
        texts: {
          0: (s, p) => s["count"],
          1: (s, p) => __pe.php.string_upcase(p["name"]),
          2: (s, p) => __pe.php.z_index("modal")
        }
      });
    </script>
  </body></html>`;

  const env = bootPage(html);
  assert.equal(env.$('span[id="val"]').textContent, '0');
  assert.equal(env.$('span[id="label"]').textContent, 'ADA');
  assert.equal(env.$('span[id="z"]').textContent, '500');

  const inc = env.$('button[id="inc"]');
  inc.dispatchEvent({ type: 'click', target: inc });
  await settle();
  assert.equal(env.$('span[id="val"]').textContent, '1');

  inc.dispatchEvent({ type: 'click', target: inc });
  await settle();
  assert.equal(env.$('span[id="val"]').textContent, '2');
  assert.equal(env.errors.length, 0);
});

await test('3. reactive blocks render keyed lists and H-25 blocks javascript: URLs & event attrs', async () => {
  const blocksJs = fs.readFileSync(path.join(distDir, 'blocks.js'), 'utf8');
  const html = `<!doctype html><html><head></head><body>
    <div data-pe-id="pe-b" data-pe-comp="Test.List">
      <div id="box"><!--pe:b:0--><!--/pe:b:0--></div>
      <button id="add" data-pe-e="0">Add</button>
    </div>
    <script type="application/json" data-pe-state="pe-b">{"component":"Test.List","props":{},"state":{"items":[{"id":1,"href":"javascript:alert(1)","label":"Bad"},{"id":2,"href":"/good","label":"Good"}]}}</script>
    <script data-lyn-runtime src="/_lyn/lyn.js"></script>
    <script data-lyn-components>
      ${blocksJs}
      ${stdlibBundle(['enum_map', 'ex_get', 'ex_list_concat'])}
      window.__lyn.register("Test.List", {
        events: [{el: 0, event: "click", fn: (s, p, _e) => { s["items"] = __pe.php.ex_list_concat(s["items"], [{"id": 3, "href": "/three", "label": "Three"}]); }}],
        blocks: {
          0: (s, p) => __pe.php.enum_map(s["items"], (it) => __pe.h("a", {key: __pe.php.ex_get(it, "id"), href: __pe.php.ex_get(it, "href")}, __pe.php.ex_get(it, "label")))
        }
      });
    </script>
  </body></html>`;

  const env = bootPage(html);
  const add = env.$('button[id="add"]');
  add.dispatchEvent({ type: 'click', target: add });
  await settle();

  const links = env.$$('a');
  assert.equal(links.length, 3);
  assert.notEqual(links[0].getAttribute('href'), 'javascript:alert(1)');
  assert.equal(links[1].getAttribute('href'), '/good');
  assert.equal(links[2].getAttribute('href'), '/three');
});

await test('4. H-26: ex_get and map_put refuse __proto__, constructor, prototype keys', async () => {
  const html = `<!doctype html><html><head></head><body>
    <script data-lyn-runtime src="/_lyn/lyn.js"></script>
    <script data-lyn-components>
      ${stdlibBundle(['ex_get', 'map_put'])}
    </script>
  </body></html>`;

  bootPage(html);
  const obj = { a: 1 };
  assert.equal(global.__pe.php.ex_get(obj, 'a'), 1);
  assert.equal(global.__pe.php.ex_get(obj, '__proto__'), null);
  assert.equal(global.__pe.php.ex_get(obj, 'constructor'), null);
  assert.equal(global.__pe.php.ex_get(obj, 'prototype'), null);

  const out = global.__pe.php.map_put(obj, '__proto__', { polluted: true });
  assert.equal(({}).polluted, undefined);
  assert.equal(out.polluted, undefined);
});

await test('4b. what Elixir refuses to add to or to change raises here too, instead of losing the values', async () => {
  bootPage(`<!doctype html><html><head></head><body><script data-lyn-runtime src="/_lyn/lyn.js"></script><script data-lyn-components>
    ${stdlibBundle(Object.keys(elixirManifest.functions))}</script></body></html>`);
  const f = global.__pe.php;
  const map = { a: 1 };
  for (const [call, said] of [
    [() => f.ex_list_concat(map, [3]), /^\+\+ \(on its left\) needs a list, but got a map\. To add a key to a map use Map\.put/],
    [() => f.ex_list_concat([3], map), /^\+\+ \(on its right\) needs a list, but got a map/],
    [() => f.ex_list_concat('a', 'b'), /got a text\. To join texts write a <> b/],
    [() => f.ex_list_concat(null, [3]), /got nil\.$/],
    [() => f.ex_list_sub(map, [3]), /^-- \(on its left\) needs a list, but got a map/],
    [() => f.map_put([1, 2], 'x', 3), /^Map\.put needs a map, but got a list\. To add to a list write list \+\+ \[value\]/],
    [() => f.map_put(null, 'x', 3), /^Map\.put needs a map, but got nil\.$/],
    [() => f.map_delete([1], 0), /^Map\.delete needs a map/],
    [() => f.map_update([1], 0, 1, (x) => x), /^Map\.update needs a map/],
    [() => f.map_merge(map, [1]), /^Map\.merge needs a map/],
    [() => f.map_take([1], ['a']), /^Map\.take needs a map/],
    [() => f.map_drop(map, 'a'), /^Map\.drop \(for the keys\) needs a list, but got a text/],
    [() => f.map_get(null, 'a'), /^Map\.get needs a map, but got nil/],
    [() => f.map_keys([1]), /^Map\.keys needs a map/],
    [() => f.map_values('a'), /^Map\.values needs a map/],
    [() => f.map_has_key(5, 'a'), /^Map\.has_key\? needs a map, but got a number/],
    [() => f.ex_map_update([1], { a: 2 }), /^%\{map \| key: value\} needs a map, but got a list/],
    [() => f.list_insert_at(map, 0, 1), /^List\.insert_at needs a list, but got a map/],
    [() => f.list_delete_at(true, 0), /^List\.delete_at needs a list, but got true/],
    [() => f.list_replace_at(null, 0, 1), /^List\.replace_at needs a list, but got nil/],
    [() => f.list_first(map), /^List\.first needs a list/],
    [() => f.list_last(map), /^List\.last needs a list/],
    [() => f.list_flatten('a'), /^List\.flatten needs a list/],
  ]) assert.throws(call, (e) => e instanceof TypeError && said.test(e.message), String(call));
  assert.deepEqual(map, { a: 1 });
  // and what Elixir takes goes on working
  assert.deepEqual(f.ex_list_concat([1], [2]), [1, 2]);
  assert.deepEqual(f.ex_list_concat([], { a: 1 }), { a: 1 }); // (as in Elixir)
  assert.deepEqual(f.ex_list_sub([1, 2, 1], [1]), [2, 1]);
  assert.deepEqual(f.map_put({}, 'x', 3), { x: 3 });
  assert.deepEqual(f.map_merge(map, { b: 2 }), { a: 1, b: 2 });
  assert.deepEqual(f.map_drop({ a: 1, b: 2 }, ['a', 'c']), { b: 2 });
  assert.deepEqual(f.map_take({ a: 1, b: 2 }, ['a', 'c']), { a: 1 });
  assert.deepEqual(f.map_delete({ a: 1, b: 2 }, 'a'), { b: 2 });
  assert.deepEqual(f.map_update({ a: 1 }, 'a', 0, (x) => x + 1), { a: 2 });
  assert.deepEqual(f.ex_map_update({ a: 1, b: 2 }, { a: 5 }), { a: 5, b: 2 });
  assert.deepEqual([f.map_get(map, 'b', 7), f.map_keys(map), f.map_values(map), f.map_has_key(map, 'a'), f.map_has_key(map, 'b')], [7, ['a'], [1], true, false]);
});

await test('5. server.js RPC sends POST /_lyn/rpc with X-Lyn-Rpc: 1 and updates state', async () => {
  const serverJs = fs.readFileSync(path.join(distDir, 'server.js'), 'utf8');
  const html = `<!doctype html><html><head><meta name="lyn-rpc" content="/_lyn/rpc"></head><body>
    <div data-pe-id="pe-rpc" data-pe-comp="Test.Rpc">
      <span id="out"><!--pe:t:0-->idle<!--/pe:t:0--></span>
      <button id="go" data-pe-e="0">Go</button>
    </div>
    <script type="application/json" data-pe-state="pe-rpc">{"component":"Test.Rpc","props":{},"state":{"msg":"idle"}}</script>
    <script data-lyn-runtime src="/_lyn/lyn.js"></script>
    <script data-lyn-components>
      ${serverJs}
      window.__lyn.rpcUrl = "/_lyn/rpc";
      window.__lyn.register("Test.Rpc", {
        events: [{el: 0, event: "click", fn: async (s, p, _e) => { s["msg"] = await __lyn.callServer("App.hello", ["Ada"]); }}],
        texts: { 0: (s, p) => s["msg"] }
      });
    </script>
  </body></html>`;

  const env = bootPage(html, {
    '/_lyn/rpc': {
      status: 200,
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ ok: true, result: 'Hello ADA!' })
    }
  });

  const go = env.$('button[id="go"]');
  go.dispatchEvent({ type: 'click', target: go });
  await settle(25);
  assert.equal(env.$('span[id="out"]').textContent, 'Hello ADA!');
  assert.equal(env.fetches.length, 1);
  assert.equal(env.fetches[0].headers['X-Lyn-Rpc'], '1');
});

await test('6. H-25: reactive Page.redirect refuses cross-origin external URLs', async () => {
  const html = `<!doctype html><html><head></head><body>
    <div data-pe-id="pe-red" data-pe-comp="Test.Redir">
      <button id="evil" data-pe-e="0">Evil</button>
    </div>
    <script type="application/json" data-pe-state="pe-red">{"component":"Test.Redir","props":{},"state":{"url":""}}</script>
    <script data-lyn-runtime src="/_lyn/lyn.js"></script>
    <script data-lyn-components>
      window.__lyn.register("Test.Redir", {
        events: [{el: 0, event: "click", fn: (s) => { s["url"] = "https://evil.attacker.test/phish"; }}],
        page: [{kind: "redirect", fn: (s) => s["url"]}]
      });
    </script>
  </body></html>`;

  const env = bootPage(html);
  const evil = env.$('button[id="evil"]');
  evil.dispatchEvent({ type: 'click', target: evil });
  await settle();
  assert.equal(env.fullLoads.length, 0);
});

await test('7. context.js synchronizes shared context state across two sibling islands', async () => {
  const ctxJs = fs.readFileSync(path.join(distDir, 'context.js'), 'utf8');
  const html = `<!doctype html><html><head></head><body>
    <div data-pe-id="pe-c1" data-pe-comp="Test.Sender">
      <button id="toggle" data-pe-e="0">Toggle</button>
    </div>
    <script type="application/json" data-pe-state="pe-c1">{"component":"Test.Sender","props":{},"state":{"theme":"light"}}</script>
    <div data-pe-id="pe-c2" data-pe-comp="Test.Receiver">
      <span id="recv"><!--pe:t:0-->light<!--/pe:t:0--></span>
    </div>
    <script type="application/json" data-pe-state="pe-c2">{"component":"Test.Receiver","props":{},"state":{"theme":"light"}}</script>
    <script data-lyn-runtime src="/_lyn/lyn.js"></script>
    <script data-lyn-components>
      ${ctxJs}
      window.__lyn.register("Test.Sender", {
        context: { theme: "theme" },
        events: [{el: 0, event: "click", fn: (s) => { s["theme"] = "dark"; }}]
      });
      window.__lyn.register("Test.Receiver", {
        context: { theme: "theme" },
        texts: { 0: (s) => s["theme"] }
      });
    </script>
  </body></html>`;

  const env = bootPage(html);
  assert.equal(env.$('span[id="recv"]').textContent, 'light');
  const toggle = env.$('button[id="toggle"]');
  toggle.dispatchEvent({ type: 'click', target: toggle });
  await settle();
  assert.equal(env.$('span[id="recv"]').textContent, 'dark');
});

await test('8. is_allowed() wildcard RBAC check works identically in browser stdlib', async () => {
  const html = `<!doctype html><html><head><meta name="lyn-permissions" content='["tasks.*","reports:read"]'></head><body>
    <script data-lyn-runtime src="/_lyn/lyn.js"></script>
    <script data-lyn-components>
      ${stdlibBundle(['is_allowed'])}
    </script>
  </body></html>`;

  bootPage(html);
  assert.equal(global.__pe.php.is_allowed('tasks.create'), true);
  assert.equal(global.__pe.php.is_allowed('tasks.delete'), true);
  assert.equal(global.__pe.php.is_allowed('reports:read'), true);
  assert.equal(global.__pe.php.is_allowed('billing.refund|tasks.create'), true);
  assert.equal(global.__pe.php.is_allowed('billing.refund'), false);
});

await test('9. Flagship SprintFlow Kanban E2E HTML5 dragstart -> dragover -> drop (cross-column + card-over-card reorder)', async () => {
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'lynx-sfl-dnd-'));
  let html;
  try {
    html = execFileSync(
      'mix',
      [
        'run',
        '--no-compile',
        '-e',
        `System.put_env("KANBAN_DATA_DIR", ${JSON.stringify(tmpDir)}); proj = Lyn.Project.from_dir("examples/kanban"); Lyn.Project.boot(proj); resp = Lyn.Http.App.handle(Lyn.Http.App.new(proj), Lyn.Http.Request.new(method: "GET", path: "/")); IO.write(resp.body)`
      ],
      { cwd: rootDir, encoding: 'utf8' }
    );
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }

  assert.ok(html.includes('Kanban.Ui.Pages.Index'), 'Expected Kanban SSR page');
  assert.ok(html.includes('SprintFlow Core'), 'Expected SprintFlow Core title');
  assert.ok(html.includes('SFL-108'), 'Expected seeded SFL-108 task');
  assert.ok(html.includes('"onDragStart"'), 'Expected camelCase onDragStart in block JS');
  assert.ok(html.includes('"onDragOver"'), 'Expected camelCase onDragOver in block JS');
  assert.ok(html.includes('"onDrop"'), 'Expected camelCase onDrop in block JS');

  const jsonMatches = [...html.matchAll(/<script[^>]*type="application\/json"[^>]*>([\s\S]*?)<\/script>/g)];
  let idxState = null;
  for (const m of jsonMatches) {
    try {
      const parsed = JSON.parse(m[1]);
      if (parsed && parsed.s && parsed.s.board) { idxState = parsed.s; break; }
      if (parsed && parsed.state && parsed.state.board) { idxState = parsed.state; break; }
      if (parsed && parsed.board) { idxState = parsed; break; }
    } catch {}
  }
  assert.ok(idxState && idxState.board, 'Expected Index island board JSON state');
  const boardData = JSON.parse(JSON.stringify(idxState.board));

  const env = bootPage(html, {
    '/_lyn/rpc': (req) => {
      const body = JSON.parse(req.body);
      if (body.fn.endsWith('move_kanban_task')) {
        const [taskId, targetColId, beforeTaskId] = body.args;
        const t = boardData.tasks.find((x) => x.id === taskId);
        const col = boardData.columns.find((c) => c.id === targetColId);
        boardData.tasks = boardData.tasks.filter((x) => x.id !== taskId);
        t.column_id = targetColId;
        if (beforeTaskId > 0) {
          const i = boardData.tasks.findIndex((x) => x.id === beforeTaskId);
          boardData.tasks.splice(i >= 0 ? i : boardData.tasks.length, 0, t);
        } else {
          boardData.tasks.push(t);
        }
        return {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({
            ok: true,
            result: { moved: true, wipExceeded: false, wipLimit: col.wip_limit, columnCount: 1, columnName: col.name }
          })
        };
      }
      if (body.fn.endsWith('load_kanban_board')) {
        return {
          status: 200,
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ ok: true, result: JSON.parse(JSON.stringify(boardData)) })
        };
      }
      return { status: 200, headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ ok: true, result: null }) };
    },
    '/api/projects/metrics?project=SFL': {
      status: 200,
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ openTasks: 12, doneTasks: 4, totalTasks: 16, completionPct: 26, donePoints: 18, totalPoints: 68, unassignedTasks: 4, wipAlerts: 0, overdueTasks: 1 })
    },
    '/_lyn/live': {
      status: 200,
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ cursor: 0, events: [] })
    }
  });

  await settle(20);
  const cols = env.$$('.kanban-col');
  assert.equal(cols.length, 5, 'Expected 5 SprintFlow Kanban columns');
  const backlogCol = cols[0];
  const doneCol = cols[4];
  const backlogCountBefore = backlogCol.querySelectorAll('article.task-card').length;
  const doneCountBefore = doneCol.querySelectorAll('article.task-card').length;

  const card = backlogCol.querySelector('article[draggable="true"]');
  assert.ok(card, 'Expected draggable task card in Backlog');
  const taskId = Number(card.getAttribute('data-task-id'));
  const doneColId = Number(doneCol.getAttribute('data-col-id'));

  const store = {};
  const dataTransfer = {
    effectAllowed: '',
    dropEffect: '',
    setData(type, val) { store[type] = String(val); },
    getData(type) { return store[type] || ''; }
  };

  // 1. Cross-column dragstart -> dragover -> drop
  card.dispatchEvent({ type: 'dragstart', target: card, dataTransfer });
  await settle();
  assert.equal(dataTransfer.effectAllowed, 'move');
  assert.equal(dataTransfer.getData('text/plain'), String(taskId));

  const overEv = { type: 'dragover', target: doneCol, dataTransfer };
  doneCol.dispatchEvent(overEv);
  await settle();
  assert.equal(overEv.defaultPrevented, true, 'Column onDragOver must preventDefault()');

  const dropEv = { type: 'drop', target: doneCol, dataTransfer };
  doneCol.dispatchEvent(dropEv);
  await settle(30);
  assert.equal(dropEv.defaultPrevented, true, 'Column onDrop must preventDefault()');

  const moveRpcs = env.fetches
    .filter((f) => f.url.includes('/_lyn/rpc'))
    .map((f) => JSON.parse(f.body))
    .filter((b) => b.fn.endsWith('move_kanban_task'));
  assert.equal(moveRpcs.length, 1, 'Expected 1 move_kanban_task RPC');
  assert.deepEqual(moveRpcs[0].args, [taskId, doneColId, 0]);

  const colsAfter1 = env.$$('.kanban-col');
  assert.equal(colsAfter1[0].querySelectorAll('article.task-card').length, backlogCountBefore - 1);
  assert.equal(colsAfter1[4].querySelectorAll('article.task-card').length, doneCountBefore + 1);

  // 2. Card-over-card drop (vertical intra-column reorder with beforeTaskId > 0)
  const doneCards = colsAfter1[4].querySelectorAll('article.task-card');
  const firstDoneCard = doneCards[0];
  const firstDoneId = Number(firstDoneCard.getAttribute('data-task-id'));
  const movedCard = doneCards[doneCards.length - 1];
  assert.equal(Number(movedCard.getAttribute('data-task-id')), taskId);

  movedCard.dispatchEvent({ type: 'dragstart', target: movedCard, dataTransfer });
  await settle();
  const cardOverEv = { type: 'dragover', target: firstDoneCard, dataTransfer };
  firstDoneCard.dispatchEvent(cardOverEv);
  await settle();
  assert.equal(cardOverEv.defaultPrevented, true, 'Card onDragOver must preventDefault()');

  const cardDropEv = { type: 'drop', target: firstDoneCard, dataTransfer };
  firstDoneCard.dispatchEvent(cardDropEv);
  await settle(30);

  const moveRpcs2 = env.fetches
    .filter((f) => f.url.includes('/_lyn/rpc'))
    .map((f) => JSON.parse(f.body))
    .filter((b) => b.fn.endsWith('move_kanban_task'));
  assert.equal(moveRpcs2.length, 2, 'Expected 2nd move_kanban_task RPC for vertical card reorder');
  assert.deepEqual(moveRpcs2[1].args, [taskId, doneColId, firstDoneId]);
  assert.equal(env.errors.length, 0, `Unexpected runtime errors: ${env.errors.map((e) => e.message).join('; ')}`);
});

console.log(`\nBrowser JS Runtime Results: ${passed}/${passed + failed} passed`);
process.exit(failed > 0 ? 1 : 0);
