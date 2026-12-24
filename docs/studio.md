# Lyn Studio

Studio is a page about your app, for you while you build it. `lynx serve` puts it at `/_lyn/studio`.

| Tab | Shows |
| --- | --- |
| Overview | How many files, components, pages, endpoints, server functions and tables there are, the last compile, the keys of the cache (forget one, or flush all), and the values from `.env` with the middle of secrets hidden |
| Routes & RPC | Pages, endpoints and server functions with their arguments and guards, the services this app knows, and a playground to call a server function |
| Components | The component graph: which component renders which, with what props, and who reads or writes each context |
| Auth & Middleware | Which routes are guarded and which are open, the middleware every request goes through, and those that come with Lyn. Sign in as another user |
| Database | Tables with their columns and rows, a box for SQL, migrations to run and undo, and the job queue |
| Activity | Live channels and their events, scheduled tasks, and the mails that were sent: [below](#activity-what-the-app-does-when-nobody-looks) |
| UI Kit | Ready-made components to look at and install, components of others, a generator for a page over a table, and bundles to export and install |
| Profiler | The last 80 requests: how long they took, their queries, what was sent and answered, and errors |
| Diagnostics | Files that don't compile, and what is wrong in `lyn.json` |

It is the same page in every Lyn port. Only its texts and examples are Elixir's here.

For your app's own administration, which works in production too, see the [admin console](admin.md).

## Things to do with it

**Find a slow page.** Open the page, then the Profiler. Each request lists its queries with their time. Many queries that look alike mean that a list runs one for each row: [load relations together](database.md#relations).

**See the app as someone else.** In Auth & Middleware, pick an account from your users table. You are signed in as that user until you stop. To choose who is listed:

```elixir
Lyn.Auth.configure(impersonatable_accounts: fn limit -> MyApp.Accounts.sample(limit) end)
```

**Check the guards.** The same tab lists every page, endpoint and server function. Those without `@auth` or `@permission` are open to everyone, and that includes functions you only wrote for one button.

**Try SQL.** The box runs one `SELECT`, `WITH`, `PRAGMA` that reads, `EXPLAIN` or `VALUES`, and shows up to 200 rows as a table, one column per field (`NULL` marked, JSON values shown inline); **JSON** shows the raw response. SQLite itself refuses to write then. **Allow write queries** switches that off for one statement.

**Look into another database.** An app with [several connections](database.md#connect) has a select above the sidebar. Tables, rows, SQL and migrations are then those of the one you choose; its rows aren't counted, and the jobs are always those of the queue's own connection. Migrations run there only when all of them are `.sql` files: one in Elixir calls `Lyn.Db` itself, which is the default connection. A connection that is closed or can't be read says so. The default one never stands in for it.

**Empty the queue by hand.** Database, Queue & Jobs shows waiting and failed jobs, runs those that are due, and puts failed ones back, one or all.

**Make a page for a table.** UI Kit, CRUD Generator writes a page to search, add, edit and delete the rows of a table, as [`lynx make:crud`](cli.md#make) does. A table that is there is used as it is; for a new one it writes a migration too. A page over the table with the accounts is for admins, whatever you choose.

## Components of others

**Online Explorer** in the UI Kit reads a repository on GitHub that has a `registry.json`, such as `lynjsx/elixir-components`: search it, read about a component, see its source, try its demo and install it.

- What you look at is what you install: the branch is looked up once, and everything is read at that commit.
- Each install is written down in `lyn-ui.lock.json` next to `lyn.json`, with the commit and the hashes of the file. Commit it with your code. Installing again at a commit that is in there must give the same file, or nothing is written.
- A component that needs others of its repository says which ones are missing. A file that is there stays, unless you ask to replace it.
- **A demo runs code from that repository on your computer.** For another repository than Lyn's own, Studio asks first. [What holds it back](#live-demos-of-components-from-github) depends on your system.
- `lynjsx/elixir-components` has no components yet. The tab says so, and works with any other repository that has a `registry.json`.
- Without a connection, or when GitHub's limit for anonymous requests is reached (60 an hour), the tab says so. The rest of Studio works.

### Live demos of components from GitHub

A demo doesn't run in the dev server. An Erlang of its own compiles and renders it:

- only code that computes or builds a page. What it may call is a list, and everything else is refused before any of it runs: files, programs, connections, native code, processes, messages, and calls whose module or function is made up while the code runs. So is code that would run while it is compiled, such as macros and `use`
- without the variables of your environment and `.env`, in a new folder that is removed afterwards
- for 10 seconds, with 5 MB of page and 512 MB of memory at most
- in the system's own sandbox. The browser shows the page in a sandboxed frame

| System | What its sandbox holds back |
| --- | --- |
| macOS | `sandbox-exec`: no network, no other program, nothing written, and no file read but Erlang's, Elixir's, Lyn's, the system's libraries and the demo's own |
| Linux 5.13 or newer, on x86-64 or ARM64 | Landlock and a filter of system calls: the same. `priv/lyn_sqlite_port` sets them up, the C program that `mix compile` also builds for the database |
| An older Linux, one without Landlock (some containers), another processor | It has no sandbox: **no demo runs**, and Studio says why. Source, docs and installing work |
| Windows, or no C compiler when Lyn was compiled on Linux | The same: no demo runs |

That is no container and no other user. The program can read the files on its list and sees how many processors there are, and on Linux it can see the names and sizes of files that it can't open. Only try what you would also install.

## Activity: what the app does when nobody looks

- **Live Hub** lists the channels that `Lyn.Live.channel` names (`orders:{id}` stands for many) and those that somebody follows, and the newest 50 events with their payload. **Send** publishes one as `Lyn.Live.publish` does, and says so when no rule allows its channel.
- **Schedules** lists each task with its times (UTC), what is wrong with an expression that can't be read, when it is due next, and how its last run went, whether `lynx schedule:work`, `lynx schedule:run` or this page ran it. **Run now** runs one, due or not, in an Erlang of its own that starts the app with its `bootstrap`: nobody is signed in there, and a task that stops its program or takes all memory leaves the server alone. A task that still runs isn't started twice. After 30 seconds Studio stops waiting and the task goes on; its result is in the list later. What it prints is in the server's log.
- **Sent Mail** lists the mails that were sent, that failed, and those that went nowhere because no mail server is set up, with their headers, text and HTML. In the picture of a mail no script runs, no link works and nothing is loaded from the web.

### What is kept for these pages

The last 50 mails (8 MB, 24 hours, 256 KiB of each text) and the last run of each task, in `.lyn-cache/studio`, which only you can read. Mails hold sign-in links and people's addresses, so nothing is kept

- in production
- in tests, and by `Mailer.fake()`
- by a program that is neither the dev server nor `lynx queue:work`, `schedule:work` or `schedule:run`
- when nobody has opened Studio for 24 hours, or on another computer than the one the server was started on. In containers, a server and a worker need the same host name

## The component graph

The Components tab draws every component of the app as a box: pages (with their route), layouts and components, in
columns from the pages to what they render.

- **Renders**: an arrow goes from a component to each component it uses, labelled with the props it passes
  (`title, count, children`). Tags inside `{...}`, a `for` or an attribute count too. A layout's dashed arrow points to
  the pages it wraps.
- **Contexts**: shared browser state (`cart = context("cart", [])`) and request values on the server
  (`Context.get("viewer")`) are round boxes. An orange arrow comes from each component that writes one, and a dotted
  one goes to each component that only reads it. A component writes a `context()` when its code binds the variable
  again, as a handler does: `onClick={fn -> cart = cart ++ [sku] end}`. On the server, `Context.set`, `Context.define`
  and `Context.forget` write and `Context.get`, `Context.has?` and `Context.use_context` read, with the key written as a
  string, in components, server functions and the bootstrap file. Since `Context.define("cart", ...)` and
  `Context.set("cart", ...)` also give `context("cart", ...)` its first value, they are among its writers too.
- Click a box for its details: its props with their types (`amount :: integer`) and defaults (`tone \\ "gray"`), what
  it renders and with which props, who renders it and a prop without a default they leave out, the layouts around it,
  and its contexts. Clicking a context lists who writes and who reads it.
- The list on the left filters by name, route or file; scroll to zoom and drag to move. Components that nothing
  renders, and files that couldn't be read, are listed when nothing is selected.

The graph is read from the files as the compiler reads them, without compiling them, so a file that doesn't compile
is listed under its problem and the rest is still drawn. Tags are found as the app finds them: in the same file, by
full name, or by a name only one component has. A tag that no file defines has no arrow.

`GET /_lyn/studio/api/graph` answers the same data as JSON, and `Lyn.Project.graph(project)` returns it as a map. Every
Lyn port answers it in this shape and draws it with the same view:

```text
{components: [{id, name, file, line, kind, route, layouts,
               props: [{name, type, required, default}],
               renders: [{component, tag, props, line}],
               contexts: [{id, key, kind, access, variable}]}],
 contexts: [{id, key, kind, default, readers, writers}],
 problems: [{file, line, message}]}
```

A component's `id` is its full name (`App.Ui.Pages.Index`), `kind` is `page`, `layout` or `component`, and the
`NotFound` page is a page without a route. A context's `id` is `client:<key>` for `context()` and `server:<key>` for
`Context`; the bootstrap file is named by its path among readers and writers.

## Who can open it

Studio can read your database and act as any user, so it is strict:

- It isn't there in production. `App.studio/2 (Lyn Studio) is refused in production` stops an app that tries.
- Only requests from your own machine are answered. Others read `Lyn Studio is restricted to localhost unless an explicit guard is configured`, and why.
- That leaves out visitors of a tunnel or proxy that says whom it connects for. ngrok, cloudflared and reverse proxies connect from your machine for visitors anywhere, so Studio also reads the address that they pass on (`X-Forwarded-For`, `X-Real-IP`, `CF-Connecting-IP`, `X-Original-Forwarded-For`, `Forwarded` and the like). When it isn't this computer's, or `X-Forwarded-Host` or `Forwarded` names another host than the one asked for, the answer is `403` and says which header it was. A name in `LYN_STUDIO_HOSTS` doesn't change that.
- The address has to be `localhost`, a name ending in `.localhost`, or an IP address. A name such as `myapp.test` is refused, since any website could point its name at your machine. Allow yours with
  `LYN_STUDIO_HOSTS=myapp.test`; `lynx serve --host=myapp.test` allows its own.
- Calls from pages of other sites are refused. Calls that change something, run SQL or show a secret (`db/query`, `env/reveal`, migrations, the queue, the cache, impersonation, installs) also have to be a `POST` with the `X-Lyn-Studio: 1` header, which only Studio's own page sends.

To open it to others, for example in a container, start the app from a script with a guard. `request` is the whole request:

```elixir
app =
  Lyn.app("lyn.json")
  |> Lyn.Http.App.hot(guard: fn request -> request.raw_peer == "172.17.0.1" end, allowed_hosts: ["myapp.test"])
```

With a guard, the rule about your own machine no longer holds, and `allowed_hosts` should name the hosts you use.

### Tunnels and proxies

**What passes on no address opens Studio to everyone it lets in**, because nothing tells its visitors from you. Never put these in front of a development server that others can reach:

- a raw TCP forward: `ssh -R`, `ngrok tcp`, or a port forwarded in a router
- a proxy that isn't set to pass the address on, such as nginx with only `proxy_pass`

A proxy on your own machine has to send the name you browse to and the visitor's address. In nginx:

```nginx
proxy_set_header Host $host;
proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
```

Apache passes the address on by itself; add `ProxyPreserveHost On`.

To use Studio on another machine, bring its port to yours with `ssh -L 8080:127.0.0.1:8080 user@machine` and open `http://localhost:8080/_lyn/studio`.

## Good to know

- Studio's API is the same in every port, and it answers JSON at `/_lyn/studio/api/...`. A `GET` needs no header, so `curl http://localhost:8080/_lyn/studio/api/overview` works.
- Values in `.env` are secret when their name contains `SECRET`, `KEY`, `PASSWORD`, `PASS`, `TOKEN`, `AUTH`, `PRIVATE`, `CREDENTIAL`, `DSN`, `WEBHOOK` or `REDIS`. Studio shows a secret with its middle hidden (`sk_l••••••••3f9a`; values under 8 characters are hidden whole). **Unmask** shows the full value and **Copy** copies it; both fetch it then from `POST /_lyn/studio/api/env/reveal`, which only Studio's own page can call and which only gives values loaded from `.env` files, not the process environment.
- Passwords and tokens are taken out of what Studio shows: errors of the database, Redis, a job, a task or a mail server, addresses with a password (`redis://app:...@host`), and the arguments in an error's stack.
- The Profiler keeps its list in `.lyn-cache/`, readable by you only. Passwords, tokens and the like are taken out: in headers, addresses, bodies, the arguments of server functions, and the values of queries.
- Of uploaded files, and of anything else that isn't text, it keeps the name and the size only.
- Without hot reloading there is no Studio: `lynx serve --no-hot` has neither.
