# Command Line

`bin/lynx` runs everything, also by a link to it. Most commands take the app's folder as their last argument. Without one they work on the app you are in, from any of its folders:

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
| [`make:page`, `make:component`, `make:model`, `make:migration`, `make:crud`](#make) | Makes files |
| [`ui:list`, `ui:add`, `ui:export`, `ui:install`](ui-components.md) | Ready-made components |
| [`migrate`, `migrate:status`, `migrate:rollback`](database.md#migrations) | Tables |
| [`queue:work`, `queue:status`, `queue:failed`, `queue:retry`](queue-and-schedule.md#the-worker) | Jobs |
| [`schedule:work`, `schedule:run`, `schedule:list`](queue-and-schedule.md#schedules) | Work that repeats |
| [`split:plan`, `service:keygen`](microservices.md) | Services |
| [`lsp`](editors.md) | The language server, for editors |
| `version`, `help` | The versions of Lyn, Elixir and Erlang; a summary |

Options are written `--port=4000` or `--port 4000`. `lynx check --help` shows what one command takes. A command that fails exits with 1.

A word or an option that a command doesn't know stops it before it does anything:

```text
Unknown option --blog for lynx new: there are --minimal, --api, --saas, --preset, --ext (see `lynx help`)
```

So does a folder without an app: `There is no lyn.json in /srv/tmp or above: lynx new my-app makes an app`.

## new

```bash
lynx new my-app            # or --minimal, --api, --saas
lynx new my-app --ext=lex  # its source files end in .lex, not in .lynx
```

See [Project Structure](project-structure.md#what-lynx-new-writes) for what each makes, and [Getting Started](getting-started.md#a-new-app) for the steps after it. The folder has to be new or empty; what `git init` and `mix new` put there may stay.

## serve

```bash
lynx serve --host=0.0.0.0 --port=4000
```

| Option | Default | |
| --- | --- | --- |
| `--host` | `127.0.0.1` | `0.0.0.0` lets other machines in. An IP address, or `localhost` |
| `--port` | `port` of `lyn.json`, or `8080` | |
| `--no-hot` | | No hot reloading, Studio or admin console |
| `--root=Name` | `App`, or the last one | With a single file: the component to show |
| `--service=name` | none | Be this service: see [Microservices](microservices.md) |
| `--split`, `--replicas=2` | | Start every [service](microservices.md#run-them) as well, each that many times |

It is a server for development: on this computer, error pages show your code and the stack. Visitors from elsewhere get a plain page, and the terminal has the error. In production use [`lynx start`](#start): `lynx serve` refuses to run there with hot reloading.

`Port 8080 is in use. Choose another one with --port` stops it when something else listens there.

## check

```bash
lynx check
```

```text
OK: 12 source file(s) checked, 0 problems.
```

With `--format=github`, GitHub Actions shows each mistake at its line. `--format=json` is for other programs. The exit code is 1 when there is a mistake.

Keys of `lyn.json` with a wrong value count as mistakes too. It finds unclosed tags, forbidden attributes, syntax errors, variables, functions and modules that don't exist, and attributes that do nothing, such as a misspelled `@atuh`:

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

This compiles every file in full and exits with 1 if one fails or a key of `lyn.json` is wrong, and runs nothing of the app. The server compiles files when it starts, whether you ran this or not.

`lynx clear` removes the folder `.lyn-cache`. It is safe at any time. When `lyn.json` names another folder as `cache`, only Lyn's own files in it go; one that holds something of the app (`"."`, `"ui"`, `"public"`) is refused with exit code 1.

## start

```bash
lynx start --port=8080
```

Runs the project in production, with the middleware and the admin console of `lyn.json`: see [Production](getting-started.md#production). Options are `--host` and `--port`; without them it uses the variable `PORT`, then `port` and the `host` of `server` in `lyn.json`, then `127.0.0.1:8080`.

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
| `lynx make:page about_us` | `ui/pages/about_us.lynx`, at `/about-us`. `users/[id]` makes `ui/pages/users/show.lynx`, at `/users/{id}` |
| `lynx make:component Shop/PriceTag` | `ui/components/shop/price_tag.lynx`. With `--island`, one with state. `lynx make` is the same |
| `lynx make:model Note --migration` | `app/models/note.ex`, and a migration for its table |
| `lynx make:migration create_notes_table` | `database/migrations/<time>_create_notes_table.exs` |
| `lynx make:crud Note` | `ui/pages/notes.lynx`: a page to search, sort, add, edit and delete rows, and a migration when there is no such table yet |

A migration's time is in UTC, and later than that of every migration there, so that they run in the order they were made.

They go to the folders that `lyn.json` names: `components`, `pages` and `migrations`. A file that is there stays. With `"extension": "lex"` in `lyn.json` source files end in `.lex`: see [File extensions](project-structure.md#file-extensions).

A folder at the end names another app: `lynx make:model Note ../shop`.

`make:crud` takes a table that is there as it is, with its columns, and the name may be singular or plural (`Person` finds the table `person` or `persons`). For a new one it writes a migration by `--fields`, and you run `lynx migrate`. The table needs a column `id`. The page validates what is typed by the types of the columns; change it as you like, it is your file. Columns that hold secrets by their names (`password_hash`, `remember_token`) or decide who may do what (`role`, `is_admin`, `permissions`) are left out, and a comment in the page names them; `--fields` can name them.

**Make pages again that a version before 0.4.2 wrote** (`--force`, with the same options), or add `Query.select(["id", "name"])` to the query of their `list_` function. They send
every column of the table to the browser, also a password's hash that the page doesn't show, and delete the wrong row when ids are larger than 9007199254740991.

| Option of `make:crud` | |
| --- | --- |
| `--fields=title:string,price:float:nullable` | The columns, when there is no table yet: `string`, `text`, `int`, `float`, `bool` or `email`. All are required, except with `:nullable`. Other types and endings are refused |
| `--public` | Leaves `@auth` out: everybody who reaches the app can read, change and delete the rows |
| `--auth` | For people who are signed in. That is so without it, too |
| `--virtual` | One long list to scroll, of the first 1000 rows, instead of pages |
| `--force` | Replaces the file |

The page and its functions have `@auth`, and a page over the table with the accounts has `@auth "admin"`. The command prints who may open the page and how to become one of them,
such as `UPDATE users SET role = 'admin' WHERE email = 'you@example.com'` in Studio's SQL runner. In an app without a page `/login` it says so.

## In CI

```yaml
- uses: erlef/setup-beam@v1
  with: { otp-version: "27", elixir-version: "1.18" }
- run: git clone --depth 1 https://github.com/lynjsx/lyn-elixir ../lyn-elixir
- run: ../lyn-elixir/bin/lynx check --format=github
```
