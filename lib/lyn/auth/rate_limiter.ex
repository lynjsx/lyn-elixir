defmodule Lyn.Auth.FileTokenRevocations do
  @moduledoc """
  File-backed token revocation store with `0700` directory permissions, atomic writes,
  expiry tracking, and probabilistic pruning (H-30). An entry that is there and can't be read counts: the token, or all
  of that person, is refused until the file can be read again, is written anew or is deleted.
  """

  require Logger

  defstruct [:dir]

  def new(dir) when is_binary(dir) do
    File.mkdir_p!(dir)
    _ = File.chmod(dir, 0o700)
    %__MODULE__{dir: dir}
  end

  def put(%__MODULE__{dir: dir}, key, value, until_ts) do
    File.mkdir_p!(dir)
    _ = File.chmod(dir, 0o700)
    path = Path.join(dir, hash_key(key))
    tmp = "#{path}.#{:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower)}.tmp"
    payload = JSON.encode!(%{"v" => value, "until" => until_ts})
    File.write!(tmp, payload)
    _ = File.chmod(tmp, 0o600)
    File.rename!(tmp, path)

    if :rand.uniform(100) == 1 do
      prune(%__MODULE__{dir: dir})
    end

    :ok
  end

  def get(%__MODULE__{dir: dir}, key) do
    path = Path.join(dir, hash_key(key))

    case File.read(path) do
      {:ok, raw} ->
        case JSON.decode(raw) do
          {:ok, %{"v" => v, "until" => until_ts}} when is_integer(v) and is_integer(until_ts) ->
            if until_ts < System.system_time(:second) do
              _ = File.rm(path)
              nil
            else
              v
            end

          _ ->
            unreadable(path, "it is damaged")
        end

      {:error, :enoent} ->
        nil

      {:error, why} ->
        unreadable(path, :file.format_error(why))
    end
  end

  # Later than any token was made
  defp unreadable(path, why) do
    Logger.error("Tokens are refused, because #{path} says which were taken back and can't be read: #{why}")
    9_007_199_254_740_991
  end

  def prune(%__MODULE__{dir: dir}) do
    now = System.system_time(:second)

    case File.ls(dir) do
      {:ok, files} ->
        Enum.each(files, fn f ->
          path = Path.join(dir, f)

          with {:ok, raw} <- File.read(path),
               {:ok, %{"until" => until_ts}} <- JSON.decode(raw),
               true <- until_ts < now do
            _ = File.rm(path)
          else
            _ -> :ok
          end
        end)

      _ ->
        :ok
    end

    :ok
  end

  defp hash_key(key) do
    :crypto.hash(:sha256, to_string(key)) |> Base.encode16(case: :lower)
  end
end

defmodule Lyn.Auth.RateLimiter do
  @moduledoc """
  Fixed-window rate limiter with bounded in-memory ETS buckets (`MAX_MEMORY_BUCKETS = 10_000`)
  and file-backed buckets (`0700` directory) (H-14). With `Lyn.Auth.keep_in/1` they are in the database or in Redis,
  and count for all processes and machines together.
  """

  require Logger

  alias Lyn.Auth.Store
  alias Lyn.Cache.Locks
  alias Lyn.{Db, State}

  @ns :rate_limiter
  @max_memory_buckets 10_000

  def max_memory_buckets, do: @max_memory_buckets

  def use_directory(dir) do
    State.put_global(@ns, :configured, true)
    State.put_global(@ns, :storage_dir, dir)

    if is_binary(dir) do
      File.mkdir_p!(dir)
      _ = File.chmod(dir, 0o700)
    end

    :ok
  end

  def use_default_directory(dir) do
    State.put_global(@ns, :default_dir, dir)
    :ok
  end

  def directory do
    if State.get_global(@ns, :configured, false) do
      State.get_global(@ns, :storage_dir, nil)
    else
      nil
    end
  end

  @doc """
  An address for a limit's key. One person has a whole /64 of IPv6 addresses to try from, so it counts as one address; an
  IPv4 address written as IPv6 (`::ffff:192.0.2.1`) is that address.
  """
  def address_key(ip) do
    case ip |> to_string() |> String.to_charlist() |> :inet.parse_address() do
      {:ok, {0, 0, 0, 0, 0, 0xFFFF, high, low}} -> Enum.join([div(high, 256), rem(high, 256), div(low, 256), rem(low, 256)], ".")
      {:ok, {a, b, c, d, _, _, _, _}} -> Enum.map_join([a, b, c, d], ":", &Integer.to_string(&1, 16)) <> "::/64"
      _ -> to_string(ip)
    end
  end

  def hit(key, decay_seconds \\ 60, now \\ nil) do
    ts = now || System.system_time(:second)
    decay = max(1, trunc(decay_seconds))
    k = to_string(key)

    case place() do
      :memory -> hit_memory(k, decay, ts)
      {:files, dir} -> Locks.run({:rate_limit, k}, 5_000, fn -> hit_file(dir, k, decay, ts) end)
      {:database, connection} -> hit_database(connection, k, decay, ts)
      {:redis, url, prefix} -> hit_redis(url, prefix <> "rate:" <> Store.hash(k), k, decay, ts)
    end
  end

  # A folder of its own comes before what Lyn.Auth.keep_in/1 says
  defp place do
    case directory() do
      nil -> if State.get_global(@ns, :configured, false), do: :memory, else: Store.place()
      dir -> {:files, dir}
    end
  end

  def attempt(key, max_attempts, decay_seconds \\ 60, callback \\ nil, now \\ nil) do
    ts = now || System.system_time(:second)
    decay = max(1, trunc(decay_seconds))
    limit = max(1, trunc(max_attempts))
    k = to_string(key)

    {hits, reset_at} = read_bucket(k, ts)

    if hits >= limit do
      {:error, max(1, reset_at - ts)}
    else
      new_hits = hit(k, decay, ts)

      if new_hits > limit do
        {_, ra} = read_bucket(k, ts)
        {:error, max(1, ra - ts)}
      else
        if is_function(callback, 0) do
          {:ok, callback.()}
        else
          {:ok, max(0, limit - new_hits)}
        end
      end
    end
  end

  def too_many_attempts?(key, max_attempts, now \\ nil) do
    ts = now || System.system_time(:second)
    {hits, _} = read_bucket(to_string(key), ts)
    hits >= max(1, trunc(max_attempts))
  end

  def remaining(key, max_attempts, now \\ nil) do
    ts = now || System.system_time(:second)
    {hits, _} = read_bucket(to_string(key), ts)
    max(0, max(1, trunc(max_attempts)) - hits)
  end

  def available_in(key, now \\ nil) do
    ts = now || System.system_time(:second)
    {_hits, reset_at} = read_bucket(to_string(key), ts)
    max(0, reset_at - ts)
  end

  def clear(key) do
    k = to_string(key)
    :ets.delete(State.rate_limits_table(), k)

    case place() do
      :memory -> :ok
      {:files, dir} -> File.rm(bucket_file(dir, k))
      {:database, connection} -> delete_row(connection, k)
      {:redis, url, prefix} -> Lyn.Redis.command(url, ["DEL", prefix <> "rate:" <> Store.hash(k)])
    end

    :ok
  end

  def memory_bucket_count do
    :ets.info(State.rate_limits_table(), :size)
  end

  def reset do
    State.clear_global(@ns)
    :ets.delete_all_objects(State.rate_limits_table())
    :ok
  end

  defp read_bucket(key, now) do
    case place() do
      :memory ->
        read_memory(key, now)

      {:files, dir} ->
        path = bucket_file(dir, key)

        with {:ok, raw} <- File.read(path), {:ok, %{"hits" => h, "resetAt" => ra}} when ra > now <- JSON.decode(raw) do
          {h, ra}
        else
          _ -> {0, now}
        end

      {:database, connection} ->
        Store.ready(connection)

        case Db.select_one("SELECT hits, expires_at FROM _lyn_rate_limits WHERE id = ? AND expires_at > ?", [Store.hash(key), now], connection) do
          %{"hits" => hits, "expires_at" => reset_at} -> {hits, reset_at}
          nil -> {0, now}
        end

      {:redis, url, prefix} ->
        k = prefix <> "rate:" <> Store.hash(key)

        case Lyn.Redis.pipeline(url, [["GET", k], ["TTL", k]]) do
          {:ok, [{:ok, hits}, {:ok, ttl}]} when is_binary(hits) -> {String.to_integer(hits), now + max(1, ttl)}
          {:ok, [{:ok, nil}, _]} -> {0, now}
          _ -> read_memory(key, now)
        end
    end
  end

  defp read_memory(key, now) do
    case :ets.lookup(State.rate_limits_table(), key) do
      [{^key, hits, reset_at, _seq}] when reset_at > now -> {hits, reset_at}
      _ -> {0, now}
    end
  end

  # Counted by the table itself: of attempts at the same moment, each gets a number of its own
  defp hit_memory(key, decay, now) do
    tbl = State.rate_limits_table()

    with [{^key, _, reset_at, _} = old] when reset_at <= now <- :ets.lookup(tbl, key), do: :ets.delete_object(tbl, old)
    seq = System.unique_integer([:monotonic, :positive])
    hits = :ets.update_counter(tbl, key, {2, 1}, {key, 0, now + decay, seq})
    :ets.update_element(tbl, key, {4, seq})

    if :ets.info(tbl, :size) > @max_memory_buckets do
      evict_memory(tbl, now)
    end

    hits
  end

  defp hit_database(connection, key, decay, now) do
    Store.ready(connection)

    sql = """
    INSERT INTO _lyn_rate_limits (id, hits, expires_at) VALUES (?, 1, ?)
    ON CONFLICT (id) DO UPDATE SET
      hits = CASE WHEN _lyn_rate_limits.expires_at <= ? THEN 1 ELSE _lyn_rate_limits.hits + 1 END,
      expires_at = CASE WHEN _lyn_rate_limits.expires_at <= ? THEN excluded.expires_at ELSE _lyn_rate_limits.expires_at END
    RETURNING hits
    """

    Db.select_one(sql, [Store.hash(key), now + decay, now, now], connection)["hits"]
  end

  defp delete_row(connection, key) do
    Store.ready(connection)
    Db.statement("DELETE FROM _lyn_rate_limits WHERE id = ?", [Store.hash(key)], connection)
  end

  # Without Redis each node counts for itself: a limit that is too generous, but a limit
  defp hit_redis(url, redis_key, key, decay, now) do
    script = "local n = redis.call('INCR', KEYS[1]) if n == 1 then redis.call('EXPIRE', KEYS[1], ARGV[1]) end return n"

    case Lyn.Redis.command(url, ["EVAL", script, "1", redis_key, decay]) do
      {:ok, hits} when is_integer(hits) ->
        hits

      {_, why} ->
        Logger.warning("Rate limits are counted in memory: #{if is_binary(why), do: why, else: "Redis gave no number"}")
        hit_memory(key, decay, now)
    end
  end

  defp evict_memory(tbl, now) do
    all = :ets.tab2list(tbl)
    {expired, active} = Enum.split_with(all, fn {_, _, reset_at, _} -> reset_at <= now end)
    Enum.each(expired, fn {k, _, _, _} -> :ets.delete(tbl, k) end)

    excess = length(active) - @max_memory_buckets

    if excess > 0 do
      active
      |> Enum.sort_by(fn {_, _, _, seq} -> seq end)
      |> Enum.take(excess)
      |> Enum.each(fn {k, _, _, _} -> :ets.delete(tbl, k) end)
    end
  end

  defp hit_file(dir, key, decay, now) do
    File.mkdir_p!(dir)
    _ = File.chmod(dir, 0o700)
    path = bucket_file(dir, key)
    {hits, reset_at} = read_bucket(key, now)

    {new_hits, new_reset} =
      if hits > 0 and reset_at > now do
        {hits + 1, reset_at}
      else
        {1, now + decay}
      end

    tmp = "#{path}.#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}.tmp"
    File.write!(tmp, JSON.encode!(%{"hits" => new_hits, "resetAt" => new_reset}))
    _ = File.chmod(tmp, 0o600)
    File.rename!(tmp, path)

    if :rand.uniform(1000) == 1 do
      prune_files(dir, now)
    end

    new_hits
  end

  defp prune_files(dir, now) do
    case File.ls(dir) do
      {:ok, files} ->
        Enum.each(files, fn f ->
          if String.starts_with?(f, "rl_") and String.ends_with?(f, ".json") do
            p = Path.join(dir, f)

            with {:ok, raw} <- File.read(p),
                 {:ok, %{"resetAt" => ra}} <- JSON.decode(raw),
                 true <- ra <= now do
              _ = File.rm(p)
            else
              _ -> :ok
            end
          end
        end)

      _ ->
        :ok
    end
  end

  defp bucket_file(dir, key) do
    hash = :crypto.hash(:sha256, key) |> Base.encode16(case: :lower)
    Path.join(dir, "rl_#{hash}.json")
  end
end
