# Command Line

`bin/lynx` runs everything. Most commands take the app's folder as their last argument, and use the current folder without one:

```bash
lynx serve                 # the app in this folder
lynx serve examples/site   # another one
```

| Command | Does |
| --- | --- |
| [`new <folder>`](#new) | Makes an app |
| [`serve`](#serve) | Starts the development server |
| [`check`](#check) | Finds mistakes in markup and syntax |
| [`list`](#list) | Shows pages, endpoints, components and server functions |
| [`cache`, `clear`](#cache-and-clear) | Compiles everything once; removes compiled files |
| [`start`](#start) | Runs an app in production |
| [`build`](#build) | Makes the folder to put on a server |
| [`compile`](#compile) | Shows what a file compiles to |
| [`make`, `make:model`, `make:migration`, `make:crud`](#make) | Makes files |
| [`ui:list`, `ui:add`, `ui:export`, `ui:install`](ui-components.md) | Ready-made components |
| [`migrate`, `migrate:status`, `migrate:rollback`](database.md#migrations) | Tables |
| [`queue:work`, `queue:status`, `queue:failed`, `queue:retry`](queue-and-schedule.md#the-worker) | Jobs |
| [`schedule:work`, `schedule:run`, `schedule:list`](queue-and-schedule.md#schedules) | Work that repeats |
| [`split:plan`, `service:keygen`](microservices.md) | Services |
| [`lsp`](editors.md) | The language server, for editors |
| `help` | A summary |

Options are written `--port=4000` or `--port 4000`. A command that fails exits with 1.

## new

```bash
lynx new my-app            # or --minimal, --api, --saas
```

See [Getting Started](getting-started.md#a-new-app) for what each makes.

## serve

```bash
lynx serve --host=0.0.0.0 --port=4000
```

| Option | Default | |
| --- | --- | --- |
| `--host` | `127.0.0.1` | `0.0.0.0` lets other machines in. An IP address, or `localhost` |
| `--port` | `8080` | |
| `--no-hot` | | No hot reloading, Studio or admin console |
| `--root=Name` | `App`, or the last one | With a single file: the component to show |
| `--service=name` | none | Be this service: see [Microservices](microservices.md) |
| `--split`, `--replicas=2` | | Start every [service](microservices.md#run-them) as well, each that many times |

It is a server for development: error pages show your code. In production use [`lynx start`](#start).

`Port 8080 is in use. Choose another one with --port` stops it when something else listens there.

## check

```bash
lynx check
```

```text
OK: 12 .lynx file(s) checked, 0 problems.
```

With `--format=github`, GitHub Actions shows each mistake at its line. `--format=json` is for other programs. The exit code is 1 when there is a mistake.

It finds unclosed tags, forbidden attributes, syntax errors, and variables, functions and modules that don't exist:

```text
/srv/my-app/ui/pages/index.lynx:4:1: undefined variable "totl"
```

It doesn't run the bootstrap file. Your own modules in `.ex` files are known by their names, but their functions aren't checked; in a Mix project, neither are those of its packages.

## list

```bash
lynx list
lynx list --json
```

Use it when a page answers 404: if the page isn't in the list, its component has another name than its file.

## cache and clear

```bash
lynx cache
```

```text
Cached 12/12 file(s) in /srv/my-app/.lyn-cache
```

This compiles every file in full and exits with 1 if one fails, and runs nothing of the app. The server compiles files when it starts, whether you ran this or not.

`lynx clear` removes the folder `.lyn-cache`. It is safe at any time.

## start

```bash
lynx start --port=8080
```

Runs the project in production, with the middleware and the admin console of `lyn.json`: see [Production](getting-started.md#production). Options are `--host` and `--port`; without them it uses the variable `PORT`, then `server` in `lyn.json`, then `127.0.0.1:8080`.

It stops with a message instead of starting when there is no `APP_KEY` of 32 bytes or more, when a file doesn't compile, or when a middleware doesn't exist.

## build

```bash
lynx build --out=dist
```

Makes a folder to copy to a server: your app, compiled, with Erlang and Elixir. See [Production](getting-started.md#production). It needs `mix`.

| Option | Default | |
| --- | --- | --- |
| `--out` | `dist` | An empty or new folder, or one that `lynx build` made. Files that the last build put there are replaced, others stay |
| `--boot` | | Runs the bootstrap file first. Needed when a `.lynx` file uses a struct or a macro of your `.ex` files. It does what that file does, such as connecting to the database |

## compile

```bash
lynx compile ui/pages/index.lynx --out-ex=index.ex --out-js=index.js
```

```text
Compiled /srv/my-app/ui/pages/index.lynx
  Components: App.Ui.Index
  Server functions: App.Ui.greet
  JS bytes: 283
```

Read the two files to see what the server and the browser get.

`lynx build page.lynx --out=dist --title="Hello"`, with a single file, renders the last component of one file, or `--root=Name`, to `dist/index.html` with the script beside it. Server functions don't work there, as there is no server.

## make

| Command | Makes |
| --- | --- |
| `lynx make Shop/PriceTag` | `ui/shop/price_tag.lynx`. With `--island`, one with state |
| `lynx make:model Note --migration` | `app/models/note.ex`, and a migration for its table |
| `lynx make:migration create_notes_table` | `database/migrations/<time>_create_notes_table.exs` |
| `lynx make:crud Note` | `ui/pages/notes.lynx`: a page to search, add and delete rows |

A folder at the end names another app: `lynx make:model Note ../shop`.

`make:crud` reads the columns of the table, so migrate first. Its page edits the first column only: it is a start, not a finished screen.

The page's functions ask the database for `id` and that column only, because the browser gets everything they return: a column that you add to the page goes into the
`Query.select([...])` of its `list_` function too. Columns that hold secrets by their names (`password_hash`, `api_key`) or decide who may do what (`role`, `is_admin`,
`permissions`) are left out, and a comment in the page names them; `--fields` can name them. Whole numbers beyond 9007199254740991, which a browser would round, are
texts in the page, so that such an id is still the row's own.

**Make pages again that a version before 0.4.2 wrote** (`--force`, with the same options), or add `Query.select(["id", "name"])` to the query of their `list_` function. They send
every column of the table to the browser, also a password's hash that the page doesn't show, and delete the wrong row when ids are larger than 9007199254740991.

| Option of `make:crud` | |
| --- | --- |
| `--fields=title:string,price:float:nullable` | The columns, when there is no table yet |
| `--auth` | Puts `@auth` on the page and its functions. Without it, anyone can add and delete rows |
| `--virtual` | Loads 500 rows at once instead of 15 |
| `--force` | Replaces the file |

## In CI

```yaml
- uses: erlef/setup-beam@v1
  with: { otp-version: "27", elixir-version: "1.18" }
- run: git clone --depth 1 https://github.com/lynjsx/lyn-elixir ../lyn-elixir
- run: ../lyn-elixir/bin/lynx check --format=github
```
