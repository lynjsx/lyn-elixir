defmodule Lyn.Auth.FileTokenRevocations do
  @moduledoc """
  File-backed token revocation store with `0700` directory permissions, atomic writes,
  expiry tracking, and probabilistic pruning (H-30).
  """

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
          {:ok, %{"v" => v, "until" => until_ts}} ->
            if until_ts < System.system_time(:second) do
              _ = File.rm(path)
              nil
            else
              v
            end

          _ ->
            nil
        end

      {:error, _} ->
        nil
    end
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
  and file-backed buckets (`0700` directory) (H-14).
  """

  alias Lyn.State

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

  def hit(key, decay_seconds \\ 60, now \\ nil) do
    ts = now || System.system_time(:second)
    decay = max(1, trunc(decay_seconds))
    k = to_string(key)

    case directory() do
      nil -> hit_memory(k, decay, ts)
      dir -> hit_file(dir, k, decay, ts)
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

    if dir = directory() do
      _ = File.rm(bucket_file(dir, k))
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
    case directory() do
      nil ->
        case :ets.lookup(State.rate_limits_table(), key) do
          [{^key, hits, reset_at, _seq}] when reset_at > now ->
            {hits, reset_at}

          [{^key, _hits, _reset_at, _seq}] ->
            :ets.delete(State.rate_limits_table(), key)
            {0, now}

          [] ->
            {0, now}
        end

      dir ->
        path = bucket_file(dir, key)

        case File.read(path) do
          {:ok, raw} ->
            case JSON.decode(raw) do
              {:ok, %{"hits" => h, "resetAt" => ra}} when ra > now ->
                {h, ra}

              _ ->
                _ = File.rm(path)
                {0, now}
            end

          _ ->
            {0, now}
        end
    end
  end

  defp hit_memory(key, decay, now) do
    tbl = State.rate_limits_table()
    seq = System.unique_integer([:monotonic, :positive])

    new_hits =
      case :ets.lookup(tbl, key) do
        [{^key, hits, reset_at, _old_seq}] when reset_at > now ->
          :ets.insert(tbl, {key, hits + 1, reset_at, seq})
          hits + 1

        _ ->
          :ets.insert(tbl, {key, 1, now + decay, seq})
          1
      end

    if :ets.info(tbl, :size) > @max_memory_buckets do
      evict_memory(tbl, now)
    end

    new_hits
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
