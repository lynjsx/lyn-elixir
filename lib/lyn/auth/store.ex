defmodule Lyn.Auth.Store do
  @moduledoc """
  Where sessions, rate limits and the list of used one-time tokens are kept.

      Lyn.Auth.keep_in(:database)
      Lyn.Auth.keep_in({:redis, "rediss://:password@host:6379/0"})

  or `SESSION_STORE=database` in the environment. The default is the memory of this node (ETS): it needs nothing, and is
  gone after a restart. What is stored is found by a hash, so who reads the database can't use what they find there.
  """

  alias Lyn.Config.Env
  alias Lyn.{Db, Redis, State}

  @ns :auth_store

  @doc "`:memory`, `{:database, connection}` or `{:redis, url, prefix}`."
  def place do
    State.get_global(@ns, :place) || place(Env.raw("SESSION_STORE"))
  end

  def keep_in(where) do
    State.put_global(@ns, :place, place(where))
  end

  defp place(none) when none in [nil, "", "memory", :memory], do: :memory
  defp place(db) when db in ["database", :database], do: {:database, "default"}
  defp place({:database, connection}), do: {:database, to_string(connection)}
  defp place("redis"), do: place({:redis, Env.require!("REDIS_URL")})
  defp place({:redis, url}) when is_binary(url), do: {:redis, url, "lyn:"}
  defp place({:redis, url, prefix}) when is_binary(url) and is_binary(prefix), do: {:redis, url, prefix}
  # (not inspected: it may be an address with a password)
  defp place(_), do: raise(ArgumentError, "Sessions can be kept in memory, database or redis (with REDIS_URL)")

  def reset, do: State.clear_global(@ns)

  def hash(id), do: Base.encode16(:crypto.hash(:sha256, id), case: :lower)

  defmodule Unreachable do
    @moduledoc "Sessions are kept in Redis, and it can't be reached. (For a database it is a `Lyn.Db.Error`.)"
    defexception [:message]
  end

  def redis!(url, args) do
    case Redis.command(url, args) do
      {:ok, reply} -> reply
      {:error, why} -> raise Unreachable, message: "Can't reach what is kept in Redis: #{why}"
    end
  end

  @doc "Makes Lyn's own tables on their first use, and now and then removes what has run out."
  def ready(connection) do
    pid = Db.connection_pid(connection)

    if State.get_global(@ns, {:ready, connection}) != pid do
      for {table, columns} <- [{"_lyn_sessions", "data TEXT NOT NULL, "}, {"_lyn_rate_limits", "hits INTEGER NOT NULL, "}, {"_lyn_used_tokens", ""}] do
        Db.statement("CREATE TABLE IF NOT EXISTS #{table} (id TEXT PRIMARY KEY, #{columns}expires_at INTEGER NOT NULL)", [], connection)
        Db.statement("CREATE INDEX IF NOT EXISTS #{table}_expires ON #{table} (expires_at)", [], connection)
      end

      # (a transaction of the app that is undone takes them with it)
      if Db.transaction_level(connection) == 0, do: State.put_global(@ns, {:ready, connection}, pid)
    end

    now = System.system_time(:second)

    if now - State.get_global(@ns, {:pruned, connection}, 0) >= 300 do
      State.put_global(@ns, {:pruned, connection}, now)
      for table <- ~w(_lyn_sessions _lyn_rate_limits _lyn_used_tokens), do: Db.statement("DELETE FROM #{table} WHERE expires_at < ?", [now], connection)
    end

    :ok
  end

  @doc """
  True the first time it is asked about `id`, until `expires_at` (seconds since 1970): for tokens that are good for one
  use. When the store can't be reached it raises, and nobody is let in.
  """
  def first_use?(id, expires_at) do
    case place() do
      :memory ->
        :ets.insert_new(State.replay_table(), {id, expires_at})

      {:database, connection} ->
        ready(connection)
        Db.statement("INSERT OR IGNORE INTO _lyn_used_tokens (id, expires_at) VALUES (?, ?)", [hash(id), expires_at], connection) == 1

      {:redis, url, prefix} ->
        seconds = max(1, expires_at - System.system_time(:second) + 1)
        redis!(url, ["SET", prefix <> "used:" <> hash(id), "1", "NX", "EX", seconds]) == "OK"
    end
  end
end

defmodule Lyn.Auth.SessionStore do
  @moduledoc """
  What keeps sessions. Sessions are named by a hash of their id; `data` is a map with string keys and `until` a time in
  seconds since 1970. Make a struct whose module has these functions for a store of your own: `Session.use_store/1`.
  """

  @callback read(store :: struct, hash :: String.t(), now :: integer) :: {:ok, map} | :miss
  @callback create(store :: struct, hash :: String.t(), data :: map, until :: integer) :: :ok

  @doc "Changes a session that is there. `false` when it isn't any more: somebody signed out, and it has to stay that way."
  @callback update(store :: struct, hash :: String.t(), data :: map, until :: integer) :: boolean
  @callback delete(store :: struct, hash :: String.t()) :: :ok
end

defmodule Lyn.Auth.SessionStore.Memory do
  @moduledoc "Sessions in the memory of this node (ETS)."
  @behaviour Lyn.Auth.SessionStore
  alias Lyn.State
  defstruct []

  @impl true
  def read(_, hash, now) do
    case :ets.lookup(State.sessions_table(), hash) do
      [{_, data, until}] when until >= now -> {:ok, data}
      _ -> :miss
    end
  end

  @impl true
  def create(_, hash, data, until) do
    :ets.insert(State.sessions_table(), {hash, data, until})
    :ok
  end

  @impl true
  def update(_, hash, data, until), do: :ets.update_element(State.sessions_table(), hash, [{2, data}, {3, until}])

  @impl true
  def delete(_, hash) do
    :ets.delete(State.sessions_table(), hash)
    :ok
  end
end

defmodule Lyn.Auth.SessionStore.Database do
  @moduledoc "Sessions in the table `_lyn_sessions`. Their content is JSON."
  @behaviour Lyn.Auth.SessionStore
  alias Lyn.Auth.Store
  alias Lyn.Db
  defstruct connection: "default"

  @impl true
  def read(%{connection: c}, hash, now) do
    Store.ready(c)

    with %{"data" => json} <- Db.select_one("SELECT data FROM _lyn_sessions WHERE id = ? AND expires_at >= ?", [hash, now], c),
         {:ok, data} when is_map(data) <- JSON.decode(json) do
      {:ok, data}
    else
      _ -> :miss
    end
  end

  @impl true
  def create(%{connection: c}, hash, data, until) do
    Store.ready(c)
    Db.statement("INSERT INTO _lyn_sessions (id, data, expires_at) VALUES (?, ?, ?)", [hash, JSON.encode!(data), until], c)
    :ok
  end

  @impl true
  def update(%{connection: c}, hash, data, until) do
    Store.ready(c)
    Db.statement("UPDATE _lyn_sessions SET data = ?, expires_at = ? WHERE id = ?", [JSON.encode!(data), until, hash], c) == 1
  end

  @impl true
  def delete(%{connection: c}, hash) do
    Store.ready(c)
    Db.statement("DELETE FROM _lyn_sessions WHERE id = ?", [hash], c)
    :ok
  end
end

defmodule Lyn.Auth.SessionStore.Redis do
  @moduledoc "Sessions in Redis, as JSON."
  @behaviour Lyn.Auth.SessionStore
  alias Lyn.Auth.Store
  defstruct [:url, prefix: "lyn:"]

  defimpl Inspect do
    def inspect(store, _), do: "#Lyn.Auth.SessionStore.Redis<prefix: #{inspect(store.prefix)}>"
  end

  @impl true
  def read(s, hash, _now) do
    with json when is_binary(json) <- Store.redis!(s.url, ["GET", key(s, hash)]),
         {:ok, data} when is_map(data) <- JSON.decode(json) do
      {:ok, data}
    else
      _ -> :miss
    end
  end

  @impl true
  def create(s, hash, data, until) do
    Store.redis!(s.url, ["SET", key(s, hash), JSON.encode!(data), "EX", left(until)])
    :ok
  end

  @impl true
  def update(s, hash, data, until), do: Store.redis!(s.url, ["SET", key(s, hash), JSON.encode!(data), "XX", "EX", left(until)]) == "OK"

  @impl true
  def delete(s, hash) do
    Store.redis!(s.url, ["DEL", key(s, hash)])
    :ok
  end

  defp key(s, hash), do: s.prefix <> "session:" <> hash
  defp left(until), do: max(1, until - System.system_time(:second))
end
