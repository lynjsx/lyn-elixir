# Caching

Lyn Elixir has no cache of its own, unlike some of Lyn's other versions. On the BEAM you need little for one: this page shows a small cache in memory, and how to let browsers keep answers.

## Keep a value in memory

ETS is the table store of Erlang. This module keeps values in it for a time:

```elixir
# app/cache.ex
defmodule MyApp.Cache do
  @table :my_app_cache

  def start do
    if :ets.whereis(@table) == :undefined, do: :ets.new(@table, [:named_table, :public, read_concurrency: true])
    :ok
  end

  def remember(key, seconds, fun) do
    now = System.monotonic_time(:second)

    case :ets.lookup(@table, key) do
      [{^key, value, until}] when until > now ->
        value

      _ ->
        value = fun.()
        :ets.insert(@table, {key, value, now + seconds})
        value
    end
  end

  def forget(key), do: :ets.delete(@table, key)
end
```

An ETS table belongs to the process that makes it, and goes when that process ends. The bootstrap file runs in the process that starts the server, which stays, so make it there:

```elixir
# app/boot.exs
Code.compile_file(Path.join(__DIR__, "cache.ex"))
MyApp.Cache.start()
```

In a supervised application, make it in your `Application.start/2`.

Use it for what is slow to work out and the same for everyone:

```elixir
# ui/pages/stats.lynx
def stats() do
  MyApp.Cache.remember("stats", 60, fn ->
    %{"orders" => db("orders") |> Query.count()}
  end)
end

def Stats() do
  <p>{stats()["orders"]} orders</p>
end
```

- Put what belongs to one visitor under a key with their id: `"cart:#{Auth.id()}"`.
- Call `MyApp.Cache.forget("stats")` where the data changes, if a minute is too long to wait.
- The table grows with the number of keys, as nothing removes old ones. For keys that come from visitors, use a library such as Cachex.
- Two requests that miss at the same time both do the work.

Each node of a cluster has its own table. For a shared cache, use a Redis library in a Mix project. (`Lyn.Live` can talk to Redis, but only for [live data](live.md#more-than-one-server).)

## Values that hardly change

`:persistent_term` is faster to read than ETS and slow to change. It suits settings that are read in every request:

```elixir
:persistent_term.put({MyApp, :countries}, ["DE", "FR", "NL"])
:persistent_term.get({MyApp, :countries})
```

## Once for each request

A function that several components call runs several times. Keep its answer with [`Context`](context.md#set-it-on-the-server): what `Context.define` names is worked out once for a request.

```elixir
Lyn.Context.define("menu", fn -> Lyn.Db.table("pages") |> Lyn.Db.Query.get() end, server_only: true)
```

Read it with `Context.get("menu")`.

## Let the browser keep it

JSON answers say `Cache-Control: no-store`. Change that for answers that may be used again:

```elixir
@route "/api/countries"
def countries() do
  Response.json(["DE", "FR", "NL"], 200, %{"Cache-Control" => "public, max-age=3600"})
end
```

`public` lets a CDN keep it as well. Use it only for what everyone may see; `private, max-age=60` is for one visitor.

Save a download by sending a version, and nothing when the browser has it already:

```elixir
@route "/api/prices"
def prices(request :: Request) do
  version = db("prices") |> Query.order_by("updated_at", "DESC") |> Query.value("updated_at")
  etag = ~s("#{version}")

  if Request.header(request, "if-none-match") == etag do
    Response.new(304, %{"ETag" => etag}, "")
  else
    Response.json(db("prices") |> Query.get(), 200, %{"ETag" => etag, "Cache-Control" => "no-cache"})
  end
end
```

What Lyn sends by itself:

| | `Cache-Control` |
| --- | --- |
| Files in `public/` | `public, max-age=3600` |
| Lyn's browser script | A year: its address changes with its content |
| Pages | None, so browsers ask each time |
| JSON | `no-store` |

## Compiled files

`.lyn-cache/` holds the Elixir code made from your `.lynx` files, for you to read. Deleting it does no harm, and `lynx cache` doesn't make the server start faster: see [CLI](cli.md#cache-and-clear).
