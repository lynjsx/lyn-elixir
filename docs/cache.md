# Caching

```elixir
# ui/pages/stats.lynx
def stats() do
  Cache.remember("stats", 60, fn ->
    %{"orders" => db("orders") |> Query.count()}
  end)
end

def Stats() do
  <p>{stats()["orders"]} orders</p>
end
```

The function runs once, and its answer is used for 60 seconds. When many visitors ask at the same moment, one of them works it out and the others wait for it.

| Function | |
| --- | --- |
| `Cache.remember(key, seconds, fn -> ... end)` | The kept value, or a new one. `nil` for the seconds keeps it until it is forgotten |
| `Cache.get(key, default)`, `Cache.put(key, value, seconds)` | |
| `Cache.forget(key)` | Call it where the data changes, if a minute is too long to wait |
| `Cache.has?(key)`, `Cache.ttl(key)` | Whether it is there, and for how many seconds more |
| `Cache.flush()` | Empties it |

In plain `.ex` files the name is `Lyn.Cache`.

- Put what belongs to one visitor under a key with their id: `"cart:#{Auth.id()}"`. Otherwise one visitor sees what another one gets.
- Values are kept as JSON. Maps come back with text as keys, and atoms as text. A value that isn't JSON, such as a date, raises.
- When the function raises, nothing is kept.

## Where values are kept

In memory, unless you say otherwise in `.env` or in the bootstrap file:

| `CACHE_STORE` | In the bootstrap file | |
| --- | --- | --- |
| `memory` | `Lyn.Cache.use_memory(max_entries: 10_000)` | Fastest. Gone after a restart, and each server has its own. The oldest go when it is full |
| `file` | `Lyn.Cache.use_files("storage/cache")` | Stays. For several processes on one computer. `CACHE_PATH` names another folder |
| `redis` | `Lyn.Cache.use_redis("redis://:secret@10.0.0.5:6379/0", prefix: "shop:cache:")` | For several servers. The address comes from `REDIS_URL`, the prefix from `CACHE_PREFIX` |

`rediss://` is Redis over TLS. When Redis can't be reached, the app goes on without a cache, and the log says so once a minute.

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

`.lyn-cache/` holds the Elixir code made from your `.lynx` files, for you to read. Deleting it does no harm, and `lynx cache` doesn't make the server start faster: see [CLI](cli.md#cache-and-clear). What [`lynx build`](cli.md#build) makes does.
