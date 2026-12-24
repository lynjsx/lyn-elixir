# Lyn Elixir

A web framework for Elixir. You write pages, components and the server functions they call in `.lynx` files: Elixir with markup in it. The server sends finished HTML, and JavaScript only for the parts that react to the visitor.

**[Lyn Elixir on lynjsx.com](https://lynjsx.com/elixir)** · [Guides](https://lynjsx.com/elixir/docs) · [Live demos](https://lynjsx.com/elixir/demo)

```elixir
# ui/pages/index.lynx
def list_notes() do
  db("notes") |> Query.order_by("id", "DESC") |> Query.limit(50) |> Query.get()
end

@rate_limit max: 30, decay: 60
def save_note(body :: string) do
  clean = validate!(%{"body" => body}, %{"body" => "required|min:2|max:140"})
  db("notes") |> Query.insert(clean)
  true
end

def Index() do
  notes = live("notes", list_notes())
  draft = state("")
  error = state("")
  Page.title("Notes (#{Enum.count(notes)})")

  add = fn e ->
    e.preventDefault()

    try do
      save_note(draft)
      draft = ""
      error = ""
    rescue
      e -> error = e.message
    end
  end

  <main>
    <form onSubmit={add}>
      <input value={draft} onInput={fn e -> draft = e.target.value end} />
      <button>Add</button>
      <small>{error}</small>
    </form>
    <ul>
      {Enum.map(notes, fn note -> <li key={note["id"]}>{note["body"]}</li> end)}
    </ul>
  </main>
end
```

- The list is in the HTML that arrives, so it is there at once and search engines see it.
- `save_note` runs on the server. The handler calls it as an ordinary function, without a route or a `fetch`.
- `live` updates the list for everyone who has the page open.
- A page without state ships none of its own JavaScript.

Version 0.6.0 is a preview: read [Limits](docs/limits.md) before you rely on it. Lyn also exists for [PHP, Rails, Python, Go and other languages](https://lynjsx.com).

## Quickstart

Lyn needs Elixir 1.18 with Erlang/OTP 27, or newer ones, a C compiler and the SQLite library with its headers. Ubuntu 24.04's own
Elixir is too old, so this takes it from elixir-lang.org:

```bash
# Ubuntu and Debian
sudo apt install git curl unzip build-essential libsqlite3-dev
curl -fsSO https://elixir-lang.org/install.sh
sh install.sh elixir@latest otp@latest
export PATH="$(ls -d ~/.elixir-install/installs/*/*/bin | paste -sd: -):$PATH"

# macOS
xcode-select --install
brew install elixir
```

The `export` line counts for this terminal; put it into `~/.profile` to keep it. There are no Hex packages to fetch, and no Node.js.

```bash
git clone https://github.com/lynjsx/lyn-elixir
cd lyn-elixir
mix compile
export PATH="$PWD/bin:$PATH"
cd ..

lynx new my-app
cd my-app
lynx serve
```

Open `http://127.0.0.1:8080`, and make an account at `/register`. [Getting Started](docs/getting-started.md) goes on from here, to production.

Or look at an example: `lynx serve lyn-elixir/examples/kanban`, from the folder with the clone.

| Example | Shows |
| --- | --- |
| `examples/kanban` | A board with drag and drop, uploads, jobs, permissions and an admin console |
| `examples/roster` | Shifts for a hospital: filters, live updates, an export in the background |
| `examples/coop` | A cooperative's accounts: forms, approvals, a JSON API |
| `examples/forum` | Questions and answers, with search and moderation |
| `examples/site` | A small shop with a shared cart, and a page without JavaScript of its own |
| `examples/board` | Components made of components |
| `examples/app.lynx` | One file |

## What is in it

| | |
| --- | --- |
| [Components](docs/components.md) | State, events, server functions, requests with progress, drag and drop |
| [Pages](docs/pages.md) | Addresses from files, layouts, navigation without full page loads |
| [Endpoints](docs/endpoints.md) | JSON, forms, webhooks, and validation |
| [Database](docs/database.md) | SQLite, a query builder, models, migrations |
| [Live data](docs/live.md) | Lists that update for everyone; Redis and Mercure for several servers |
| [Jobs and schedules](docs/queue-and-schedule.md) | A queue in your database, with progress, and cron |
| [Auth](docs/auth-and-middleware.md) | Sessions, tokens, OAuth, guards, middleware |
| [Admin console](docs/admin.md) | `/_lyn/admin`: your functions as tables, charts and forms, with roles and Permission Objects |
| [Uploads](docs/uploads-and-storage.md) and [mail](docs/mail.md) | Local disks and S3; SMTP, Resend, Postmark, Mailgun |
| [Studio](docs/studio.md) | `/_lyn/studio`: routes, the component graph, queries, database and requests while you work |
| [Hot reloading](docs/hot-reloading.md) | Changes show at once, and the page keeps its state |
| [Testing](docs/testing.md) | Requests, uploads, mail and jobs without a network |

It all works with Elixir's and Erlang's own libraries.

## Documentation

Start: [Getting Started](docs/getting-started.md) · [Snippets](docs/snippets.md) · [Command Line](docs/cli.md)

Pages: [Components](docs/components.md) · [Pages](docs/pages.md) · [Shared State](docs/context.md) · [Elixir in the Browser](docs/browser-stdlib.md) · [Ready-Made Components](docs/ui-components.md)

Server: [Endpoints](docs/endpoints.md) · [Database](docs/database.md) · [Caching](docs/cache.md) · [Uploads and Storage](docs/uploads-and-storage.md) · [Mail](docs/mail.md) · [Auth and Middleware](docs/auth-and-middleware.md) · [Admin and Permissions](docs/admin.md)

Background: [Live Data](docs/live.md) · [Jobs and Schedules](docs/queue-and-schedule.md) · [Microservices](docs/microservices.md) · [Phoenix and Plug](docs/phoenix-and-plug.md)

Tools: [Hot Reloading](docs/hot-reloading.md) · [Studio](docs/studio.md) · [Editors](docs/editors.md) · [Testing](docs/testing.md)

Before you go online: [Security](docs/security.md) · [Limits](docs/limits.md)

For AI assistants there is [llms.txt](llms.txt).

## Work on Lyn itself

```bash
mix test
node test/js/test_browser_js_runtime.mjs
node test/js/test_runtime_parts.mjs
```

`test/docs_test.exs` compiles the code in the guides and checks their links.

MIT licensed. Report security problems as [SECURITY.md](SECURITY.md) says.
