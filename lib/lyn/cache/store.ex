defmodule Lyn.Cache.Store do
  @moduledoc """
  Where `Lyn.Cache` keeps things. A store is a struct whose module has these functions; keys and values are strings
  (values are JSON, so reading one back never runs or builds anything else). `ttl` is in seconds, nil for no end.
  """

  @type store :: struct
  @callback fetch(store, key :: String.t()) :: {:ok, value :: String.t(), seconds_left :: non_neg_integer | nil} | :miss | {:error, String.t()}
  @callback put(store, key :: String.t(), value :: String.t(), ttl :: pos_integer | nil) :: :ok | {:error, String.t()}
  @callback forget(store, key :: String.t()) :: :ok | {:error, String.t()}
  @callback flush(store) :: :ok | {:error, String.t()}

  @doc "Says that this process computes the value of `key`. `token` is for `unlock`; the lock ends by itself after `ms`."
  @callback lock(store, key :: String.t(), token :: String.t(), ms :: pos_integer) :: boolean | {:error, String.t()}
  @callback unlock(store, key :: String.t(), token :: String.t()) :: :ok

  @doc "What is kept, without the values: at most `limit` of them, in the order of their keys. For Lyn Studio."
  @callback entries(store, limit :: pos_integer) ::
              {:ok, [%{key: String.t(), bytes: non_neg_integer, expires_at: integer | nil}]} | {:error, String.t()}
  @optional_callbacks entries: 2
end

defmodule Lyn.Cache.MemoryStore do
  @moduledoc "Keeps the cache in an ETS table of this node. What is oldest goes when there are more than `max_entries`."
  @behaviour Lyn.Cache.Store

  alias Lyn.State

  defstruct max_entries: 10_000

  @impl true
  def fetch(_, key) do
    now = now()

    case :ets.lookup(State.cache_table(), key) do
      [{_, json, nil, _}] -> {:ok, json, nil}
      [{_, json, until, _}] when until > now -> {:ok, json, div(until - now + 999, 1000)}
      _ -> :miss
    end
  end

  @impl true
  def put(%{max_entries: max}, key, json, ttl) do
    table = State.cache_table()
    :ets.insert(table, {key, json, ttl && now() + ttl * 1000, System.unique_integer([:monotonic])})
    if :ets.info(table, :size) > max, do: make_room(table, max)
    :ok
  end

  @impl true
  def forget(_, key) do
    :ets.delete(State.cache_table(), key)
    :ok
  end

  @impl true
  def flush(_) do
    :ets.delete_all_objects(State.cache_table())
    :ok
  end

  @impl true
  def entries(_, limit) do
    now = now()
    clock = System.system_time(:millisecond)

    kept =
      for {key, json, until, _} <- :ets.tab2list(State.cache_table()), is_nil(until) or until > now do
        %{key: key, bytes: byte_size(json), expires_at: until && div(clock + until - now, 1000)}
      end

    {:ok, kept |> Enum.sort_by(& &1.key) |> Enum.take(limit)}
  end

  # (the processes of one node already wait for each other, see Lyn.Cache.Locks)
  @impl true
  def lock(_, _key, _token, _ms), do: true
  @impl true
  def unlock(_, _key, _token), do: :ok

  @doc "Removes what has run out."
  def sweep do
    now = now()
    :ets.select_delete(State.cache_table(), [{{:_, :_, :"$1", :_}, [{:is_integer, :"$1"}, {:"=<", :"$1", now}], [true]}])
  end

  defp make_room(table, max) do
    sweep()
    # A tenth at once, so that not every new value has to look for the oldest one
    extra = :ets.info(table, :size) - max + div(max, 10)

    if :ets.info(table, :size) > max do
      :ets.select(table, [{{:"$1", :_, :_, :"$2"}, [], [{{:"$2", :"$1"}}]}])
      |> Enum.sort()
      |> Enum.take(extra)
      |> Enum.each(fn {_, key} -> :ets.delete(table, key) end)
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end

defmodule Lyn.Cache.FileStore do
  @moduledoc "Keeps each value in a file of a folder that only this user can read, for the processes of one machine."
  @behaviour Lyn.Cache.Store

  defstruct [:dir]

  def new(dir) do
    dir = Path.expand(dir)
    File.mkdir_p!(dir)
    _ = File.chmod(dir, 0o700)
    %__MODULE__{dir: dir}
  end

  @impl true
  def fetch(store, key) do
    path = path(store, key)
    now = System.system_time(:second)

    with {:ok, raw} <- File.read(path),
         {:ok, %{"key" => ^key, "value" => json, "until" => until}} when is_binary(json) and (is_nil(until) or is_integer(until)) <- JSON.decode(raw) do
      if is_nil(until) or until > now, do: {:ok, json, until && until - now}, else: :miss
    else
      _ -> :miss
    end
  end

  @impl true
  def put(store, key, json, ttl) do
    until = ttl && System.system_time(:second) + ttl
    if :rand.uniform(200) == 1, do: sweep(store)
    write(store, path(store, key), JSON.encode!(%{"key" => key, "until" => until, "value" => json}))
  end

  @impl true
  def forget(store, key) do
    case File.rm(path(store, key)) do
      {:error, reason} when reason != :enoent -> {:error, "Can't delete a file of the cache (#{reason})"}
      _ -> :ok
    end
  end

  @impl true
  def flush(store) do
    Enum.each(files(store), &File.rm/1)
    :ok
  end

  @impl true
  def entries(store, limit) do
    now = System.system_time(:second)

    kept =
      for path <- files(store),
          String.ends_with?(path, ".json"),
          {:ok, raw} <- [File.read(path)],
          {:ok, %{"key" => key, "value" => json, "until" => until}} when is_binary(key) and is_binary(json) <- [JSON.decode(raw)],
          is_nil(until) or (is_integer(until) and until > now) do
        %{key: key, bytes: byte_size(json), expires_at: until}
      end

    {:ok, kept |> Enum.sort_by(& &1.key) |> Enum.take(limit)}
  end

  @impl true
  def lock(store, key, token, ms) do
    path = path(store, key) <> ".lock"
    until = System.system_time(:millisecond) + ms

    case File.write(path, "#{until} #{token}", [:exclusive]) do
      :ok ->
        true

      {:error, :eexist} ->
        # Left by a process that died: the one that can move it away may try again
        with {:ok, held} <- File.read(path),
             {old, _} <- Integer.parse(held),
             true <- old < System.system_time(:millisecond),
             aside = path <> "." <> token,
             :ok <- File.rename(path, aside) do
          File.rm(aside)
        end

        false

      {:error, reason} ->
        {:error, "Can't write to the folder of the cache (#{reason})"}
    end
  end

  @impl true
  def unlock(store, key, token) do
    path = path(store, key) <> ".lock"
    with {:ok, held} <- File.read(path), true <- String.ends_with?(held, " " <> token), do: File.rm(path)
    :ok
  end

  def sweep(store) do
    now = System.system_time(:second)

    for path <- files(store), String.ends_with?(path, ".json") do
      with {:ok, raw} <- File.read(path),
           {:ok, %{"until" => until}} when is_integer(until) and until <= now <- JSON.decode(raw),
           do: File.rm(path)
    end

    :ok
  end

  # Others see the old value or the new one, never half of one
  defp write(store, path, content) do
    tmp = "#{path}.#{Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)}.tmp"

    with :ok <- File.mkdir_p(store.dir),
         :ok <- File.write(tmp, "", [:exclusive]),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- File.write(tmp, content),
         :ok <- File.rename(tmp, path) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(tmp)
        {:error, "Can't write to the folder of the cache (#{reason})"}
    end
  end

  # Only what this store made, whatever else is in the folder
  defp files(store), do: Path.wildcard(Path.join(store.dir, "lyn_*.json*"))
  defp path(store, key), do: Path.join(store.dir, "lyn_#{Base.encode16(:crypto.hash(:sha256, key), case: :lower)}.json")
end

defmodule Lyn.Cache.RedisStore do
  @moduledoc "Keeps the cache in Redis, for several machines. All keys start with `prefix`, and `flush` deletes only those."
  @behaviour Lyn.Cache.Store

  alias Lyn.Redis

  defstruct [:url, prefix: "lyn:cache:", timeout: 2000]

  # (Redis prints no struct with its password)
  defimpl Inspect do
    def inspect(store, _), do: "#Lyn.Cache.RedisStore<prefix: #{inspect(store.prefix)}>"
  end

  @impl true
  def fetch(store, key) do
    k = store.prefix <> key

    case Redis.pipeline(store.url, [["GET", k], ["TTL", k]], timeout: store.timeout) do
      {:ok, [{:ok, nil}, _]} -> :miss
      {:ok, [{:ok, json}, {:ok, ttl}]} -> {:ok, json, if(ttl >= 0, do: ttl)}
      {:ok, replies} -> Enum.find(replies, &match?({:error, _}, &1))
      error -> error
    end
  end

  @impl true
  def put(store, key, json, ttl) do
    done(run(store, ["SET", store.prefix <> key, json] ++ if(ttl, do: ["EX", ttl], else: [])))
  end

  @impl true
  def forget(store, key), do: done(run(store, ["DEL", store.prefix <> key]))

  @impl true
  def flush(store), do: flush(store, "0")

  defp flush(store, cursor) do
    with {:ok, [next, keys]} <- run(store, ["SCAN", cursor, "MATCH", pattern(store), "COUNT", "500"]),
         {:ok, _} <- if(keys == [], do: {:ok, 0}, else: run(store, ["DEL" | keys])) do
      if next == "0", do: :ok, else: flush(store, next)
    end
  end

  # A few steps of the scan, not the whole of a big Redis: this is for looking around
  @impl true
  def entries(store, limit) do
    with {:ok, keys} <- some_keys(store, "0", [], limit, 20),
         {:ok, replies} <- sizes(store, keys) do
      now = System.system_time(:second)

      kept =
        for {key, [{:ok, bytes}, {:ok, ttl}]} when ttl != -2 <- Enum.zip(keys, Enum.chunk_every(replies, 2)) do
          %{key: String.replace_prefix(key, store.prefix, ""), bytes: bytes, expires_at: if(ttl >= 0, do: now + ttl)}
        end

      {:ok, Enum.sort_by(kept, & &1.key)}
    end
  end

  defp sizes(_store, []), do: {:ok, []}
  defp sizes(store, keys), do: Redis.pipeline(store.url, Enum.flat_map(keys, &[["STRLEN", &1], ["TTL", &1]]), timeout: store.timeout)

  defp some_keys(store, cursor, found, limit, steps) do
    with {:ok, [next, keys]} <- run(store, ["SCAN", cursor, "MATCH", pattern(store), "COUNT", "500"]) do
      found = Enum.uniq(found ++ Enum.reject(keys, &String.starts_with?(&1, store.prefix <> "lock:")))
      if next == "0" or length(found) >= limit or steps == 1, do: {:ok, Enum.take(found, limit)}, else: some_keys(store, next, found, limit, steps - 1)
    end
  end

  @impl true
  def lock(store, key, token, ms) do
    case run(store, ["SET", store.prefix <> "lock:" <> key, token, "NX", "PX", ms]) do
      {:ok, "OK"} -> true
      {:ok, _} -> false
      error -> error
    end
  end

  @impl true
  def unlock(store, key, token) do
    script = "if redis.call('GET', KEYS[1]) == ARGV[1] then return redis.call('DEL', KEYS[1]) end return 0"
    _ = run(store, ["EVAL", script, "1", store.prefix <> "lock:" <> key, token])
    :ok
  end

  defp pattern(store), do: String.replace(store.prefix, ~r/[\\*?\[\]]/, "\\\\\\0") <> "*"
  defp run(store, args), do: Redis.command(store.url, args, timeout: store.timeout)
  defp done({:ok, _}), do: :ok
  defp done(error), do: error
end
