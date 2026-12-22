# Lyn Studio

Studio is a page about your app, for you while you build it. `lynx serve` puts it at `/_lyn/studio`.

| Tab | Shows |
| --- | --- |
| Overview | Elixir's version, how many files and components there are, the database, the last compile, and the values from `.env` with the middle of secrets hidden, each with **Copy** |
| Routes & RPC | Pages, endpoints and server functions with their arguments and guards. Try an endpoint or a function from here |
| Components | The component graph: which component renders which, with what props, and who reads or writes each context |
| Auth & Middleware | Which routes are guarded and which are open. Sign in as another user |
| Database | Tables and their rows, a box for SQL, migrations to run and undo, and the job queue |
| UI & Generator | Ready-made components to look at and install, and a generator for a page over a table |
| Profiler | The last 80 requests: how long they took, their queries, what was sent, and errors |
| Diagnostics | Files that don't compile |

For your app's own administration, which works in production too, see the [admin console](admin.md).

## Things to do with it

**Find a slow page.** Open the page, then the Profiler. Each request lists its queries with their time. Many queries that look alike mean that a list runs one for each row: [load relations together](database.md#relations).

**See the app as someone else.** In Auth & Middleware, pick an account from your `users` table. You are signed in as that user until you stop. To choose who is listed:

```elixir
Lyn.Auth.configure(impersonatable_accounts: fn limit -> MyApp.Accounts.sample(limit) end)
```

**Check the guards.** The same tab lists every page, endpoint and server function. Those without `@auth` or `@permission` are open to everyone, and that includes functions you only wrote for one button.

**Try SQL.** The box runs one `SELECT` and shows up to 200 rows as a table, one column per field (`NULL` marked, JSON values shown inline); **JSON** shows the raw response. Statements that write need the switch next to it, and show how many rows they changed.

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
- Only requests from your own machine are answered: `Studio is only accessible from loopback (127.0.0.1 / ::1)`.
- That leaves out visitors of a tunnel or proxy that says whom it connects for. ngrok, cloudflared and reverse proxies connect from your machine for visitors anywhere, so Studio also reads the address that they pass on (`X-Forwarded-For`, `X-Real-IP`, `CF-Connecting-IP`, `X-Original-Forwarded-For`, `Forwarded` and the like). When it isn't this computer's, or `X-Forwarded-Host` names another host than the one asked for, the answer is `403` and says which header it was. A name in `LYN_STUDIO_HOSTS` doesn't change that.
- The address has to be `localhost`, a name ending in `.localhost`, or an IP address. A name such as `myapp.test` is refused, since any website could point its name at your machine. Allow yours with
  `LYN_STUDIO_HOSTS=myapp.test`.
- Calls from pages of other sites are refused. Calls that change something, run SQL or show a secret (`db/query`, `env/reveal`, migrations, the queue, impersonation, UI installs) also have to be a `POST` with the `X-Lyn-Studio: 1` header, which only Studio's own page sends.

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

- Values in `.env` are secret when their name contains `SECRET`, `KEY`, `PASSWORD`, `PASS`, `TOKEN`, `AUTH`, `PRIVATE`, `CREDENTIAL`, `DSN`, `WEBHOOK` or `REDIS`. Studio shows a secret with its middle hidden (`sk_l••••••••3f9a`; values under 8 characters are hidden whole). **Unmask** shows the full value and **Copy** copies it; both fetch it then from `POST /_lyn/studio/api/env/reveal`, which only Studio's own page can call and which only gives values loaded from `.env` files, not the process environment.
- The Profiler keeps its list in `.lyn-cache/`, readable by you only. Passwords and the cookie and authorization headers are taken out.
- Of uploaded files, and of anything else that isn't text, it keeps the name and the size only.
- Without hot reloading there is no Studio: `lynx serve --no-hot` has neither.
