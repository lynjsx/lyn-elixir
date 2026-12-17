# Phoenix and Plug

Lyn can live inside an application that you have. There are two ways, and you can mix them:

- **Islands**: one interactive Lyn component on a page that Phoenix or Plug renders.
- **Whole pages**: some addresses are answered by Lyn, the rest by your app.

Both need the same two parts: an app that is started once, and a plug that hands it requests.

## Set up

Add the dependency and a `lyn.json` to your project. `ui/` stands next to `lib/`:

```json
{
  "sources": { "ui": "MyApp.Ui" },
  "bootstrap": "app/boot.exs"
}
```

This plug starts Lyn and passes it what it should answer:

```elixir
# lib/my_app_web/lyn.ex
defmodule MyAppWeb.Lyn do
  @behaviour Plug

  # Addresses that Lyn answers, besides /_lyn
  @prefixes ["notes"]

  def start do
    app = Lyn.app("lyn.json")
    Lyn.Project.boot(app.project)
    Lyn.Auth.configure(current_user_resolver: fn -> Process.get(:lyn_host_user) end)
    :persistent_term.put(__MODULE__, app)
  end

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{path_info: [first | _]} = conn, _opts) when first == "_lyn" or first in @prefixes do
    {:ok, body, conn} = Plug.Conn.read_body(conn, length: 50_000_000)
    put_user(conn)

    conn
    |> Map.put(:body_raw, body)
    |> Lyn.Integration.Plug.call(app: :persistent_term.get(__MODULE__))
    |> Plug.Conn.halt()
  end

  def call(conn, _opts), do: conn

  # Lyn wants a map with string keys, or nil
  def put_user(conn) do
    case conn |> Plug.Conn.fetch_session() |> Plug.Conn.get_session(:user_id) do
      nil -> Process.delete(:lyn_host_user)
      id -> Process.put(:lyn_host_user, %{"id" => id, "role" => "member"})
    end
  end
end
```

Start it before your endpoint, in `lib/my_app/application.ex`:

```elixir
def start(_type, _args) do
  MyAppWeb.Lyn.start()
  Supervisor.start_link([MyAppWeb.Endpoint], strategy: :one_for_one, name: MyApp.Supervisor)
end
```

In `lib/my_app_web/endpoint.ex`, put the plug after the session and **before** `Plug.Parsers`, which would use up the body of the request. In a new Phoenix project the session comes last, so move it up:

```elixir
plug Plug.Session, @session_options
plug MyAppWeb.Lyn

plug Plug.Parsers,
  parsers: [:urlencoded, :multipart, :json],
  pass: ["*/*"],
  json_decoder: Phoenix.json_library()

plug MyAppWeb.Router
```

In a plain Plug router, put `plug MyAppWeb.Lyn` before `plug :match`.

`mix` compiles the modules in `lib/`. The files in `ui/` are compiled by Lyn when the app starts, and again when they change.

## Islands

Write a component:

```elixir
# ui/components/counter.lynx
def double(n :: integer) do
  n * 2
end

def Counter(start \\ 1) do
  n = state(start)
  <button class="counter" onClick={fn -> n = double(n) end}>{n}</button>
end
```

`Islands.render` gives its HTML, and `Islands.scripts` the scripts for all islands that were rendered before it. In a controller:

```elixir
def home(conn, _params) do
  Lyn.State.reset_request_state()
  MyAppWeb.Lyn.put_user(conn)

  counter = Lyn.Integration.Islands.render("Counter", %{"start" => 3})
  render(conn, :home, counter: counter, lyn_scripts: Lyn.Integration.Islands.scripts())
end
```

And in the template, with `raw`, since both are HTML already:

```html
<h1>Home</h1>
{raw(@counter)}
{raw(@lyn_scripts)}
```

- **Call `reset_request_state` first.** Lyn keeps the visitor and the list of islands in the process, and a server such as Bandit handles several requests in one process. Without it, the next visitor on the same connection may be taken for the last one.
- Call `scripts` once, after the last island. It is an empty string when no island needs a script.
- Props are a map with string keys.
- `context()` is shared between the islands of a page, and `live()` and `call()` work. `Page.title` and the like do nothing here.

Keep islands on pages that a controller renders. LiveView changes the page by itself and doesn't know about the elements an island makes.

## Whole pages

List the first part of their addresses in `@prefixes`. With `"notes"`, Lyn answers `/notes`, `/notes/new` and everything below:

```elixir
# ui/pages/notes/index.lynx
def Index() do
  Page.title("Notes")

  <main>
    <h1>Notes of user {Auth.id() || "nobody"}</h1>
    <a href="/" data-reload>Back to the shop</a>
  </main>
end
```

Links between Lyn's pages swap the page in place. A link to a page of Phoenix needs `data-reload`, or Lyn fetches it first, finds that it isn't one of its own, and loads it again.

Lyn's pages have [their own layout](pages.md#layouts), not that of Phoenix. To share a stylesheet, name its address in `Page.head`.

## Who is signed in

`current_user_resolver` tells Lyn who is asking. With the plug above, `Auth.user()`, `@auth` and `@permission` go by the user of your app, in islands' server functions too. Load more than the id in `put_user` if your functions need it.

Sign in and out with your app's own pages. While there is a resolver, `Auth.login` and `Auth.logout` don't last beyond the request.

Lyn has a session of its own, with its own cookie, for `Lyn.Auth.Session`. It doesn't see Phoenix's, nor the other way round.

## Database

Lyn's query builder has its own connection, to SQLite. To use your app's Ecto repository, call your context modules from server functions, and turn structs into maps for state:

```elixir
def list_products() do
  for p <- MyApp.Catalog.list_products(), do: %{"id" => p.id, "name" => p.name}
end
```

## What doesn't work through the adapter

`Lyn.Integration.Plug` hands over whole answers:

- `Response.sse` and hot reloading need an open connection. Reload the page by hand after a change. Don't call `App.hot` for an app inside Phoenix.
- Of several cookies in one answer, only the last is sent. `OAuth.handle_callback` with `Auth.login` needs two, so use your app's own sign-in.
- The body has to be in `conn.body_raw`, as in the plug above. The adapter doesn't read it: without it, every server function answers `Invalid JSON RPC body`.

## Common mistakes

| What you see | Why |
| --- | --- |
| `Invalid JSON RPC body` | `Plug.Parsers` runs before `MyAppWeb.Lyn` and took the body |
| `no session has been configured` or `cannot fetch session without a configured session plug` | `Plug.Session` has to come before `MyAppWeb.Lyn` |
| 404 for `/_lyn/lyn.js`, and buttons do nothing | The plug isn't in the endpoint, or comes after the router |
| The island's HTML shows as text | Use `raw` |
| `Unknown Lyn component <Counter>` | `MyAppWeb.Lyn.start()` didn't run, or the file isn't in a folder that `lyn.json` names |
