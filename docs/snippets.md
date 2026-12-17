# Snippets

Short answers to common tasks. Each block is a whole file: put it in `ui/pages/` and open it.

## A form with an error at each field

```elixir
# ui/pages/sign_up.lynx
def save_contact(name :: string, email :: string) do
  validate!(%{"name" => name, "email" => email}, %{"name" => "required|min:2", "email" => "required|email"})
  true
end

def SignUp() do
  name = state("")
  email = state("")
  errors = state(%{})
  done = state(false)

  submit = fn e ->
    e.preventDefault()

    try do
      save_contact(name, email)
      errors = %{}
      done = true
    rescue
      e -> errors = if e.status == 422, do: e.data["errors"], else: %{"email" => [e.message]}
    end
  end

  <form onSubmit={submit}>
    <input name="name" value={name} onInput={fn e -> name = e.target.value end} />
    <small>{List.first(errors["name"] || [])}</small>
    <input name="email" value={email} onInput={fn e -> email = e.target.value end} />
    <small>{List.first(errors["email"] || [])}</small>
    <button>Save</button>
    {if done, do: <p class="done">Thank you.</p>}
  </form>
end
```

## Search while typing

`call()` drops an answer when a newer request has started. The timer waits until the visitor pauses:

```elixir
# ui/pages/find_city.lynx
@route "/api/cities"
def cities(q :: string \\ "") do
  Enum.filter(["Berlin", "Bern", "Bergen", "Oslo"], fn c -> String.starts_with?(String.downcase(c), String.downcase(q)) end)
end

def FindCity() do
  text = state("")
  timer = state(0)
  {found, _, _, loading, search} = call("/api/cities?q=" <> URI.encode_www_form(text), initial: [], lazy: true)

  <div>
    <input value={text} onInput={fn e ->
      text = e.target.value
      clearTimeout(timer)
      timer = setTimeout(search, 250)
    end} />
    <ul style={if loading, do: "opacity:.5", else: ""}>
      {Enum.map(found, fn c -> <li key={c}>{c}</li> end)}
    </ul>
  </div>
end
```

## Ask before deleting

```elixir
# ui/pages/trash.lynx
def drop_note(id :: integer) do
  id
end

def Trash() do
  notes = state([%{"id" => 1, "title" => "Old list"}, %{"id" => 2, "title" => "Older list"}])

  <ul>
    {Enum.map(notes, fn note ->
      <li key={note["id"]}>
        {note["title"]}
        <button onClick={fn ->
          if confirm("Delete this note?") do
            drop_note(note["id"])
            notes = Enum.reject(notes, fn n -> n["id"] == note["id"] end)
          end
        end}>Delete</button>
      </li>
    end)}
  </ul>
end
```

## Show a change at once, and take it back if it fails

```elixir
# ui/pages/like.lynx
def set_like(on :: boolean) do
  if on, do: raise(RpcError.new("The server said no", 409)), else: on
end

def Like() do
  liked = state(false)
  message = state("")

  <p>
    <button aria-pressed={liked} onClick={fn ->
      before = liked
      liked = !liked

      try do
        set_like(liked)
      rescue
        e ->
          liked = before
          message = e.message
      end
    end}>{if liked, do: "Liked", else: "Like"}</button>
    <span>{message}</span>
  </p>
end
```

## Tabs that the address remembers

The tab is an argument of the page, so a link to it works. `shallow: true` changes the address without a request:

```elixir
# ui/pages/product.lynx
def Product(tab \\ "info") do
  current = state(tab)
  show = fn name -> current = name; navigate("/product?tab=" <> name, shallow: true, replace: true) end

  <main>
    <button aria-selected={current == "info"} onClick={fn -> show.("info") end}>Info</button>
    <button aria-selected={current == "reviews"} onClick={fn -> show.("reviews") end}>Reviews</button>
    <section>{if current == "info", do: "Holds 300 ml.", else: "Four stars."}</section>
  </main>
end
```

## A dialog that closes with Escape

The browser's own `<dialog>` does the work:

```elixir
# ui/pages/help.lynx
def Help() do
  <main>
    <button class="open" onClick={fn -> document.querySelector("#help").showModal(nil) end}>Help</button>
    <dialog id="help">
      <p>Press Escape to close.</p>
      <form method="dialog"><button>Close</button></form>
    </dialog>
  </main>
end
```

## A message after a redirect

```elixir
# ui/pages/settings.lynx
alias Lyn.Auth.Session

@route "/settings/save", method: :post
def save_settings(request :: Request) do
  Session.put("color", Request.input(request, "color", "gray"))
  Session.flash("notice", "Saved.")
  Response.redirect("/settings", 303)
end

def Settings() do
  notice = Session.get_flash("notice")

  <main>
    {if notice, do: <p class="notice">{notice}</p>}
    <form method="post" action="/settings/save">
      <input name="color" value={Session.get("color", "gray")} />
      <button>Save</button>
    </form>
  </main>
end
```

This form needs no JavaScript.

## Load more

```elixir
# ui/pages/feed.lynx
def more_items(after_id :: integer) do
  for id <- (after_id + 1)..(after_id + 3), do: %{"id" => id, "text" => "Item #{id}"}
end

def Feed() do
  items = state(more_items(0))

  <main>
    <ul>{Enum.map(items, fn i -> <li key={i["id"]}>{i["text"]}</li> end)}</ul>
    <button onClick={fn -> items = items ++ more_items(List.last(items)["id"]) end}>More</button>
  </main>
end
```

## A clock

```elixir
# ui/pages/clock.lynx
def Clock() do
  now = state("")
  <time onMount={fn _el -> setInterval(fn -> now = Date.new().toLocaleTimeString("en-GB") end, 1000) end}>{now}</time>
end
```

## A library that draws into an element

Load it in the head, and start it when the element is there:

```elixir
# ui/pages/sales.lynx
def Sales() do
  Page.head(~s(<script src="/chart.js"></script>))
  points = [3, 5, 4]

  <main>
    <div id="chart" onMount={fn el -> window.drawChart(el, points) end}></div>
  </main>
end
```

## Dates and prices

Format them on the server. A `defp` is fine for markup that doesn't change:

```elixir
# ui/pages/invoice.lynx
defp day(iso) do
  iso |> Date.from_iso8601!() |> Calendar.strftime("%d %B %Y")
end

def Invoice() do
  <p>Due {day("2026-12-31")}: EUR {number_format(1234.5, 2)}</p>
end
```

## A download

```elixir
# ui/pages/report.lynx
@route "/report.csv"
def report_csv() do
  rows = [["id", "name"], ["1", "Tea, green"]]
  csv = Enum.map_join(rows, "\r\n", fn row -> Enum.map_join(row, ",", fn v -> "\"" <> String.replace(v, "\"", "\"\"") <> "\"" end) end)
  Response.make(csv, "text/csv; charset=utf-8", 200, %{"Content-Disposition" => ~s(attachment; filename="report.csv")})
end

def Report() do
  <a href="/report.csv" data-reload>Download</a>
end
```

## A health check

It says that the app runs, and nothing about versions:

```elixir
# ui/pages/health.lynx
@route "/healthz"
def healthz() do
  %{"ok" => Db.select_one("SELECT 1 AS one")["one"] == 1}
end
```

## A sitemap

```elixir
# ui/pages/sitemap.lynx
@route "/sitemap.xml"
def sitemap() do
  urls = for slug <- ["mug", "tea"], do: "<url><loc>https://example.com/products/#{slug}</loc></url>"
  Response.make(~s(<?xml version="1.0"?><urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">#{Enum.join(urls)}</urlset>), "application/xml")
end
```

## Try it in the console

`iex` with Lyn loaded, in a Mix project:

```bash
iex -S mix
```

```elixir
Lyn.app("lyn.json")
Lyn.Db.table("users") |> Lyn.Db.Query.count()
```

## More

- A list that others change too: [Live Data](live.md)
- Upload with a progress bar: [Uploads](uploads-and-storage.md)
- Sign in, also with GitHub: [Auth](auth-and-middleware.md)
- Light and dark theme, kept on the server: [Shared State](context.md#set-it-on-the-server)
- Export in the background: [Jobs](queue-and-schedule.md#show-progress)
