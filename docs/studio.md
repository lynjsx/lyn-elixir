# Lyn Studio

Studio is a page about your app, for you while you build it. `lynx serve` puts it at `/_lyn/studio`.

| Tab | Shows |
| --- | --- |
| Overview | Elixir's version, how many files and components there are, the database, the last compile, and the values from `.env` with the middle of secrets hidden, each with **Copy** |
| Routes & RPC | Pages, endpoints and server functions with their arguments and guards. Try an endpoint or a function from here |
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

## Who can open it

Studio can read your database and act as any user, so it is strict:

- It isn't there in production. `App.studio/2 (Lyn Studio) is refused in production` stops an app that tries.
- Only requests from your own machine are answered: `Studio is only accessible from loopback (127.0.0.1 / ::1)`.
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

## Good to know

- Values in `.env` are secret when their name contains `SECRET`, `KEY`, `PASSWORD`, `PASS`, `TOKEN`, `AUTH`, `PRIVATE`, `CREDENTIAL`, `DSN`, `WEBHOOK` or `REDIS`. Studio shows a secret with its middle hidden (`sk_l••••••••3f9a`; values under 8 characters are hidden whole). **Unmask** shows the full value and **Copy** copies it; both fetch it then from `POST /_lyn/studio/api/env/reveal`, which only Studio's own page can call and which only gives values loaded from `.env` files, not the process environment.
- The Profiler keeps its list in `.lyn-cache/`, readable by you only. Passwords and the cookie and authorization headers are taken out.
- Of uploaded files, and of anything else that isn't text, it keeps the name and the size only.
- Without hot reloading there is no Studio: `lynx serve --no-hot` has neither.
