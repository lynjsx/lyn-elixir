# Limits

Lyn Elixir is a preview. This page says what it can't do yet, and what goes wrong in this version, with a way around each. Version 0.8.1.

## Components in markup that changes

Markup that the browser renders again can't contain components. That is markup in an expression that reads state: the rows of a list in `state()`, or what an `if` on state shows. The server's HTML is right, and at the first change the block disappears,
with this in the console:

```text
[Lyn] rendering failed: TypeError: e.render is not a function
```

Write the elements out in such places:

```elixir
# ui/pages/team.lynx
def Avatar(name) do
  <span class="avatar">{String.first(name)}</span>
end

def Team() do
  people = state(["Ada", "Bo"])

  <main>
    <Avatar name="Lead" />
    <ul>
      {Enum.map(people, fn p -> <li key={p}><span class="avatar">{String.first(p)}</span> {p}</li> end)}
    </ul>
    <button onClick={fn -> people = people ++ ["Cy"] end}>Add</button>
  </main>
end
```

`<Avatar />` outside of the list is fine, and so are components in a list that doesn't come from state. A component can hold changing markup between its tags: `<Panel>{count}</Panel>` works.

## In the browser

Handlers and changing expressions know a part of Elixir: see [Elixir in the Browser](browser-stdlib.md). Most of what is missing isn't reported when you compile:

| In browser code | What happens |
| --- | --- |
| A function of `String`, `Enum`, `List` or `Map` that isn't listed there | It gives `nil` |
| `for`, `with`, a sigil, a range, a pattern in `case`, a name that doesn't exist | An error in the console when it runs |
| A call to the server inside `case`, to the right of `\|\|`, or in a nested `fn` | No script of that page runs |
| Taking a value apart: `{a, b} = pair` | **The compiler doesn't finish**, nor does `lynx serve`. Stop it and change the line |
| `rescue e in SomeError ->` | `e` isn't there |
| A syntax error in `{...}`, also in static markup | The place stays empty |

`onMount` can't return a function to clean up after itself.

## Compiling

- `lynx check` doesn't find misspelled variables and functions. `lynx cache` does.
- Line numbers in errors of the Elixir compiler (`index.lynx:26:154`) count lines of the generated file in `.lyn-cache/compiled/`, not of yours.
- Two functions or two components with the same name in one folder replace each other, without a warning. Calls from both pages go to the one that was loaded last.
- A component has one definition, without patterns in its arguments and without `when`.
- A `def` with `rescue` in its own body works as a function, but isn't a server function. Put `try` inside it.
- After a file is moved or deleted, the running server still knows its components. Restart it.

## Database

- SQLite only. `Db.connect("pgsql:...")` raises `Database driver 'pgsql' requires an external adapter`, and there is no such adapter. In a Mix project, use Ecto next to Lyn and call your modules from server functions: see [Phoenix and Plug](phoenix-and-plug.md#database).
- **Transactions of different requests mix.** All processes share one connection. What others write while a transaction runs is undone with it, and two transactions at the same time fail with `cannot start a transaction within a transaction`. See [Database](database.md#transactions).
- A `throw` or an `exit` out of a transaction leaves it open. Use exceptions.
- The builder has no functions to change a table, to count in groups, or for subqueries. Write SQL for these.

## One node

These live in the memory of one BEAM node. They are gone after a restart, and a second node doesn't share them:

- sessions, so a restart signs everybody out
- rate limits, unless you keep them in a shared folder with `Lyn.Auth.RateLimiter.use_directory/1`
- the list of service tokens and OAuth sign-ins that were used

Jobs, schedules, live data and permissions are in the database.

## The web server

- HTTP/1.1 without TLS, keep-alive, compression or WebSockets. Put nginx or Caddy in front.
- Answers and files are read into memory whole, and there are no partial downloads (`Range`). Let the proxy serve large files and videos.
- `lynx serve` has no place for middleware and no settings for the admin console. Use a [script of your own](getting-started.md#production).
- The bootstrap file can't reach the app that is being served.

## Not in this version

| | Instead |
| --- | --- |
| A cache | [A few lines with ETS](cache.md) |
| A package on Hex | A Git dependency |
| Starting all services with one command (`serve --split` only lists them) | Start each: see [Microservices](microservices.md) |
| Nonces for a strict Content-Security-Policy | `'unsafe-inline'` for scripts, see [Security](security.md#headers) |
| A client for browser tests | Wallaby or Playwright |
| Pushing live data from Lyn's own server: browsers ask every one to eight seconds | [Mercure](live.md#more-than-one-server) |
| Translations | Gettext, called from server code |
| A VS Code extension | [A local one](editors.md#vs-code) |

## Faults you may meet

| Where | What | Around it |
| --- | --- | --- |
| Admin console | Anyone signed in to the app gets in, when it is set up with only `LYN_ADMIN_PASSWORD` or `authenticate` | Pass [`ability`](admin.md#in-production) |
| `@admin` | The function can be called by anyone at `/_lyn/rpc` | Add `@auth "admin"`, or [register it](admin.md#functions-that-only-the-console-can-call) |
| Interactive components | `user["name"]` in browser code puts all of `user` in the page | [Pass single values](components.md#what-the-page-holds) |
| `lynx serve` | Uploading an image breaks off the request | `--no-hot` |
| Console forms | Numbers arrive as text; addresses with `{id}` don't work; buttons without `submit_label` are empty | See [Admin](admin.md#forms) |
| `validate!` | A list checked with `items.*.name` comes back as a map | Use the original list |
| `sprintf` in browser code | Wrong with more than one value | `number_format`, or put the text together |
| `Auth.logout()` with tokens | Does nothing unless the function has `@auth` | Add it |
| Mail jobs | Fail in a worker that has sent no mail yet | [Register the handler](mail.md#in-the-background) |
| `lynx lsp` | Stops at characters such as `€` | [Start it with `LC_ALL=C`](editors.md#the-language-server) |
| The Plug adapter | Sends one cookie for each answer, and no streams | See [Phoenix and Plug](phoenix-and-plug.md#what-doesnt-work-through-the-adapter) |
| Services | Addresses as numbers, and `localhost`, are refused | [Use host names](microservices.md#addresses) |
