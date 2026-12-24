defmodule Lyn.State do
  @moduledoc """
  Manages global (ETS) and per-request (process dictionary) state so concurrent
  BEAM HTTP requests remain completely isolated while global registries stay fast.
  """

  @global_table :lyn_global_store
  @sessions_table :lyn_sessions
  @rate_limits_table :lyn_rate_limits
  @revocations_table :lyn_revocations
  @replay_table :lyn_replay_cache
  @cache_table :lyn_cache

  @session_keys [
    :lyn_session_cookie,
    :lyn_session_id,
    :lyn_session_data,
    :lyn_session_dirty,
    :lyn_session_changed,
    :lyn_session_new,
    :lyn_session_ended,
    :lyn_session_gone,
    :lyn_session_cookies
  ]

  @request_keys @session_keys ++ [
    :lyn_page,
    :lyn_context_values,
    :lyn_auth_user,
    :lyn_auth_user_loaded,
    :lyn_auth_propagated,
    :lyn_auth_stateless_jti,
    :lyn_auth_stateless_cookie,
    :lyn_comp_stack,
    :lyn_comp_used,
    :lyn_comp_plain_depth,
    :lyn_comp_counter,
    :lyn_comp_prefix,
    :lyn_req_current,
    :lyn_source_maps,
    :lyn_two_versions,
    :lyn_live_track,
    :lyn_live_deferred,
    :lyn_db_tx_depth,
    :lyn_db_tx_on,
    :lyn_db_after_commit,
    :lyn_db_after_end,
    :lyn_live_cursor,
    :lyn_db_query_log_req,
    :lyn_route,
    :lyn_perm_cache,
    :lyn_cache_computing,
    :lyn_mesh_hop,
    :lyn_mesh_client_ip,
    :lyn_admin_panel,
    :lyn_admin_granted,
    :lyn_z_stacks
  ]

  def session_keys, do: @session_keys

  def ensure_started do
    ensure_table(@global_table, [:named_table, :set, :public, read_concurrency: true])
    ensure_table(@sessions_table, [:named_table, :set, :public, read_concurrency: true])
    ensure_table(@rate_limits_table, [:named_table, :set, :public, write_concurrency: true])
    ensure_table(@revocations_table, [:named_table, :set, :public, read_concurrency: true])
    ensure_table(@replay_table, [:named_table, :set, :public, write_concurrency: true])
    ensure_table(@cache_table, [:named_table, :set, :public, read_concurrency: true])
    :ok
  end

  defp ensure_table(name, opts) do
    case :ets.whereis(name) do
      :undefined ->
        try do
          :ets.new(name, opts)
        rescue
          ArgumentError -> name
        end

      tid ->
        tid
    end
  end

  def global_table, do: (ensure_started(); @global_table)
  def sessions_table, do: (ensure_started(); @sessions_table)
  def rate_limits_table, do: (ensure_started(); @rate_limits_table)
  def revocations_table, do: (ensure_started(); @revocations_table)
  def replay_table, do: (ensure_started(); @replay_table)
  def cache_table, do: (ensure_started(); @cache_table)

  def get_global(namespace, key, default \\ nil) do
    ensure_started()

    case :ets.lookup(@global_table, {namespace, key}) do
      [{_, val}] -> val
      [] -> default
    end
  end

  def put_global(namespace, key, value) do
    ensure_started()
    :ets.insert(@global_table, {{namespace, key}, value})
    :ok
  end

  def delete_global(namespace, key) do
    ensure_started()
    :ets.delete(@global_table, {namespace, key})
    :ok
  end

  def list_global(namespace) do
    ensure_started()

    :ets.match_object(@global_table, {{namespace, :_}, :_})
    |> Enum.map(fn {{_, k}, v} -> {k, v} end)
  end

  def clear_global(namespace) do
    ensure_started()
    :ets.match_delete(@global_table, {{namespace, :_}, :_})
    :ok
  end

  def pget(key, default \\ nil) do
    case Process.get(key) do
      nil -> default
      val -> val
    end
  end

  def pput(key, value) do
    Process.put(key, value)
    value
  end

  def pdelete(key) do
    Process.delete(key)
    :ok
  end

  def reset_request_state do
    Enum.each(@request_keys, &Process.delete/1)
    :ok
  end

  def reset_all do
    ensure_started()
    :ets.delete_all_objects(@global_table)
    :ets.delete_all_objects(@sessions_table)
    :ets.delete_all_objects(@rate_limits_table)
    :ets.delete_all_objects(@revocations_table)
    :ets.delete_all_objects(@replay_table)
    :ets.delete_all_objects(@cache_table)
    reset_request_state()
  end
end
