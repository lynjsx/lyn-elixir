// Opens the pages of Studio and the Admin Console as a running app serves them, and uses them as a person does: every
// view shows something and no error, and what is clicked is done by the app.
//
//   node test/js/pages.mjs <http://127.0.0.1:port>
//
// test/shared_pages_test.exs serves the app (Lyn.Test.FullApp) and runs this. dom.js is lyn-php's (tests/js/dom.js), as
// it is.
import assert from 'node:assert/strict';
import dom from './dom.js';

const base = process.argv[2];
const cookies = new Map();

// As the browser asks: with its cookies, and saying which page it is
async function ask(url, { method = 'GET', headers = {}, body } = {}) {
  const res = await fetch(new URL(url, base), {
    method, body, redirect: 'manual',
    headers: { 'Sec-Fetch-Site': 'same-origin', ...(method === 'GET' ? {} : { Origin: base }), ...headers, Cookie: [...cookies].map(([k, v]) => `${k}=${v}`).join('; ') },
  });
  for (const line of res.headers.getSetCookie()) {
    const [name, value] = line.split(';')[0].split('=');
    if (/max-age=0/i.test(line)) cookies.delete(name); else cookies.set(name, value);
  }
  return { status: res.status, body: await res.text() };
}

const failures = [];
async function open(path, options = {}) {
  const { status, body } = await ask(path);
  assert.equal(status, 200, path);
  const page = dom.open(body, {
    ...options,
    fetch: async (url, call) => {
      const answer = await ask(url, call);
      if (answer.status >= 500) failures.push(`${call.method} ${url}: ${answer.status} ${answer.body}`);
      return answer;
    },
  });
  await page.idle();
  return page;
}

let views = 0;
async function view(page, main, tab, sub, says = '') {
  page.run(`switchTab(${JSON.stringify(tab)}, ${JSON.stringify(sub ?? null)})`);
  await page.idle();
  const name = sub ? `${tab}/${sub}` : tab;
  const text = page.text(main);
  assert.ok(text.length > 20, `${name} is empty: ${text}`);
  assert.ok(!page.find(`${main} [role="alert"]`) || tab === 'graph', `${name} shows an error: ${text.slice(0, 300)}`);
  const odd = text.match(/.{0,80}(\{\{|undefined|\[object Object\]|NaN).{0,40}/);
  assert.ok(!odd, `${name}: ${odd?.[0]}`);
  // What is in the database and the code is text here, never markup
  assert.ok(!page.find(`${main} script`), `${name} took a text for markup`);
  assert.ok(text.includes(says), `${name} shows "${says}": ${text.slice(0, 600)}`);
  views++;
}

const main = '#studio-main';
async function click(page, label, within = '#studio-main', says = '') {
  await page.click(page.button(label, within));
  assert.ok(!page.find(`${within} [role="alert"]`), `${label}: ${page.text(within).slice(0, 400)}`);
  assert.ok(page.text(within).includes(says), `${label} says "${says}": ${page.text(within).slice(0, 600)}`);
}

// ---------------------------------------------------------------------------------------------------------------- Studio
{
  const page = await open('/_lyn/studio');
  for (const [tab, sub, says] of [
    ['overview', 'summary', 'Elixir Version'], ['overview', 'env', 'CONTRACT_TOKEN'], ['overview', 'cache', 'cards.kept'],
    ['routes', 'pages', '/staff/{id}'], ['routes', 'endpoints', '/api/notes/{id}'], ['routes', 'rpc', 'add_note'], ['routes', 'services', 'billing'],
    ['routes', 'playground', 'Invoke'], ['graph', null, 'BuyButton'],
    ['auth', 'impersonation', 'bob@example.com'], ['auth', 'matrix', '/staff/{id}'], ['auth', 'global', 'Contract.Mw'], ['auth', 'builtin', 'Cors'],
    ['db', 'tables', 'notes'], ['db', 'table:notes', '</script>'], ['db', 'sql', 'SQL'], ['db', 'migrations', 'create_notes_table'], ['db', 'queue', 'No paper'],
    ['activity', 'live', 'orders:{id}'], ['activity', 'schedules', 'every night'], ['activity', 'mail', 'Hi </script>'],
    ['ui', 'catalog', 'DataTable'], ['ui', 'remote', 'StatusBadge'], ['ui', 'crud', 'notes'], ['ui', 'export', 'ui/components/shop.lynx'], ['ui', 'install', 'lyn-ui/v1'],
    ['profiler', 'all', '/api/boom'], ['profiler', 'errors', '/api/boom'], ['profiler', 'sql', ''], ['profiler', 'rpc', ''], ['diagnostics', null, 'ui/lib/broken.lynx'],
    ['diagnostics', 'files', 'ui/api/notes.lynx'],
  ]) await view(page, main, tab, sub, says);
  assert.equal(page.all('.top-nav').filter(b => page.visible(b)).length, 9, 'every tab is there');

  // A component of the graph, with its place in the code
  await view(page, main, 'graph', null);
  assert.ok(page.all('.lg-item').length >= 5);
  page.all('.lg-item').find(b => b.textContent.includes('BuyButton')).click();
  assert.match(page.text('.lg-info'), /ui\/components\/shop\.lynx:\d+/);

  // A server function, called from the playground
  await view(page, main, 'routes', 'playground');
  await page.type('#rpc-fn', 'Contract.Ui.Api.greet');
  await page.type('#rpc-args', '["Ada", "secret"]');
  await click(page, 'Invoke', main, 'Hello Ada 6');

  // .env: hidden until it is asked for
  await view(page, main, 'overview', 'env');
  assert.ok(!page.text(main).includes('abcdef123456'));
  await page.click(page.all(`${main} button`).find(b => page.visible(b) && b.closest('tr')?.textContent.includes('CONTRACT_TOKEN')));
  assert.ok(page.text(main).includes('abcdef123456'), 'the value is shown');

  // The cache
  await view(page, main, 'overview', 'cache');
  await click(page, 'Forget');
  assert.ok(!page.find(`${main} table`)?.textContent.includes('cards.kept'), 'what was forgotten is gone');
  await click(page, 'Flush');

  // The database: a query, a statement that needs the box to be ticked, a page of rows
  await view(page, main, 'db', 'sql');
  await page.type(page.find(`${main} textarea`), 'SELECT title FROM notes WHERE id = 1');
  await click(page, 'Execute', main, 'First');
  await page.type(page.find(`${main} textarea`), "UPDATE notes SET title = 'Changed' WHERE id = 1");
  await page.click(page.button('Execute', main));
  assert.match(page.text(main), /Not run, because/, 'a statement that writes is refused');
  page.find(`${main} input[type="checkbox"]`).checked = true;
  await click(page, 'Execute', main);
  await view(page, main, 'db', 'table:notes', 'Changed');

  // Migrations and the queue
  await view(page, main, 'db', 'migrations');
  await click(page, 'Run Migrations');
  await view(page, main, 'db', 'queue', 'No paper');
  await click(page, 'Retry', main, '1 failed job again');
  await click(page, 'Work Ready Jobs');
  await view(page, main, 'db', 'queue', 'No paper');
  await click(page, 'Flush Failed');
  assert.deepEqual(JSON.parse((await ask('/_lyn/studio/api/queue')).body).failed, []);

  // Events, tasks and mail
  await view(page, main, 'activity', 'live');
  await page.type('#live-channel', 'orders:7');
  await page.type('#live-payload', '{"title": "<b>7</b>"}');
  await page.click(page.all(`${main} button`).find(b => /^Send/.test(b.textContent.trim())));
  await view(page, main, 'activity', 'live', '<b>7</b>');
  await view(page, main, 'activity', 'schedules');
  await page.click(page.all(`${main} tr`).find(r => r.textContent.includes('print')).querySelector('button'));
  assert.ok(page.text(main).includes('No ink'), page.text(main).slice(0, 600));
  await view(page, main, 'activity', 'mail');
  await page.click(page.all(`${main} [data-id]`)[0]);
  assert.ok(page.text(main).includes('Paid'), page.text(main).slice(0, 600));
  // Another connection
  await view(page, main, 'db', 'tables');
  page.run('chooseConnection(1)');
  await page.idle();
  assert.ok(!page.text(main).includes('notes'), page.text(main).slice(0, 600));
  page.run('chooseConnection(0)');
  await page.idle();

  // Being somebody else, and oneself again
  await view(page, main, 'auth', 'impersonation');
  await page.click(page.all(`${main} [data-id]`).find(b => b.textContent.trim() === 'Impersonate' && b.closest('tr').textContent.includes('bob@')));
  assert.ok(!page.find(`${main} [role="alert"]`), page.text(main));
  const now = await ask('/_lyn/studio/api/impersonation');
  assert.equal(JSON.parse(now.body).currentUser.name, 'Bob');
  await click(page, 'Stop Impersonating / Sign Out');
  assert.equal(JSON.parse((await ask('/_lyn/studio/api/impersonation')).body).currentUser, null);

  // The kit: a component of Lyn's, one of the repository, a CRUD page, a bundle there and back
  await view(page, main, 'ui', 'catalog');
  await click(page, '+ Add to Project', main, 'ui/components/data_table.lynx');
  await view(page, main, 'ui', 'remote', 'StatusBadge');
  await click(page, '+ Install', main, 'ui/components/status_badge.lynx');
  await view(page, main, 'ui', 'crud');
  await page.type('#crud-model', 'Note');
  await click(page, 'Generate CRUD Page', main, 'ui/pages/notes.lynx');
  await view(page, main, 'ui', 'export');
  page.find('#exp-file').value = 'ui/components/shop.lynx';
  await click(page, 'Export JSON', main, 'lyn-ui/v1');
  await view(page, main, 'ui', 'install');
  await page.type('#inst-json', JSON.stringify({ schema: 'lyn-ui/v1', name: 'MyCard', source: 'def MyCard() do\n  <p>Mine</p>\nend\n' }));
  await click(page, 'Install Component', main, 'ui/components/my_card.lynx');

  // One request, with what it asked the database; and none any more
  await view(page, main, 'profiler', 'all');
  await page.click(page.all(`${main} [data-id]`).find(b => b.textContent.trim() === 'Inspect'));
  assert.ok(page.text(main).length > 200 && !page.text(main).includes('undefined'), page.text(main).slice(0, 300));
  await view(page, main, 'profiler', 'all');
  await click(page, 'Clear', main);
  page.close();
}

// ---------------------------------------------------------------------------------------------------- The Admin Console
{
  const main = '#admin-main';
  // Somebody who isn't signed in gets the sign-in page, with the administrators to pick from
  const login = await open('/_lyn/admin');
  assert.equal(login.all('.dev-acc').length, 1, 'only administrators');
  await login.type(login.find('input[type="password"]'), 'wrong');
  await login.type(login.all('input').find(i => /email|username|identity/.test(i.id + i.getAttribute('name'))), 'ada@example.com');
  await login.click(login.all('#admin-login-form button').find(b => b.type === 'submit'));
  assert.match(login.text('#login-error'), /Invalid email/);
  await login.click('.dev-acc');
  assert.equal(login.window.location.href, '/_lyn/admin');
  login.close();

  const page = await open('/_lyn/admin');
  const schema = JSON.parse((await ask('/_lyn/admin/api/schema', { headers: { 'X-Lyn-Admin': '1' } })).body);
  const docs = JSON.parse((await ask('/_lyn/admin/api/docs', { headers: { 'X-Lyn-Admin': '1' } })).body);
  await view(page, main, 'overview', null, 'Contract Shop');
  for (const group of schema.groups) await view(page, main, group.slug, null, 'Sweep');
  for (const [sub, says] of [['roles', 'Role'], ['groups', 'Group'], ['permissions', 'cards.see'], ['inspect', 'Ada']]) await view(page, main, 'rbac', sub, says);
  for (const section of docs.sections) await view(page, main, 'docs', section.id);

  // A role, a group with it, and what an account may do then
  await view(page, main, 'rbac', 'roles');
  await page.type('#new-role-name', 'Desk 🍵');
  await click(page, 'Create Role', main, 'Desk 🍵');
  await view(page, main, 'rbac', 'groups');
  await page.type('#new-grp-name', 'Mornings');
  await click(page, 'Create User Group', main, 'Mornings');
  await view(page, main, 'rbac', 'permissions');
  await page.type('#new-perm-key', 'notes.clean');
  await click(page, 'Save Permission Object', main, 'notes.clean');
  await view(page, main, 'rbac', 'inspect');
  await click(page, 'Inspect Effective Permissions', main);
  await view(page, main, 'rbac', 'roles');
  await click(page, 'Delete Role', main);
  await click(page, 'Confirm Delete', main);
  assert.equal(JSON.parse((await ask('/_lyn/admin/api/rbac', { headers: { 'X-Lyn-Admin': '1' } })).body).roles.length, 0);

  // The panels: one that loads by itself, a form with a mistake and without
  await view(page, main, schema.groups[0].slug);
  assert.ok(page.text(main).includes('Counts'));
  const rename = () => page.all(`${main} form`).find(f => f.querySelector('[name="title"]'));
  const send = async (id, title) => {
    const form = rename();
    await page.type(form.querySelector('[name="id"]'), id);
    await page.type(form.querySelector('[name="title"]'), title);
    page.submit(form);
    await page.idle();
    return page.text(rename().closest('.card'));
  };
  assert.match(await send('2', 'x'), /at least 3/i, 'the mistake is shown');
  const done = await send('2', 'A better title');
  assert.ok(done.includes('A better title'), done);

  // Signed out is signed out
  await page.click('#btn-logout');
  assert.equal((await ask('/_lyn/admin/api/schema', { headers: { 'X-Lyn-Admin': '1' } })).status, 401);
  page.close();
}

assert.deepEqual(failures, [], 'an answer was an error of the server');
console.log(`${views} views opened, no errors`);
