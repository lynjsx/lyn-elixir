defmodule Lyn.Cache do
  @moduledoc """
  Keeps values for a time, in memory, in files or in Redis.

      Cache.remember("stats", 60, fn -> %{"orders" => db("orders") |> Query.count()} end)

  Values are kept as JSON whatever the store, so a value comes back the same way from each: maps have string keys, and
  atoms are strings. `CACHE_STORE` (`memory`, `file`, `redis`) chooses the store, or one of the `use_...` functions.

  When Redis can't be reached, the app goes on without a cache: `get` finds nothing, `remember` computes, and the log says so.
  """

  require Logger

  alias Lyn.Cache.{FileStore, Locks, MemoryStore, RedisStore}
  alias Lyn.Config.Env
  alias Lyn.{Project, State}

  @ns :cache
  # How long one process waits for another one to compute the same value
  @max_wait 30_000
  @lock_ms 60_000
  @max_key 250

  @doc """
  The kept value of `key`, or what `fun` gives, which is then kept for `seconds` (nil: until it is forgotten).

  When many ask at once, one computes and the others wait for its value. An error in `fun` is raised, and nothing is kept.
  """
  def remember(key, seconds, fun) when is_function(fun, 0) do
    k = key!(key)
    store = store()

    with :miss <- read(store, k) do
      running = State.pget(:lyn_cache_computing, [])

      if k in running do
        compute(store, k, seconds, fun)
      else
        State.pput(:lyn_cache_computing, [k | running])

        try do
          Locks.run({store.__struct__, k}, @max_wait, fn -> with :miss <- read(store, k), do: compute_alone(store, k, seconds, fun) end)
        after
          State.pput(:lyn_cache_computing, running)
        end
      end
    end
    |> case do
      {:ok, value} -> value
      {:computed, value} -> value
    end
  end

  @doc "The kept value, or `default`."
  def get(key, default \\ nil) do
    case read(store(), key!(key)) do
      {:ok, value} -> value
      :miss -> default
    end
  end

  @doc "Keeps a value for `seconds`, or until it is forgotten. `false` when the store couldn't take it."
  def put(key, value, seconds \\ nil), do: keep(store(), key!(key), encode!(value), seconds)

  def has?(key), do: read(store(), key!(key)) != :miss

  @doc "Deletes one value. `false` when the store couldn't be reached, so the old value may still be there."
  def forget(key), do: store() |> call(:forget, [key!(key)]) |> ok?()

  @doc "Deletes every value of this cache, and nothing else in its folder or in Redis."
  def flush, do: store() |> call(:flush, []) |> ok?()

  @doc """
  What is kept, for looking around: `{:ok, [%{key, bytes, expires_at}]}` in the order of the keys, never the values.
  `:unlisted` when the store of your own has no `entries/2`.
  """
  def entries(limit \\ 200) do
    %module{} = store = store()
    if Code.ensure_loaded?(module) and function_exported?(module, :entries, 2), do: call(store, :entries, [limit]), else: :unlisted
  end

  @doc "The seconds that a value has left: `nil` when there is none, `:infinity` when it has no end."
  def ttl(key) do
    case call(store(), :fetch, [key!(key)]) do
      {:ok, _, nil} -> :infinity
      {:ok, _, left} -> left
      _ -> nil
    end
  end

  # --- The store --------------------------------------------------------------------------------------------------------

  @doc "Keeps values in the memory of this node (the default), at most `max_entries` of them."
  def use_memory(opts \\ []), do: use_store(%MemoryStore{max_entries: max(1, Keyword.get(opts, :max_entries, 10_000))})

  @doc "Keeps values in files, for the processes of one machine. The folder is made, and only this user can read it."
  def use_files(dir), do: dir |> Project.expand_path() |> FileStore.new() |> use_store()

  @doc "Keeps values in Redis: `use_redis(\"rediss://:password@host:6379/0\", prefix: \"shop:cache:\")`."
  def use_redis(url, opts \\ []) do
    use_store(%RedisStore{url: url, prefix: Keyword.get(opts, :prefix, "lyn:cache:"), timeout: Keyword.get(opts, :timeout, 2000)})
  end

  @doc "Keeps values in a store of your own: a struct whose module has the functions of `Lyn.Cache.Store`."
  def use_store(store) when is_struct(store), do: State.put_global(@ns, :store, store)

  @doc "The store in use."
  def store do
    State.get_global(@ns, :store) ||
      case Env.raw("CACHE_STORE") do
        none when none in [nil, "", "memory"] -> use_memory()
        "file" -> use_files(Env.raw("CACHE_PATH") || "storage/cache")
        "redis" -> use_redis(Env.require!("REDIS_URL"), prefix: Env.raw("CACHE_PREFIX") || "lyn:cache:")
        other -> raise ArgumentError, "CACHE_STORE is #{inspect(other)}: it can be memory, file or redis"
      end
      |> then(fn :ok -> State.get_global(@ns, :store) end)
  end

  def reset do
    State.clear_global(@ns)
    :ets.delete_all_objects(State.cache_table())
    :ok
  end

  # --- ------------------------------------------------------------------------------------------------------------------

  # Processes of other nodes and machines wait too, for as long as the store says that somebody is at it
  defp compute_alone(store, key, seconds, fun) do
    token = Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

    case wait_for_lock(store, key, token, System.monotonic_time(:millisecond) + @max_wait) do
      {:ok, value} ->
        {:ok, value}

      locked ->
        try do
          # (it may have come between the last look and the lock)
          with :miss <- if(locked == :locked, do: read(store, key), else: :miss), do: compute(store, key, seconds, fun)
        after
          if locked == :locked, do: call(store, :unlock, [key, token])
        end
    end
  end

  defp wait_for_lock(store, key, token, deadline) do
    case call(store, :lock, [key, token, @lock_ms]) do
      true ->
        :locked

      false ->
        if System.monotonic_time(:millisecond) >= deadline do
          :unlocked
        else
          Process.sleep(40 + :rand.uniform(20))
          with :miss <- read(store, key), do: wait_for_lock(store, key, token, deadline)
        end

      _ ->
        :unlocked
    end
  end

  # What is given back is what the next one reads, so a mistake shows the first time
  defp compute(store, key, seconds, fun) do
    json = encode!(fun.())
    keep(store, key, json, seconds)
    {:computed, JSON.decode!(json)}
  end

  defp keep(store, key, json, seconds) do
    cond do
      is_nil(seconds) -> ok?(call(store, :put, [key, json, nil]))
      is_number(seconds) and seconds > 0 -> ok?(call(store, :put, [key, json, ceil(seconds)]))
      is_number(seconds) -> ok?(call(store, :forget, [key]))
      true -> raise ArgumentError, "How long the cache keeps a value is a number of seconds, or nil"
    end
  end

  defp read(store, key) do
    with {:ok, json, _} <- call(store, :fetch, [key]), {:ok, value} <- JSON.decode(json) do
      {:ok, value}
    else
      _ -> :miss
    end
  end

  defp call(%module{} = store, function, args) do
    case apply(module, function, [store | args]) do
      {:error, why} = error ->
        warn(why)
        error

      other ->
        other
    end
  end

  # Once a minute: each request may use the cache several times
  defp warn(why) do
    now = System.monotonic_time(:second)

    if now - State.get_global(@ns, :warned, now - 60) >= 60 do
      State.put_global(@ns, :warned, now)
      Logger.warning("The cache doesn't work: #{why}")
    end
  end

  defp ok?(:ok), do: true
  defp ok?(_), do: false

  defp key!(key) when is_binary(key) or is_atom(key) or is_number(key) do
    case to_string(key) do
      "" -> raise ArgumentError, "A key of the cache can't be empty"
      # A key may be made from what a visitor sent
      long when byte_size(long) > @max_key -> "sha256:" <> Base.encode16(:crypto.hash(:sha256, long), case: :lower)
      k -> k
    end
  end

  defp key!(key), do: raise(ArgumentError, "A key of the cache is text, not #{inspect(key)}")

  defp encode!(value) do
    value |> plain() |> JSON.encode!()
  rescue
    e -> reraise ArgumentError, "The cache keeps what can be JSON, and this can't: #{e |> Exception.message() |> String.slice(0, 200)}", __STACKTRACE__
  end

  defp plain(%Lyn.Db.Model{} = row), do: row |> Lyn.Db.Model.to_map() |> plain()
  defp plain(map) when is_map(map) and not is_struct(map), do: Map.new(map, fn {k, v} -> {to_string(k), plain(v)} end)
  defp plain(list) when is_list(list), do: Enum.map(list, &plain/1)
  defp plain(other), do: other
end
