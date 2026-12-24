# Project Structure and lyn.json

Every Lyn port (PHP, Go, Python, Ruby, and the rest) uses the same project layout and the same `lyn.json`
keys, so a Lyn app looks the same whatever language runs it. This page is the same in every port; only the
code-entry file and the namespace syntax change. In Lyn Elixir the code entry is `app/boot.exs`, and the
source folder has an Elixir module prefix (`App.Ui`).

## The layout

`lynx new my-app` creates:

```text
my-app/
├── lyn.json              the project's settings (below)
├── .env                  APP_ENV, APP_KEY (random), APP_NAME, DB settings; never committed
├── .gitignore            .env, the cache, database/*.sqlite
├── ui/
│   ├── pages/            pages: ui/pages/index.lynx is /, ui/pages/layout.lynx wraps them
│   └── components/       components the pages use
├── public/               static files (images, CSS, favicon), served as they are
├── database/
│   ├── app.sqlite        the default SQLite database (created on first use, gitignored)
│   └── migrations/       migrations, run in file-name order
├── app/                  server code in Elixir, with the bootstrap file: app/boot.exs
└── tests/                optional
```

The app has no `mix.exs`: `lynx` runs it. To use Lyn from a Mix project, see
[Getting Started](getting-started.md#install).

Other folders under `ui/` are yours: `ui/api/` for JSON endpoints, `ui/billing/` for a team's feature. Every
`.lynx` and `.lex` file under a source folder belongs to the project.

## File extensions

A source file ends in `.lynx` or in `.lex`: `card.lynx` and `card.lex` are the same kind of file. Use the one you like, or
both in one project; components, pages, layouts and hot reloading work across them. To switch, rename the files: nothing
in them changes, and addresses and module names stay the same (`ui/pages/about.lex` is still `/about`).

`"extension"` in lyn.json says which one the generators write (`lynx make:component`, `lynx make:page`, `lynx make:crud`, `lynx ui:add`, Studio's UI
kit). `lynx new my-app --ext=lex` starts an app with it. `card.lynx` beside `card.lex` is an error that names both files, and
so is a component that two files of a folder have; the generators replace or refuse the file that is there, whichever
extension it has.

## lyn.json

```json
{
    "name": "My app",
    "sources": { "ui": "App.Ui" },
    "pages": "ui/pages",
    "components": "ui/components",
    "extension": "lynx",
    "public": "public",
    "cache": ".lyn-cache",
    "navigation": "spa",
    "bootstrap": "app/boot.exs",
    "database": "database/app.sqlite",
    "migrations": "database/migrations",
    "port": 8080
}
```

Every key may be left out; the default is used then. `lynx new` writes them all so they are easy to find and
change. Paths are relative to the folder lyn.json is in (absolute paths work too).

A key with a wrong value is named once on the command line (or in the server's log) and its default is used:
the other keys still count. `lynx check` and `lynx cache` fail until it is right. Only a wrong `sources` or
`bootstrap` stops the app: without its bootstrap it would run without its sign-in and access rules. Keys Lyn
doesn't know are ignored, and one that looks like a misspelled one is named.

| Key | Meaning | Default |
| --- | --- | --- |
| `name` | The app's name: the title of pages without one, and of the Admin Console (`<name> Admin`) | `APP_NAME`, or the folder's name (`Lyn Admin`) |
| `sources` | The source folders and the module prefix each one maps to. A list (`["src"]`) names each prefix after its folder (`App.Src`) | `{"ui": "App.Ui"}` when a `ui/` folder exists |
| `pages` | The pages folder; `false` for none (`@route` endpoints still work) | `pages` (or `Pages`) in the first source folder |
| `components` | The components folder: where `lynx ui:add`, Studio's UI kit and the generators put components | `components` (or `Components`) in the first source folder |
| `extension` | What the generators name source files: `"lynx"` or `"lex"`. Files of both are always read | `"lynx"` |
| `public` | Static files, served as they are (never dotfiles) | `public/` if it exists |
| `cache` | Compiled files and the cache's data. Give it a folder of its own: `lynx clear` deletes nothing in one that holds something of the app | `.lyn-cache` |
| `navigation` | `"spa"`: links load the next page in the background and keep shared layouts alive; `"mpa"`: every link loads a whole page | `"spa"` |
| `bootstrap` | The code every entry point runs first: `.env`, the database, auth, context | none |
| `database` | The default SQLite database: used when the bootstrap connects no database. Opened on the first query | none |
| `migrations` | The migrations folder: `lynx migrate`, `lynx make:migration`, Studio's Migrations tab | `database/migrations` |
| `port` | The port `lynx serve` listens on unless `--port` is given | `8080` |

`"ssr"` is accepted as another name for `"mpa"`. `.env`'s `DB_DSN` (read by the bootstrap `lynx new` writes)
can name another SQLite file, such as one outside of the app's folder; `database` is the fallback.

Lyn Elixir has three keys more, for [`lynx start`](getting-started.md#production): `server` (with the `host` it
listens on), `middleware` and `admin`. `lynx start` listens on `--port`, or the variable `PORT`, or `port`.

## Folder names and case

The standard folders are lowercase: `ui/pages`, `ui/components`. A port may keep another case only where its
language has a hard rule that requires it.

**Lyn Elixir has no such rule.** Files have lowercase names with underscores as everywhere in Elixir, and the
component in them has the name in CamelCase: `ui/pages/index.lynx` has `def Index()`, and
`ui/components/price_tag.lynx` has `def PriceTag()`. A file needs no module of its own: Lyn makes the
name of its folder, so these are `App.Ui.Pages.Index` and `App.Ui.Components.PriceTag`.

Elixir modules in `app/` are ordinary `.ex` files (`app/models/post.ex` is `App.Models.Post`). `lynx` doesn't
compile them by itself: the bootstrap file loads them. The one `lynx new` writes loads all of `app/models/`.

## Compatibility

Projects made before this layout keep working unchanged:

- `ui/Pages` and `ui/Components` are still found when `pages` and `components` aren't set, and every key Lyn
  read before (`sources`, `cache`, `pages`, `public`, `navigation`, `bootstrap`, `middleware`, `admin`) means
  what it meant.
- `"server": { "port": 8080 }` still works, and prints one line: `"server.port" is now "port"`.
- Other ports read their old keys and folders too (for example COBOL's `src/`, Lua's `sourceDir`, Java's and
  OCaml's `title`, `data/`, `storage/`) and print one line naming the new key or folder.

`lynx new` only writes the standard layout.

## What `lynx new` writes

Every preset (`--minimal`, `--api`, `--saas`, and the default) writes the same base: `lyn.json` with every key
above, `.env` with a random `APP_KEY` that only you can read, `.gitignore`, `app/boot.exs`, `ui/pages/`, `ui/components/`, `public/`,
`database/migrations/` (empty folders get a `.gitkeep`). The presets differ in what is in them:

| Preset | ui/pages | ui/components | Other |
| --- | --- | --- | --- |
| default | layout, index, login, register, dashboard | counter | users migration, auth in the bootstrap |
| `--minimal` | layout, index | counter | no database code (`database` still works) |
| `--api` | (empty) | (empty) | `ui/api/` endpoints, items migration |
| `--saas` | default + projects, settings | counter | projects migration; everybody sees and changes only their own |

The app's name comes from its folder: `lynx new my-shop` names it "My Shop" in `lyn.json` and `.env`.

`lynx new` writes into a new or empty folder, or one where `git init` or `mix new`'s files are all there is. Those
stay as they are; `.gitignore` gets the lines it lacks.

## Upgrading an existing project

### From 0.5.0

- `lynx` refuses an option, a word or a command it doesn't know; it ignored unknown options. `lynx queue:work --config=...` was never read: name the app's folder.
- In a folder without an app, commands end with one line and exit code 1. `lynx check` said OK there.
- `lynx make:crud` makes a page for people who are signed in; it was open to everybody unless `--auth` was given. `--public` makes an open one. A page over the table with
  the accounts is for admins, from Studio too. Pages that are there stay as they are: look at yours, as those without `@auth` are open.
- `--fields` refuses a type that isn't known, which became `string`, and a name that a column can't have.
- A new migration's time is a second after the newest one's when that is later than now.
- In new apps the bootstrap file migrates only in a server, so that `lynx migrate:rollback` isn't undone by the next command. For the same in yours, put
  `if Lyn.Project.serving?(), do:` before its line with `Migrator.migrate()`. `lynx migrate` does the work then, and `lynx start` still migrates.
- A page without a title has the app's name. It was "Lyn App".

### To the standard layout

Nothing has to change. To use the standard layout:

1. Move the bootstrap file to `app/boot.exs`, and set `"bootstrap": "app/boot.exs"`. In it, the app's folder is
   `Path.expand("..", __DIR__)` now.
2. Rename `ui/Pages` to `ui/pages` and `ui/Components` to `ui/components`, if yours have capitals (the names of the
   components stay as they are). On a case-insensitive disk (macOS, Windows), rename in two steps with git:
   `git mv ui/Pages ui/pages-tmp && git mv ui/pages-tmp ui/pages`.
3. Add the keys you want: `name`, `components`, `database`, `migrations`, `port`. Move `"port"` out of `"server"`.
4. `"navigation": "ssr"` may become `"mpa"`; both work.

These commands and pages changed with the layout:

- `lynx make Shop/PriceTag` writes to the components folder: `ui/components/shop/price_tag.lynx`, and no longer
  `ui/shop/price_tag.lynx`.
- A new page or component gets the extension that `"extension"` in `lyn.json` says, `.lynx` without it. `lynx new` writes the key.
- `lynx make:crud` and Studio's CRUD tab use the pages and migrations folders of `lyn.json`.
- The Admin Console is named `<name> Admin`, unless `title` says otherwise.
- The Admin Console no longer shows a function without an address that no page calls just because it is named
  `admin_something`. Put `@admin` above it.

These rules became stricter. An app that relied on the old ones has to change something:

- A name in `LYN_ENV` or `APP_ENV` that Lyn doesn't know, such as `staging` or a misspelled `prodution`, counts as production, and the log
  says so once. It counted as development. If you develop with a name of your own, write `local`.
- `job_progress` and a job's live events say `The job failed`, while developing too. Studio, `Queue.failed/2` and the log have the reason.
- A page that `lynx make:crud` wrote before sends every column of its table to the browser, also those it doesn't show. If the table has
  passwords, tokens or roles, make the page again with `--force`, or add `Query.select(["id" | columns])` to the query of its list function.
- Such a page also rounds ids beyond 9007199254740991 in the browser, so that Edit and Delete could reach the row beside the chosen one.
  If your table has ids like that, make the page again: they are sent as text now.
- `<meta name="lyn-permissions">` is only in pages whose browser code calls `is_allowed`. The list was read from the database for every page.
  A script of your own that reads it needs a component on the page that asks.
- `require_login: false` in production needs a `guard` or an `ability`. With only `LYN_ADMIN_PASSWORD_HASH` or
  `authenticate`, nobody was asked for the password and everyone could come in: the console now answers everyone with
  403. Remove `require_login: false` to have people sign in.
- A role or group that doesn't exist can't be given any more: `Permissions.create_user_group`, `set_group_roles`,
  `assign_role_to_user` and the others raise an `ArgumentError` such as `Role #9 not found.`
- `lynx clear` (since 0.6.0) deletes nothing, and exits with 1, when the `cache` folder holds something of the app. With `"cache": "."` it
  deleted the app. In a folder that isn't named `.lyn-cache`, files that aren't Lyn's stay.
- `lynx check` and `lynx build` refuse an attribute that does nothing, such as `@atuh true`: the function below it was open to everyone.
- In production, source files are read when the app starts and not again. A file that changed on the server was used at once: restart now.
- A `.env` file that is there and can't be read counts as production until a setting says otherwise. A text in UTF-16 is read; the whole
  file was passed over.
- What an error says (its message, source, stack) is shown only to a visitor at the computer that the development server runs on.
  `lynx serve --host=0.0.0.0` and tunnels showed it to everyone. Others get a plain page, or JSON without details; the terminal has it.
- The numbers of live events begin at the clock's milliseconds instead of 1, and events are stored in the default connection (or the one
  that `Lyn.Live.use_connection/1` names) whichever connection wrote. Those of another connection were stored there, where no page read them.
- Files that end in `.lex` are source files as well. Move one that belongs to another tool out of the source folders.
- Two layouts, or two `NotFound` pages, in one folder are an error that names both files. One of them was used, without a word.
- The Admin Console is closed while the database with its accounts can't be read: pages answer 403 and its API 503, for the developer too.
  It could open without a sign-in then.
- A job runs in a process of its own: what the handler finds in the process dictionary of the worker is gone. A job whose worker ended at each
  attempt moves to the failed jobs instead of stopping the next worker as well.
- The server answers 400 to a request with two `Content-Length` or `Transfer-Encoding` headers, as it did for two `Host` headers, and
  to one with both, with another encoding than `chunked`, or with a length that isn't digits only (`+20`).
- An OAuth profile without an id is refused with an error. `user.id` was `""` then, so all such visitors were one user.
- `Lyn.Http.Outbound.request` looks a host name up and refuses one that leads to this machine or a private network. Name such a server of
  your own with `allow_hosts:`.
- A text with a value in it, such as `"C:\\#{name}"`, keeps all its backslashes: half of them were lost, and a value written as text
  (`\#{name}`) beside one that isn't was worked out all the same. Take out backslashes that were doubled to make up for it.
- On a model with soft deletes, `where(...) |> or_where(...)` leaves deleted rows out, for reading, changing and deleting. The second
  condition let them in.
- A name that stands twice in a pattern has to be the same value both times, in code for the browser too.
- An uploaded file keeps the line breaks at its end. All of them were removed.
- The rules `numeric` and `date` refuse a line break at the end of a value.
- A `HEAD` request gets no body, whatever the handler gives. A header set by hand that holds a line break is an error with status 500.
- `Response.redirect` refuses an address of another site, as `Page.redirect` did: it raises an `ArgumentError`. Where you mean
  one, say so: `Response.redirect("https://checkout.example/pay", external: true)`.
- `*/2` for the day of the month or the weekday counts: `0 3 */2 * *` ran every day. `Task.cron`, `daily_at` and the others don't raise for a
  time that can't be read: the task never runs, and is reported as failed.
- Locks of `without_overlapping` are kept for each project, not for all apps on the computer with a task of that name.
- A migration in Elixir that doesn't end with a map, or has no function for the direction, is an error with the file's name. It was noted as
  run, and undone, without doing anything.
- `CronExpression.next_run_date` gives `nil` for an expression that no day fits, such as `0 0 30 2 *`. It raised.
- `Message.header(m, "Bcc", ...)` and the other fields of a message do what `bcc/3` and the like do. Postmark, Mailgun and
  Resend get the whole message now, with its attachments, headers, `cc`, `bcc` and `reply_to`.
