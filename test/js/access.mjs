// The shared pages with the keyboard and a screen reader, and when an answer comes late: lyn-php's cases (test/js/access.js,
// unchanged) over what this port really answers.
//
//   node test/js/access.mjs <answers.json> <folder of the pages> [case]    # {studio: {html, answers}, admin: {html, answers}}
//
// test/shared_pages_test.exs writes the file and runs this.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import dom from './dom.js';
import access from './access.js';

const [answersFile, dir, only] = process.argv.slice(2);
const pages = JSON.parse(fs.readFileSync(answersFile, 'utf8'));
// (the cases know a library by lyn-php's address, and an app with one database)
const one = () => {
  const data = JSON.parse(JSON.stringify({ studio: pages.studio.answers, admin: pages.admin.answers }));
  const [remote] = Object.keys(data.studio).filter(k => k.startsWith('ui/remote?'));
  data.studio['ui/remote?repo=lynjsx/php-components&branch=main'] = data.studio[remote];
  data.studio['db/connections'].connections.length = 1;
  return data;
};

async function start(html, prefix, data, changed = null, options = {}) {
  const page = dom.open(html, {
    ...options,
    fetch: async (url, call) => {
      const action = url.startsWith(prefix) ? url.slice(prefix.length) : url;
      const special = changed && await changed(action, call);
      if (special) return special;
      const key = decodeURIComponent(action).replace('&refresh=0', '');
      if (key in data) return { body: data[key] };
      const near = Object.keys(data).find(k => k.split('?')[0] === key.split('?')[0]);
      return near ? { body: data[near] } : { status: 404, body: { ok: false, error: 'Nothing answers ' + key } };
    },
  });
  await page.idle();
  return page;
}
const file = name => fs.readFileSync(path.join(dir, name), 'utf8').split('__BASE_JSON__').join('"/_lyn/admin"')
  .split('__ADMIN_TITLE__').join('Shop Admin').split('__ADMIN_PREFIX__').join('/_lyn/admin');
const studio = (data = one(), changed, options) => start(pages.studio.html, '/_lyn/studio/api/', data.studio, changed, options);
const admin = (data = one(), changed, options) => start(pages.admin.html, '/_lyn/admin/api/', data.admin, changed, options);
const go = async (page, tab, sub = null) => { page.run(`switchTab(${JSON.stringify(tab)}, ${JSON.stringify(sub)})`); await page.idle(); };
const sent = (page, action) => page.calls.filter(c => c.method !== 'GET' && c.url.endsWith('/api/' + action)).map(c => c.body === undefined ? null : JSON.parse(c.body));

const cases = access.cases({
  one, start, studio, admin, go, sent,
  LOGIN: data => file('admin-login.html').split('__LOGIN_JSON__').join(JSON.stringify(data)),
  FORBIDDEN: file('admin-forbidden.html').split('__REASON__').join('No.'),
  STUDIO_VIEWS: [
    ['overview', 'summary'], ['overview', 'env'], ['overview', 'cache'],
    ['routes', 'pages'], ['routes', 'endpoints'], ['routes', 'rpc'], ['routes', 'services'], ['routes', 'playground'], ['graph', null],
    ['auth', 'impersonation'], ['auth', 'matrix'], ['auth', 'global'], ['auth', 'builtin'],
    ['db', 'tables'], ['db', 'table:notes'], ['db', 'sql'], ['db', 'migrations'], ['db', 'queue'],
    ['activity', 'live'], ['activity', 'schedules'], ['activity', 'mail'],
    ['ui', 'catalog'], ['ui', 'remote'], ['ui', 'crud'], ['ui', 'export'], ['ui', 'install'],
    ['profiler', 'all'], ['diagnostics', null], ['diagnostics', 'files'],
  ],
  adminViews: data => [
    ['overview', null], ...data.admin.schema.groups.map(g => [g.slug, null]),
    ['rbac', 'roles'], ['rbac', 'groups'], ['rbac', 'permissions'], ['rbac', 'inspect'], ...data.admin.docs.sections.map(s => ['docs', s.id]),
  ],
});
let failed = 0, ran = 0;
for (const [name, run] of Object.entries(cases)) {
  if (only && name !== only) continue;
  ran++;
  try { await run(); } catch (e) { failed++; console.log(`${name}: ${process.env.TRACE ? e.stack : e.message}`); }
}
assert.ok(ran);
if (!failed) console.log(`${ran} cases`);
process.exit(failed ? 1 : 0);
