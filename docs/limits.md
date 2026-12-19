# Limits

Lyn Elixir is a preview. This page says what it can't do yet, and what goes wrong in this version, with a way around each. Version 0.1.2.

## In markup that changes

A component with state, or one from another file, can't be in markup that state chooses, and neither can `{children}`. It is a compile
error, with ways around it: see [What Can't Be Followed](components.md#what-cant-be-followed).

## In the browser

Handlers and changing expressions know a part of Elixir: see [Elixir in the Browser](browser-stdlib.md). What is missing is an error when you
compile, with its line.

## Compiling

- `lynx check` finds names that don't exist, but doesn't check the arguments of components.
- A component has one definition, without patterns in its arguments and without `when`.
- A `def` with `rescue` in its own body works as a function, but isn't a server function. Put `try` inside it.

## Database

- SQLite only. `Db.connect("pgsql:...")` raises `Database driver 'pgsql' requires an external adapter`, and there is no such adapter. In a Mix project, use Ecto next to Lyn and call your modules from server functions: see [Phoenix and Plug](phoenix-and-plug.md#database).
- All processes share one connection. While a [transaction](database.md#transactions) runs, the others wait.
- The builder has no functions to change a table, to count in groups, or for subqueries. Write SQL for these.

## Several servers

Without a setting, these live in the memory of one BEAM node. They are gone after a restart, and a second server doesn't share them:

| | Instead |
| --- | --- |
| Sessions, rate limits, used service tokens and OAuth sign-ins | [`Lyn.Auth.keep_in`](auth-and-middleware.md#keep-sessions-after-a-restart): the database or Redis |
| The cache | [`CACHE_STORE`](cache.md#where-values-are-kept): files or Redis |

Jobs, schedules, live data and permissions are in the database.

## The web server

- HTTP/1.1 without TLS, keep-alive, compression or WebSockets. Put nginx or Caddy in front.
- Answers and files are read into memory whole, and there are no partial downloads (`Range`). Let the proxy serve large files and videos.
- The bootstrap file can't reach the app that is being served.

## Not in this version

| | Instead |
| --- | --- |
| A package on Hex | A Git dependency |
| Nonces for a strict Content-Security-Policy | `'unsafe-inline'` for scripts, see [Security](security.md#headers) |
| A client for browser tests | Wallaby or Playwright |
| `lynx build` for another system: what it makes runs where it was made | Build on a machine like the server |
| Translations | Gettext, called from server code |
| A VS Code extension | [A local one](editors.md#vs-code) |
