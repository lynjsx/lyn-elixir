# Testing

`AppTester` sends requests to your app without a network or a browser: they go straight into Lyn. It works with ExUnit, in a Mix project that has `:lyn` as a dependency.

```elixir
# test/notes_test.exs
defmodule MyApp.NotesTest do
  use ExUnit.Case, async: false

  alias Lyn.Db
  alias Lyn.Testing.{AppTester, TestResponse}

  setup_all do
    app = Lyn.app("lyn.json")
    {:ok, client: AppTester.new(app)}
  end

  setup do
    Db.table("notes") |> Db.Query.delete()
    :ok
  end

  test "shows the notes", %{client: client} do
    Db.table("notes") |> Db.Query.insert(%{"title" => "Buy tea"})

    client
    |> AppTester.get("/")
    |> TestResponse.assert_ok!()
    |> TestResponse.assert_see!("Buy tea")
  end

  test "refuses an empty title", %{client: client} do
    response = AppTester.post(client, "/api/notes", %{"title" => ""})

    TestResponse.assert_status!(response, 422)
    assert TestResponse.json(response)["errors"]["title"] == ["The title field is required."]
  end
end
```

```bash
mix test
```

Use `async: false`. Lyn keeps its settings, sessions and connections for the whole node, so tests that run side by side would disturb each other.

## A database for tests

Let the bootstrap file choose one, and start it empty:

```elixir
# app/boot.exs
dsn = if Mix.env() == :test, do: "sqlite::memory:", else: "sqlite:" <> Path.expand("../database/app.sqlite", __DIR__)

Lyn.Db.connect(dsn)
Lyn.Db.Migrator.new(Path.expand("../database/migrations", __DIR__)) |> Lyn.Db.Migrator.migrate()
```

`Mix.env()` exists in a Mix project only. With the `lynx` command, use a variable of your own.

## Requests

| Function | |
| --- | --- |
| `get(client, "/notes?page=2")`, `delete(client, path)` | |
| `post(client, path, map)`, `put`, `patch` | Sends JSON. Text is sent as it is, for which you set the header: `post(client, path, "a=1", %{"content-type" => "application/x-www-form-urlencoded"})` |
| `rpc(client, "App.Ui.Pages.save_note", ["Buy tea"])` | Calls a server function by its full name, as the browser does |
| `post_multipart(client, path, fields, files)` | See [Uploads](#uploads) |
| `live(client, ["tasks"], since)` | Asks for the news of [channels](live.md), as a page does. See [Live data](#live-data) |
| `with_header(client, name, value)`, `with_cookie`, `with_ip` | A client that sends these from now on |
| `acting_as(client, user)` | Signed in as that user |

Each function returns a new client or a response: `client` itself doesn't change. Cookies from an answer aren't kept. To test signing in, take them from `TestResponse.cookies(response)`.

## Responses

| Function | Fails unless |
| --- | --- |
| `assert_ok!(r)`, `assert_status!(r, 404)` | the status fits |
| `assert_see!(r, text)`, `assert_dont_see!(r, text)` | the body has, or hasn't, this text |
| `assert_header!(r, name, value)` | the header is there, with that value if you give one |
| `assert_redirect!(r, "/login")` | it redirects there |
| `assert_json!(r, %{"title" => "Buy tea"})` | the JSON has these keys with these values |

They return the response, so that you can chain them. `status(r)`, `body(r)`, `json(r)`, `header(r, name)` and `cookies(r)` read it.

The body is HTML as sent, so text is escaped: look for `Tea &amp; Cake`.

## Signed in

```elixir
ada = Lyn.Db.table("users") |> Lyn.Db.Query.where("email", "ada@example.com") |> Lyn.Db.Query.first()

client
|> AppTester.acting_as(ada)
|> AppTester.get("/account")
|> TestResponse.assert_see!("Hello Ada")

client |> AppTester.get("/account") |> TestResponse.assert_redirect!("/login")
```

Guests don't appear in `lynx list`, so test that each guarded function is guarded:

```elixir
for name <- ["App.Ui.Pages.change_name", "App.Ui.Pages.delete_account"] do
  client |> AppTester.rpc(name, []) |> TestResponse.status()
end
```

Arguments are checked before guards: call with the right number of arguments to get a 401 rather than a 400.

## Uploads

```elixir
alias Lyn.Http.UploadedFile

Lyn.Storage.fake()
file = UploadedFile.fake("cat.png", <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>>, "image/png")

client
|> AppTester.post_multipart("/api/photos", %{"title" => "Cat"}, %{"file" => file})
|> TestResponse.assert_ok!()

[_path] = Lyn.Storage.list("photos")
```

`Storage.fake()` uses a temporary folder for the disk `local`.

## Live data

```elixir
before = client |> AppTester.live(["tasks"]) |> TestResponse.json()
client |> AppTester.acting_as(ada) |> AppTester.rpc("App.Ui.Pages.add_task", ["Buy tea"])

news = client |> AppTester.live(["tasks"], before["cursor"]) |> TestResponse.json()
[%{"channel" => "tasks", "event" => "insert"}] = news["events"]

client |> AppTester.live(["inbox:1"]) |> TestResponse.assert_status!(403)
```

The last line tests who may listen.

## Mail, jobs and time

```elixir
Lyn.Mail.Mailer.fake()
Lyn.Queue.work("default,mail", stop_when_empty: true)
Lyn.Mail.Mailer.assert_sent(fn message -> message.subject == "Welcome" end)
```

`Queue.work(..., stop_when_empty: true)` does all waiting jobs in the test's own process. Set `Lyn.Queue.set_backoff_base(0)` to try failed ones again at once.

`Lyn.Permissions.grant(["notes.edit"])` gives permissions to everyone until `Lyn.Permissions.clear_grant()`.

Functions that call other services through Lyn take a `sender` or an `http_sender`: a function that gets the request and returns `{:ok, %{status: 200, headers: %{}, body: "{}"}}`.

## One component

```elixir
Lyn.compile_and_load!(File.read!("ui/components/price_tag.lynx"), file: "price_tag.lynx")
html = Lyn.render("PriceTag", %{"amount" => 12.5})
true = html =~ "EUR 12.50"
```

When the app was started with `Lyn.app`, its components are compiled at the first request, and `Lyn.render` finds them after that.

## In a browser

What happens after a click needs a browser. Lyn has no driver for one: use Wallaby or Playwright, against a server that the test starts:

```elixir
{:ok, server} = Lyn.Http.Server.start(Lyn.app("lyn.json"), port: 0)
url = "http://127.0.0.1:#{server.port}/"
# ... drive the browser at url ...
Lyn.Http.Server.stop(server)
```

Port `0` picks a free one.

## Check the files

`lynx check` in CI finds mistakes before any test: see [CLI](cli.md#in-ci).
