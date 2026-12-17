# Command Line

`bin/lynx` runs everything. Most commands take the app's folder as their last argument, and use the current folder without one:

```bash
lynx serve                 # the app in this folder
lynx serve examples/site   # another one
```

Run commands inside the app's folder when the app has relative paths in its settings: they count from where you are.

| Command | Does |
| --- | --- |
| [`new <folder>`](#new) | Makes an app |
| [`serve`](#serve) | Starts the development server |
| [`check`](#check) | Finds mistakes in markup and syntax |
| [`list`](#list) | Shows pages, endpoints, components and server functions |
| [`cache`, `clear`](#cache-and-clear) | Compiles everything once; removes compiled files |
| [`compile`, `build`](#compile-and-build) | Shows what a file compiles to; makes one static page |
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
| `--split` | | Prints the services it finds. It doesn't start them |

It is a server for development: error pages show your code. In production use a [script of your own](getting-started.md#production).

A port that is taken stops it with `no match of right hand side value: {:error, :eaddrinuse}`.

## check

```bash
lynx check
```

```text
OK: 12 .lynx file(s) checked, 0 problems.
```

With `--format=github`, GitHub Actions shows each mistake at its line. `--format=json` is for other programs. The exit code is 1 when there is a mistake.

It finds unclosed tags, forbidden attributes and Elixir syntax errors outside of markup. It doesn't find misspelled names, since it doesn't run the Elixir compiler, and not a syntax error inside `{...}`.
`lynx cache` catches the first of these.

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

This compiles every file in full and exits with 1 if one fails, so it is a good step for CI. The server compiles files when it starts, whether you ran this or not.

`lynx clear` removes the folder `.lyn-cache`. It is safe at any time.

## compile and build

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

`lynx build page.lynx --out=dist --title="Hello"` renders the last component of one file, or `--root=Name`, to `dist/index.html` with the script beside it. Server functions don't work there, as there is no server.
Given a folder, `build` only writes the browser script `lyn.js`.

## make

| Command | Makes |
| --- | --- |
| `lynx make Shop/PriceTag` | `ui/shop/price_tag.lynx`. With `--island`, one with state |
| `lynx make:model Note --migration` | `app/models/note.ex`, and a migration for its table |
| `lynx make:migration create_notes_table` | `database/migrations/<time>_create_notes_table.exs` |
| `lynx make:crud Note` | `ui/pages/notes.lynx`: a page to search, add and delete rows |

A folder at the end names another app: `lynx make:model Note ../shop`.

`make:crud` reads the columns of the table, so migrate first. Its page edits the first column only: it is a start, not a finished screen.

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
- run: ../lyn-elixir/bin/lynx cache
```
