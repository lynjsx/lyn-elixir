# Lyn Studio

Studio is a page about your app, for you while you build it. `lynx serve` puts it at `/_lyn/studio`.

| Tab | Shows |
| --- | --- |
| Overview | Elixir's version, how many files and components there are, the database, the last compile, and the values from `.env` with secrets hidden |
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

**Try SQL.** The box runs one `SELECT` and shows up to 200 rows. Statements that write need the switch next to it.

## Who can open it

Studio can read your database and act as any user, so it is strict:

- It isn't there in production. `App.studio/2 (Lyn Studio) is refused in production` stops an app that tries.
- Only requests from your own machine are answered: `Studio is only accessible from loopback (127.0.0.1 / ::1)`.
- The address has to be `localhost`, a name ending in `.localhost`, or an IP address. A name such as `myapp.test` is refused, since any website could point its name at your machine. Allow yours with
  `LYN_STUDIO_HOSTS=myapp.test`.
- Calls from pages of other sites are refused.

To open it to others, for example in a container, start the app from a script with a guard. `request` is the whole request:

```elixir
app =
  Lyn.app("lyn.json")
  |> Lyn.Http.App.hot(guard: fn request -> request.raw_peer == "172.17.0.1" end, allowed_hosts: ["myapp.test"])
```

With a guard, the rule about your own machine no longer holds, and `allowed_hosts` should name the hosts you use.

## Good to know

- Values in `.env` are hidden when their name contains `SECRET`, `KEY`, `PASSWORD`, `PASS`, `TOKEN`, `AUTH`, `PRIVATE`, `CREDENTIAL`, `DSN` or `WEBHOOK`.
- The Profiler keeps its list in `.lyn-cache/`, readable by you only. Passwords and the cookie and authorization headers are taken out.
- Uploading an image, or any file that isn't text, breaks off the request while the Profiler is on: see [Uploads](uploads-and-storage.md#common-mistakes).
- Without hot reloading there is no Studio: `lynx serve --no-hot` has neither.
