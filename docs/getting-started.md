# Getting Started

Lyn Elixir is a web framework for the BEAM. You write pages, components and the functions they call in `.lynx` files,
which are Elixir with markup in it. The server renders finished HTML, and only the parts that react to the visitor get
JavaScript.

This guide installs Lyn, makes a small app and puts it in production.

## What you need

- Elixir 1.18 or newer, with Erlang/OTP 27 or newer
- A C compiler (`cc`) and the SQLite 3 library with its headers (`libsqlite3`). `mix compile` builds a small program from
  them that talks to SQLite. macOS has both with the Xcode command line tools; on Debian or Ubuntu, install `build-essential`
  and `libsqlite3-dev`.

There are no Hex packages to download, and Node.js isn't needed to build or run an app.

## Install

Lyn Elixir isn't on Hex. Clone the repository and compile it:

```bash
git clone https://github.com/lynjsx/lyn-elixir
cd lyn-elixir
mix compile
```

The command line program is `bin/lynx`. The guides write `lynx`; put the folder on your `PATH` to do the same:

```bash
export PATH="$PWD/bin:$PATH"
lynx help
```

To use Lyn from a Mix project, add it as a dependency and call the same program in `deps/lyn/bin/lynx`:

```elixir
defp deps do
  [
    {:lyn, github: "lynjsx/lyn-elixir"}
  ]
end
```

> `lynx` is also the name of a text browser. If you have it installed, put Lyn's `bin` folder first on the `PATH`.

## A new app

```bash
lynx new my-app
cd my-app
lynx serve
```

```text
Lyn Elixir dev server listening on http://127.0.0.1:8080
  Studio: http://127.0.0.1:8080/_lyn/studio
  Admin:  http://127.0.0.1:8080/_lyn/admin
```

Open `http://127.0.0.1:8080/`. Save a file and the page updates, with the state it had (see
[Hot Reloading](hot-reloading.md)).

`lynx serve my-app` does the same from outside. Relative paths in the app's settings, such as the database in `.env`, count from
the app's folder.

`lynx new` has four presets:

| Command | What you get |
| --- | --- |
| `lynx new my-app` | Pages with a layout, a sign-in page, a guarded dashboard, SQLite and a `users` migration |
| `lynx new my-app --minimal` | A layout and one page, no database |
| `lynx new my-app --api` | JSON endpoints and a migration, no pages |
| `lynx new my-app --saas` | The default, with a projects page and a settings page |

The app is named after its folder: `my-app` is "My App", in `lyn.json` and as `APP_NAME` in `.env`.

## What is in the folder

```text
my-app/
├── lyn.json                  # what Lyn reads, and where
├── .env                      # settings and secrets, not committed
├── .gitignore
├── app/boot.exs              # runs once at startup: database, auth, jobs
├── database/
│   ├── app.sqlite            # made with the first query, not committed
│   └── migrations/           # tables
├── public/                   # files served as they are
└── ui/
    ├── components/
    │   └── counter.lynx      # <Counter />
    └── pages/
        ├── layout.lynx       # wraps every page
        ├── index.lynx        # /
        ├── dashboard.lynx    # /dashboard
        └── login.lynx        # /login
```

[Project Structure](project-structure.md) describes each folder. It is the same in every Lyn port.

## A first page

Start from an empty folder to see each part. Two files make an app:

```json
{
  "sources": { "ui": "App.Ui" }
}
```

Save that as `lyn.json`, and this as `ui/pages/index.lynx`:

```elixir
# ui/pages/index.lynx
def greet(name :: string) do
  "Hello, #{String.upcase(name)}, from #{node()}"
end

def Index() do
  Page.title("First page")
  count = state(0)
  answer = state("")

  <main>
    <h1>Count: {count}</h1>
    <button onClick={fn -> count = count + 1 end}>Add one</button>
    <button onClick={fn -> answer = greet("Ada") end}>Ask the server</button>
    <p>{answer}</p>
  </main>
end
```

```bash
lynx serve
```

What happens here:

- `def Index()` starts with a capital, so it is a **component**. In `ui/pages/`, the component named after its file is a page.
- `def greet(...)` starts with a lowercase letter, so it is a **server function**. Calling it in an event handler sends a
  request; the function itself runs on the server, and never reaches the browser.
- `state(0)` makes a value the page reacts to. Assigning it updates what reads it: the `<h1>`, and nothing else.
- The HTML arrives with `Count: 0` in it. JavaScript takes over from there.

A single file works too, without `lyn.json`:

```bash
lynx serve app.lynx
```

It shows the component named `App`, or the last one in the file. `--root=Name` picks another.

## Check and list

`lynx check` compiles every `.lynx` file to find mistakes in the markup and the syntax, and exits with 1 when there are
any:

```text
/srv/my-app/ui/pages/index.lynx:4:5: Mismatched closing tag: expected </main>, got </div>
1 problem(s) in 4 file(s)
```

It finds variables, functions and modules that don't exist, too. Run it in CI.

`lynx list` shows the pages, endpoints, components and server functions Lyn found:

```text
Pages (1, navigation: spa):
  GET  /                            App.Ui.Pages.Index
...
Components (1):
  island  App.Ui.Pages.Index

Server Functions (1):
  rpc     App.Ui.Pages.greet
```

`island` means the component ships JavaScript, `static` that it doesn't.

## Configuration: `lyn.json`

| Key | Default | Meaning |
| --- | --- | --- |
| `name` | none | The app's name, such as the title of the [admin console](admin.md) |
| `sources` | `{"ui": "App.Ui"}` | Folders with `.lynx` files, each with the namespace for its components |
| `pages` | `<first source>/pages` | The folder whose files become pages. `false`: no page comes from a file name |
| `components` | `<first source>/components` | Where the generators and `lynx ui:add` put components |
| `public` | `"public"` | Files that are served as they are |
| `cache` | `".lyn-cache"` | Where compiled files go. Don't commit it |
| `navigation` | `"spa"` | `"spa"` swaps pages in place, `"mpa"` loads each page in full (see [Pages](pages.md#navigation)) |
| `bootstrap` | none | An `.exs` file to run once, before the first request |
| `database` | none | A SQLite file, for when the bootstrap file connects no database. It is opened with the first query |
| `migrations` | `"database/migrations"` | The folder of `lynx migrate` |
| `port` | `8080` | Where `lynx serve` and `lynx start` listen |

A key with a wrong value is named when the app starts, and its default is used. `lynx check` fails then. See [Project Structure](project-structure.md#lynjson) for the details.

Files in `public/` next to `lyn.json` are served as they are: `public/style.css` is `/style.css`. Files whose name starts
with a dot are never served, except in `/.well-known/`.

## The bootstrap file

`bootstrap` names a script that sets up what the app uses. The default app has this one:

```elixir
# app/boot.exs
alias Lyn.{Auth, Db}
alias Lyn.Config.Env

root = Path.expand("..", __DIR__)
Env.load(Path.join(root, ".env"))

# The app's own modules: `lynx` compiles .lynx files, and these are loaded here
for file <- Path.wildcard(Path.join(__DIR__, "models/*.ex")), do: Code.require_file(file)

# (the path in DB_DSN counts from the app's folder)
if not Db.has_connection?() do
  Db.connect(Env.get("DB_DSN", "sqlite:database/app.sqlite"), wal: true)
  Path.join(root, "database/migrations") |> Db.Migrator.new() |> Db.Migrator.migrate()
end

# Sessions in the database: a restart signs nobody out
Auth.keep_in(:database)
Auth.configure(table: "users", login_redirect: "/login")
Auth.define_gate("admin", fn user -> user["role"] == "admin" end)
```

It runs once per start: after changing it, restart `lynx serve`. Elixir modules of your own (`.ex` files) aren't compiled by
`lynx` either. This file loads those in `app/models/`; load others here as well, before anything uses them.

In a Mix project, modules in `lib/` are there already.

## Settings: `.env`

Lyn reads `.env` only when the bootstrap file loads it. A variable that is already set in the environment wins, unless you
pass `override: true`.

```elixir
alias Lyn.Config.Env

Env.load(".env")
Env.get("APP_NAME", "Notes")    # "true", "false", "null" and "empty" become true, false, nil and ""
Env.require!("APP_KEY")         # raises when missing: Required environment variable APP_KEY is not set
```

In a `.lynx` file, `env("APP_NAME", "Notes")` does the same. Values may be quoted, span lines in quotes, and refer to others:

```bash
APP_NAME=Notes
MAIL_FROM="${APP_NAME} <hello@example.com>"
CACHE_DIR=${TMPDIR:-/tmp}/notes
```

`Lyn.Config.Config` holds settings that are Elixir data. `Config.load("config")` evaluates every `.exs` file in a folder,
and each file returns a map:

```elixir
# config/shop.exs
%{currency: "EUR", limits: %{items: 50}}
```

After that, `config("shop.limits.items", 20)` is `50` in a `.lynx` file.

These variables mean something to Lyn:

| Variable | Meaning |
| --- | --- |
| `LYN_ENV`, `APP_ENV` | `production` (or `prod`) turns on production rules, and so does a name that Lyn doesn't know. `development`, `dev`, `local`, `test` and `testing` don't. `LYN_ENV` is read first |
| `APP_KEY` | Signs tokens, temporary file URLs and the OAuth cookie. At least 32 bytes in production |
| `SESSION_STORE` | `memory`, `database` or `redis`: where [sessions](auth-and-middleware.md#keep-sessions-after-a-restart) are kept |
| `CACHE_STORE`, `CACHE_PATH`, `CACHE_PREFIX` | Where the [cache](cache.md#where-values-are-kept) is |
| `REDIS_URL` | The Redis server for both, such as `redis://:secret@10.0.0.5:6379/0` |
| `PORT` | The port of `lynx start` |
| `SESSION_SECURE_COOKIE` | `true` or `false`: the `Secure` flag of the session cookie. By default on in production and over HTTPS |
| `LYN_TRUSTED_PROXIES` | Addresses or ranges of your reverse proxies, separated by commas (see [Security](security.md)) |
| `LYN_ADMIN_PASSWORD_HASH`, `LYN_ADMIN_PASSWORD`, `LYN_ADMIN_EMAIL`, `LYN_ADMIN_HOSTS` | The admin console's login (see [Admin](admin.md)) |
| `LYN_STUDIO_HOSTS` | Extra host names that Studio answers on (see [Studio](studio.md)) |
| `LYN_SERVICE`, `LYN_SPLIT_SERVICES`, `INTERNAL_SERVICE_KEY`, `LYN_SERVICE_SIGNING_KEY`, `LYN_SERVICE_PUBLIC_KEYS` | See [Microservices](microservices.md) |

## Production

```bash
lynx build --out=dist
```

```text
Built 12 file(s) to /srv/my-app/dist. Start it there with ./start
Left out: .env, database/app.sqlite
```

Copy the folder to your server and start it there. It has Erlang, Elixir and Lyn in it, and your files compiled; the server only needs the library of SQLite (`libsqlite3-0` on Ubuntu).

```bash
APP_KEY="..." DB_DSN="sqlite:/var/lib/my-app/app.sqlite" ./start --port=8080
```

- Build on the same system and kind of processor as the server's.
- Secrets, databases, `storage/`, `tests/` and hidden files stay out, and links too. Give the server its settings as environment variables.
- Keep the database and [storage](uploads-and-storage.md) outside of the folder, so that the next version can replace it.
- The other commands are there as well: `bin/lynx migrate`, `bin/lynx queue:work`, `bin/lynx schedule:work`.

Without building, `lynx start` runs a project in production from where it is. Both follow `lyn.json`:

```json
{
  "sources": { "ui": "App.Ui" },
  "bootstrap": "app/boot.exs",
  "port": 8080,
  "server": { "host": "127.0.0.1" },
  "middleware": [{ "use": "cors", "allowed_origins": ["https://app.example.com"] }],
  "admin": { "ability": "admin" }
}
```

See [Middleware](auth-and-middleware.md#middleware) and [the admin console](admin.md#in-production). `lynx start` always applies the rules of production, whatever `LYN_ENV` says, and refuses to start without an `APP_KEY`. `lynx serve` is the server for development.

Generate `APP_KEY` once and keep it: a new one ends every signed token and temporary URL.

Before you open it to the world:

- Put a reverse proxy (nginx, Caddy) in front for HTTPS, compression and static files, and list its address in
  `LYN_TRUSTED_PROXIES`. The built-in server speaks HTTP/1.1 without TLS and closes each connection after its response.
- Keep [sessions](auth-and-middleware.md#keep-sessions-after-a-restart) in the database, or everyone is signed out by a restart. New apps do.
- With several servers, read [Limits](limits.md#several-servers) first.

### A script of your own

In a Mix project that has `:lyn` as a dependency, you can start the server from your code:

```elixir
# server.exs
alias Lyn.Http.Server

app = "lyn.json" |> Lyn.Project.from_config() |> Lyn.Production.app()

{:ok, server} = Server.start(app, host: "127.0.0.1", port: 4000)
IO.puts("Listening on port #{server.port}")
Process.sleep(:infinity)
```

```bash
LYN_ENV=production APP_KEY="..." mix run --no-halt server.exs
```

`Lyn.Production.app/1` adds the middleware and the console of `lyn.json`. `Lyn.app("lyn.json")` leaves them out, for `App.use_middleware` and `App.admin`. To mount an app in a Plug server such as Bandit, see [Phoenix and Plug](phoenix-and-plug.md).

## Common mistakes

| Message | Cause |
| --- | --- |
| `Target directory '...' is not empty` | `lynx new` only writes into a new or empty folder |
| `lyn.json: "port" is a port number (1-65535) (the default is used)` | A key has a wrong value. The app runs with the default; correct it |
| `lyn.json: "server.port" is now "port"` | The key moved. The old one still works |
| `priv/lyn_sqlite_port binary not found. Run mix compile to build the SQLite port driver.` | There was no C compiler or no `libsqlite3` when Lyn was compiled. Install them and run `mix compile` again |
| `No database connection registered for 'default'` | Nothing called `Lyn.Db.connect/2`. Check `bootstrap` in `lyn.json` |
| A page answers 404 | The component's name must match its file: `about_us.lynx` needs `def AboutUs()` |

## Next

- [Components](components.md): markup, state, events and calls
- [Pages](pages.md): routes, layouts and titles
- [Database](database.md): tables, queries and models
- [Snippets](snippets.md): short answers to common tasks
