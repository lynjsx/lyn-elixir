# Realtime `live()` Updates & Native BEAM SSE

## Deny-by-Default Channels (H-19)

All `live()` channels are denied by default until registered with an authorization guard returning strict `true`:

```elixir
# bootstrap.exs
Lyn.Live.channel("tasks", fn _user -> true end)
Lyn.Live.channel("user:{id}", fn user, id -> user != nil and to_string(user["id"]) == id end)
```

## Reactive Component Usage

```elixir
def TaskBoard() do
  tasks = live("tasks", list_tasks())
  # Or auto-track DB table reads:
  # tasks = live(list_tasks())
  <ul>{Enum.map(tasks, fn t -> <li key={t["id"]}>{t["title"]}</li> end)}</ul>
end
```

## Transports

- **Built-in SQLite + Native BEAM SSE**: `Lyn.Http.Server` natively streams `text/event-stream` on `/_lyn/live?channels=...&stream=1` and supports ETag `304 Not Modified` polling.
- **Redis (`Lyn.Live.RedisTransport`)**: Pure Erlang/OTP RESP2 client (`ZADD` + `PUBLISH`) with TLS verification.
- **Mercure (`Lyn.Live.MercureTransport`)**: Zero-dependency HS256 JWT publisher & subscriber token issuer.
