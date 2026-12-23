# Live Data

`live()` is state that the server can change. When somebody adds a row, everyone who has the list open sees it.

```elixir
# ui/pages/tasks.lynx
def list_tasks() do
  db("tasks") |> Query.order_by("id", "DESC") |> Query.limit(50) |> Query.get()
end

def add_task(title :: string) do
  clean = validate!(%{"title" => title}, %{"title" => "required|max:120"})
  db("tasks") |> Query.insert(clean)
  true
end

def Tasks() do
  tasks = live("tasks", list_tasks())
  title = state("")

  <main>
    <form onSubmit={fn e -> e.preventDefault(); add_task(title); title = "" end}>
      <input value={title} onInput={fn e -> title = e.target.value end} />
    </form>
    <ul>{Enum.map(tasks, fn t -> <li key={t["id"]}>{t["title"]}</li> end)}</ul>
  </main>
end
```

It needs one line in the bootstrap file, which says who may listen:

```elixir
Lyn.Live.channel("tasks", fn _user -> true end)
```

## How it works

A **channel** is a name that browsers listen to. `Lyn.Live.channel("tasks", ...)` also watches the table `tasks`: every `insert`, `update` and `delete` of the
[query builder](database.md#write) and of models puts a note in the channel.

The browser asks the server for new notes. When there is one, it calls the function in `live()` again, `list_tasks()` here, with the same arguments, and shows what comes back.

So:

- Give `live()` a call to a server function of this file or of an [aliased one](components.md#functions-in-another-file). It is called over the network like any other, so its guards count.
- Changes made with SQL of your own (`Db.statement`) aren't noticed. Announce them: `Live.publish("tasks")`.
- A channel with another name than its table works too. Watch the table yourself: `Lyn.Live.watch("tasks")` puts its changes in the channel `tasks`, and a function chooses others:

```elixir
Lyn.Live.channel("board:{id}", fn user, id -> user != nil and MyApp.Boards.member?(user["id"], id) end)
Lyn.Live.watch("tasks", fn _table, _action, context -> "board:#{context["where"]["board_id"]}" end)
```

### How fast

At once. The browser asks a first time after a second, and the server then keeps one answer open, over which it sends each note as it comes. Notes from another process or server take up to a second.

When there is no place for an open answer, the browser asks: after a second, then after two, four and eight seconds while nothing happens, and from one second again when something does. It stops while its tab is hidden. Tabs of one browser share what they hear.

All `live()` values on a page share one request, and an answer without news is an empty 304.

## Who may listen

A channel that nobody declared is refused, for everyone. The function gets the user (`nil` for guests) and must return `true` itself:

```elixir
Lyn.Live.channel("announcements", fn _user -> true end)
Lyn.Live.channel("orders", fn user -> user != nil and user["role"] == "staff" end)
Lyn.Live.channel("inbox:{user_id}", fn user, user_id -> user != nil and to_string(user["id"]) == user_id end)
```

`{user_id}` matches one part of a name, up to the next `:` or `/`. Parts arrive as text.

[Studio](studio.md#activity-what-the-app-does-when-nobody-looks) lists the channels and the newest events, and sends one by hand.

The channel's name can be worked out on the server:

```elixir
def my_messages() do
  db("messages") |> Query.where("user_id", Auth.id()) |> Query.get()
end

def Inbox() do
  messages = live("inbox:#{Auth.id()}", my_messages())
  <p>{Enum.count(messages)} messages</p>
end

def send_message(user_id :: integer, text :: string) do
  db("messages") |> Query.insert(%{"user_id" => user_id, "text" => text})
  Live.publish("inbox:#{user_id}")
  true
end
```

Notes about tables only say what happened and the row's id, never its contents. What a visitor sees is what the server function gives them.

> When one channel on a page is refused, the whole request is, and nothing on that page updates. `Forbidden channel: orders` in the browser's network tab names it.

Lyn asks this function again before it sends a note over an open answer, and every 15 seconds. Who signs out, or loses a role, hears nothing more.

### Open answers

```elixir
Lyn.Live.push(per_address: 100, total: 5_000)
```

| Option | Default | |
| --- | --- | --- |
| `per_browser` | `1` | Open answers for one session. A second tab asks, and shares what the first one hears |
| `per_address` | `50` | For one address. An office or a phone network can have many people behind one |
| `total` | `1000` | For this server |
| `idle` | `600` | Seconds without a note after which an answer ends. The browser asks, and gets a new one |
| `max_age` | `3600` | Seconds after which it ends in any case |
| `check` | `15` | Seconds between two looks at who the visitor is |
| `every` | `1.0` | Seconds between two looks for notes of other processes |

`Lyn.Live.push(false)` turns it off. An address counts as one visitor behind a proxy that isn't in [`LYN_TRUSTED_PROXIES`](security.md#behind-a-proxy). The proxy must not collect the answer before it passes it on: in nginx, `proxy_buffering off` for `/_lyn/live`.

## Without a name

`live(list_tasks())` finds the tables that the function reads, and listens to those. Each still needs its `Lyn.Live.channel`.

When the function looks up one row by its id, and you declared a channel for single rows, it listens to that row only:

```elixir
Lyn.Live.channel("tasks:{id}", fn _user, _id -> true end)
```

## Send the value itself

With something other than a server function, `live()` takes its new value from the note:

```elixir
def Status() do
  status = live("status", %{"text" => "All systems go"})
  <p class="status">{status["text"]}</p>
end

def set_status(text :: string) do
  Live.publish("status", %{"text" => text})
end
```

Everyone who may listen to the channel can read what you publish. Don't do this with a channel that also watches a table: the browser would show the note about the table instead of your value.

## Progress of a job

`live("job:#{id}", job_progress(id))` follows a background job. See [Jobs and Schedules](queue-and-schedule.md#show-progress).

## Transactions and more than one database

A note about a write in a transaction is sent when the transaction is committed, and never when it is rolled back. `Live.publish` in a transaction waits for its end too; with Redis or
Mercure it sends at once.

Notes are kept in the default database, whichever connection wrote the row. Name another one in the bootstrap file, for example one that isn't in your backups:

```elixir
Lyn.Db.register("sqlite:data/events.sqlite", name: "events")
Lyn.Live.use_connection("events")
```

A write is never failed by its note: one that can't be stored or sent is a warning in the log.

## More than one server

Notes are kept for an hour in the table `_lyn_live_events` of your database, so every process that uses the same database file hears them. Without a shared database, use Redis:

```elixir
Lyn.Live.use_redis("redis://:secret@10.0.0.5:6379/0", prefix: "shop:live")
```

`rediss://` is Redis over TLS. Each server looks in Redis once a second and sends the notes to its own browsers.

With a [Mercure](https://mercure.rocks) hub, the hub holds the open connections instead of your server:

```elixir
Lyn.Live.use_mercure("https://hub.example.com/.well-known/mercure", Lyn.Config.Env.require!("MERCURE_KEY"))
```

## The address behind it

`GET /_lyn/live?channels=tasks,announcements&since=1797535170112` is what browsers ask, with up to 32 channels:

```json
{
  "cursor": 1797535175301,
  "events": [
    { "id": 1797535175301, "channel": "tasks", "event": "insert", "payload": { "table": "tasks", "action": "insert", "rows": 1 }, "createdAt": 1797535175 }
  ]
}
```

Send the answer's `cursor` as `since` next time. Numbers begin at the clock's milliseconds and only go up, also when the database or Redis starts empty, so pages that are open miss nothing. With `stream=1` the answer stays open and has the form of server-sent events, for an `EventSource`. Who missed more than about a thousand events gets those and then the newest one of each channel. When there is no place for it, the status is 429.

## Common mistakes

| What you see | Why |
| --- | --- |
| Nothing updates, and `/_lyn/live` answers 403 | The channel isn't declared in the bootstrap file, or its function didn't return `true`. `user && user["id"] == 1` returns `nil` for guests, which is fine, but a row isn't `true` |
| The list turns into something else after a change | `live()` didn't get a plain call to a server function: `live("tasks", db("tasks") \|> Query.get())`. Put the query in a function |
| Changes show after some seconds, not at once | There was no place for an open answer, or a proxy collects it: see [Open answers](#open-answers) |
| Changes by a worker or a script don't show | That process didn't run the bootstrap file, so it doesn't watch the table |
