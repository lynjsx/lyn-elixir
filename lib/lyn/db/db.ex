defmodule Lyn.Db do
  @moduledoc """
  Multi-connection database registry with lazy DSN opening, SQLite WAL + busy_timeout,
  nested savepoint transactions, `BEGIN IMMEDIATE` writer serialization, lock retry,
  `after_commit` hooks, strict identifier quoting (H-22), and 500-entry query log.
  """

  alias Lyn.State
  alias Lyn.Db.{Query, SqlitePort}

  @ns :db
  # The code of priv/lyn_sqlite_port for a database file that another one took the place of
  @replaced -3
  @max_query_log 500
  @max_logged_sql 420_000
  @max_logged_text 65_536

  defmodule Error do
    defexception [:message, :code]
  end

  @doc "Lazily registers a DSN without opening a connection until first query."
  def register(dsn, opts \\ []) when is_binary(dsn) do
    name = Keyword.get(opts, :name, "default") |> to_string()
    wal = Keyword.get(opts, :wal, false)
    disconnect(name)
    # (registered again, it keeps its place in `connections/0`)
    place = with(%{place: place} <- State.get_global(@ns, {:config, name}), do: place) || System.unique_integer([:monotonic])
    State.put_global(@ns, {:config, name}, %{dsn: from_project(dsn), wal: wal, driver: parse_driver(dsn), place: place})
    :ok
  end

  @doc "Immediately opens a connection (e.g. `sqlite::memory:` or `sqlite:data/app.sqlite`)."
  def connect(dsn, opts \\ []) when is_binary(dsn) do
    name = Keyword.get(opts, :name, "default") |> to_string()
    wal = Keyword.get(opts, :wal, false)
    register(dsn, name: name, wal: wal)
    ensure_connected!(name)
    :ok
  end

  def enable_wal(name \\ "default") do
    name = to_string(name)

    case State.get_global(@ns, {:config, name}) do
      %{dsn: dsn, driver: "sqlite"} = cfg ->
        path = sqlite_path(dsn)

        if path != ":memory:" and not String.starts_with?(path, "file:") do
          State.put_global(@ns, {:config, name}, %{cfg | wal: true})

          if is_connected?(name) do
            _ = exec_raw("PRAGMA journal_mode = WAL;", name)
          end
        end

      _ ->
        :ok
    end

    :ok
  end

  @doc "Whether the database is a SQLite file that nothing has made yet: asking it for tables would make it."
  def not_made_yet?(name \\ "default") do
    with nil <- State.get_global(@ns, {:conn, name}), %{driver: "sqlite", dsn: dsn} <- State.get_global(@ns, {:config, name}) do
      path = sqlite_path(dsn)
      path not in ["", ":memory:"] and not String.starts_with?(path, "file:") and not File.exists?(path)
    else
      _ -> false
    end
  end

  def has_connection?(name \\ "default") do
    name = to_string(name)
    State.get_global(@ns, {:config, name}) != nil or State.get_global(@ns, {:conn, name}) != nil
  end

  def is_connected?(name \\ "default") do
    name = to_string(name)

    case State.get_global(@ns, {:conn, name}) do
      %{pid: pid} when is_pid(pid) -> Process.alive?(pid)
      _ -> false
    end
  end

  @doc false
  def connection_pid(name), do: ensure_connected!(to_string(name)).pid

  def driver(name \\ "default") do
    name = to_string(name)

    case State.get_global(@ns, {:config, name}) do
      %{driver: d} -> d
      _ -> "sqlite"
    end
  end

  def dsn(name \\ "default") do
    name = to_string(name)

    case State.get_global(@ns, {:config, name}) do
      %{dsn: d} -> d
      _ -> nil
    end
  end

  @doc """
  The connections the app registered, the default one first and then as registered, each with the driver its settings name:
  `[{"default", "sqlite"}]`. Opens none of them.
  """
  def connections do
    found = for {{:config, name}, config} <- State.list_global(@ns), do: {name != "default", config.place, name, config.driver}
    for {_, _, name, driver} <- Enum.sort(found), do: {name, driver}
  end

  def table(table_name, connection \\ "default") do
    Query.new(table_name, connection)
  end

  def disconnect(name \\ nil) do
    if is_nil(name) do
      State.list_global(@ns)
      |> Enum.each(fn
        {{:conn, k}, %{pid: pid}} ->
          SqlitePort.close(pid)
          State.delete_global(@ns, {:conn, k})

        _ ->
          :ok
      end)
    else
      k = to_string(name)

      case State.get_global(@ns, {:conn, k}) do
        %{pid: pid} ->
          SqlitePort.close(pid)
          State.delete_global(@ns, {:conn, k})

        _ ->
          :ok
      end
    end

    :ok
  end

  def reset do
    disconnect(nil)
    State.clear_global(@ns)
    State.pdelete(:lyn_db_tx_depth)
    State.pdelete(:lyn_db_tx_on)
    State.pdelete(:lyn_db_after_commit)
    State.pdelete(:lyn_db_after_end)
    State.pdelete(:lyn_db_query_log_req)
    :ok
  end

  def select(sql, bindings \\ [], connection \\ "default") do
    %{rows: rows} = execute_query(sql, bindings, connection)
    rows
  end

  def select_one(sql, bindings \\ [], connection \\ "default") do
    case select(sql, bindings, connection) do
      [first | _] -> first
      [] -> nil
    end
  end

  def statement(sql, bindings \\ [], connection \\ "default") do
    %{changes: changes} = execute_query(sql, bindings, connection)
    changes
  end

  def insert(sql, bindings \\ [], connection \\ "default") do
    %{last_insert_rowid: id} = execute_query(sql, bindings, connection)
    Integer.to_string(id)
  end

  def exec_raw(sql, connection \\ "default") when is_binary(sql) do
    check_no_nul!(sql, "SQL")
    t0 = System.monotonic_time(:microsecond)

    case ask(to_string(connection), &SqlitePort.exec_raw(&1, sql, statement_ms())) do
      {:ok, res} ->
        record_query_log(to_string(connection), sql, [], t0, res.changes)
        res

      {:error, {code, msg}} ->
        raise Error, message: msg, code: code
    end
  end

  @doc """
  One statement that only reads, for looking around: the database refuses it when it writes, and it is stopped after
  `:timeout` milliseconds (10 000). Keeps the first `:keep` rows (200), each a list of values in the order of `columns`;
  `count` is how many there were.
  """
  def read(sql, opts \\ []) when is_binary(sql) do
    check_no_nul!(sql, "SQL")
    conn_name = opts |> Keyword.get(:connection, "default") |> to_string()
    t0 = System.monotonic_time(:microsecond)

    case ask(conn_name, &SqlitePort.read(&1, sql, Keyword.get(opts, :keep, 200), Keyword.get(opts, :timeout, 10_000))) do
      {:ok, res} ->
        record_query_log(conn_name, sql, [], t0, res.count)
        res

      {:error, {code, msg}} ->
        raise Error, message: msg, code: code
    end
  end

  @doc """
  SQL that somebody typed, for Studio's SQL Runner: how many rows it changed. It is stopped after `:timeout` milliseconds
  (30 000). A transaction that it leaves open is rolled back, which is an error with the code `left_open/0`.
  """
  def typed(sql, opts \\ []) when is_binary(sql) do
    check_no_nul!(sql, "SQL")
    conn_name = opts |> Keyword.get(:connection, "default") |> to_string()
    t0 = System.monotonic_time(:microsecond)

    case ask(conn_name, &SqlitePort.typed(&1, sql, Keyword.get(opts, :timeout, 30_000))) do
      {:ok, res} ->
        record_query_log(conn_name, sql, [], t0, res.changes)
        res.changes

      {:error, {code, msg}} ->
        raise Error, message: msg, code: code
    end
  end

  @doc false
  def left_open, do: -4

  @doc "Runs `fun` without the 30 seconds that a statement may take otherwise: for work such as an index of a large table."
  def without_time_limit(fun) when is_function(fun, 0) do
    before = State.pget(:lyn_db_statement_ms)
    State.pput(:lyn_db_statement_ms, 0)

    try do
      fun.()
    after
      if before == nil, do: State.pdelete(:lyn_db_statement_ms), else: State.pput(:lyn_db_statement_ms, before)
    end
  end

  defp statement_ms, do: State.pget(:lyn_db_statement_ms, 30_000)

  defp execute_query(sql, bindings, connection) when is_binary(sql) and is_list(bindings) do
    check_no_nul!(sql, "SQL")
    clean_bindings = check_bindings!(bindings)
    conn_name = to_string(connection)
    t0 = System.monotonic_time(:microsecond)

    case ask(conn_name, &SqlitePort.query(&1, sql, clean_bindings, statement_ms())) do
      {:ok, res} ->
        row_count = if res.columns != [], do: length(res.rows), else: res.changes
        record_query_log(conn_name, sql, clean_bindings, t0, row_count)
        res

      {:error, {code, msg}} ->
        raise Error, message: msg, code: code
    end
  end

  @doc "Validates bindings: rejects nested lists/maps (H-22), converts bools to 1/0."
  def check_bindings!(bindings) when is_list(bindings) do
    Enum.map(bindings, fn
      v when is_list(v) or is_map(v) ->
        raise ArgumentError, "SQL binding cannot be a list or map: #{inspect(v)}"

      true ->
        1

      false ->
        0

      v when is_binary(v) ->
        check_no_nul!(v, "SQL binding")
        v

      v when is_integer(v) and v not in -0x8000000000000000..0x7FFFFFFFFFFFFFFF ->
        raise ArgumentError, "SQL binding is too large for a 64-bit integer: #{v}"

      v when is_integer(v) or is_float(v) or is_nil(v) ->
        v

      {:blob, b} when is_binary(b) ->
        {:blob, b}

      a when is_atom(a) ->
        Atom.to_string(a)

      other ->
        raise ArgumentError, "Unsupported SQL binding: #{inspect(other)}"
    end)
  end

  @doc """
  Executes `fun` inside a transaction with nested savepoint support, `BEGIN IMMEDIATE`
  for SQLite writer serialization, lock retry, and `after_commit` FIFO hooks.
  """
  def transaction(fun, opts \\ []) when is_function(fun, 0) do
    conn = Keyword.get(opts, :connection, "default") |> to_string()
    attempts = max(1, Keyword.get(opts, :attempts, 3))
    immediate = Keyword.get(opts, :immediate, true)
    depth = transaction_level(conn)

    if depth > 0 do
      run_nested_savepoint(fun, conn, depth)
    else
      run_outer_transaction(fun, conn, attempts, immediate, 1)
    end
  end

  defp run_outer_transaction(fun, conn, max_attempts, immediate, try_num) do
    begin_sql = if driver(conn) == "sqlite" and immediate, do: "BEGIN IMMEDIATE", else: "BEGIN"

    case attempt_transaction(fun, conn, begin_sql) do
      {:ok, result} ->
        run_callbacks(take_after_commit(conn, 1) ++ take_after_end(conn))
        result

      {:error, %Error{} = e, stacktrace} ->
        if try_num < max_attempts and retryable_lock_error?(e) do
          backoff_ms = min(250, 10 * Bitwise.bsl(1, try_num - 1) + :rand.uniform(10))
          Process.sleep(backoff_ms)
          run_outer_transaction(fun, conn, max_attempts, immediate, try_num + 1)
        else
          undo(fn -> run_callbacks(take_after_end(conn)) end)
          reraise e, stacktrace
        end
    end
  end

  # Whatever ends the function, also a throw or an exit, the transaction ends with it
  defp attempt_transaction(fun, conn, begin_sql) do
    pid = control(&SqlitePort.begin/2, begin_sql, conn)
    State.pput(:lyn_db_tx_on, Map.put(State.pget(:lyn_db_tx_on, %{}), conn, pid))
    set_tx_level(conn, 1)

    try do
      result = fun.()
      control(&SqlitePort.finish/2, "COMMIT", conn)
      set_tx_level(conn, 0)
      {:ok, result}
    catch
      kind, reason ->
        undo(fn -> control(&SqlitePort.finish/2, "ROLLBACK", conn) end)
        drop_after_commit(conn, 1)
        set_tx_level(conn, 0)

        case {kind, reason} do
          {:error, %Error{} = e} ->
            {:error, e, __STACKTRACE__}

          _ ->
            undo(fn -> run_callbacks(take_after_end(conn)) end)
            :erlang.raise(kind, reason, __STACKTRACE__)
        end
    end
  rescue
    e in Error -> {:error, e, __STACKTRACE__}
  end

  defp run_nested_savepoint(fun, conn, depth) do
    next_depth = depth + 1
    sp = "lyn_sp_#{next_depth}"
    drv = driver(conn)

    save_sql = if drv == "sqlsrv", do: "SAVE TRANSACTION #{sp}", else: "SAVEPOINT #{sp}"
    exec_raw(save_sql, conn)
    set_tx_level(conn, next_depth)

    try do
      res = fun.()

      if drv != "sqlsrv" do
        exec_raw("RELEASE SAVEPOINT #{sp}", conn)
      end

      bubble_after_commit(conn, next_depth, depth)
      set_tx_level(conn, depth)
      res
    catch
      kind, reason ->
        rb_sql =
          if drv == "sqlsrv",
            do: "ROLLBACK TRANSACTION #{sp}",
            else: "ROLLBACK TO SAVEPOINT #{sp}"

        undo(fn -> exec_raw(rb_sql, conn) end)
        if drv != "sqlsrv", do: undo(fn -> exec_raw("RELEASE SAVEPOINT #{sp}", conn) end)
        drop_after_commit(conn, next_depth)
        set_tx_level(conn, depth)
        :erlang.raise(kind, reason, __STACKTRACE__)
    end
  end

  # BEGIN, COMMIT and ROLLBACK go to the port as such: it keeps other processes out in between
  defp control(send, sql, conn_name) do
    t0 = System.monotonic_time(:microsecond)

    case ask(conn_name, fn pid -> with({:ok, res} <- send.(pid, sql), do: {:ok, {pid, res}}) end) do
      {:ok, {pid, res}} ->
        record_query_log(conn_name, sql, [], t0, res.changes)
        pid

      {:error, {code, msg}} ->
        raise Error, message: msg, code: code
    end
  end

  defp undo(fun) do
    fun.()
  rescue
    _ -> :ok
  end

  defp retryable_lock_error?(%Error{code: code, message: msg}) do
    lower = String.downcase(msg || "")

    code in [5, 6] or
      String.contains?(lower, "database is locked") or
      String.contains?(lower, "database table is locked") or
      String.contains?(lower, "deadlock") or
      String.contains?(lower, "serialization failure")
  end

  def transaction_level(conn \\ "default") do
    depths = State.pget(:lyn_db_tx_depth, %{})
    Map.get(depths, to_string(conn), 0)
  end

  def in_transaction?(conn \\ "default"), do: transaction_level(conn) > 0

  defp set_tx_level(conn, level) do
    depths = State.pget(:lyn_db_tx_depth, %{})
    State.pput(:lyn_db_tx_depth, Map.put(depths, conn, level))
  end

  def after_commit(callback, conn \\ "default") when is_function(callback, 0) do
    conn = to_string(conn)
    level = transaction_level(conn)

    if level == 0 do
      callback.()
    else
      all = State.pget(:lyn_db_after_commit, %{})
      key = {conn, level}
      State.pput(:lyn_db_after_commit, Map.update(all, key, [callback], &(&1 ++ [callback])))
    end

    :ok
  end

  # Called when the transaction of this process on `conn` is over, also when it was rolled back; at once when there is none.
  # For what isn't part of it, and mustn't go with it.
  @doc false
  def after_end(callback, conn) when is_function(callback, 0) do
    conn = to_string(conn)

    if in_transaction?(conn) do
      State.pput(:lyn_db_after_end, Map.update(State.pget(:lyn_db_after_end, %{}), conn, [callback], &(&1 ++ [callback])))
    else
      callback.()
    end

    :ok
  end

  defp take_after_end(conn) do
    {callbacks, rest} = Map.pop(State.pget(:lyn_db_after_end, %{}), conn, [])
    State.pput(:lyn_db_after_end, rest)
    callbacks
  end

  defp bubble_after_commit(conn, from_level, to_level) do
    all = State.pget(:lyn_db_after_commit, %{})
    {cbs, rest} = Map.pop(all, {conn, from_level}, [])

    updated =
      if cbs == [] do
        rest
      else
        Map.update(rest, {conn, to_level}, cbs, &(&1 ++ cbs))
      end

    State.pput(:lyn_db_after_commit, updated)
  end

  defp take_after_commit(conn, level) do
    all = State.pget(:lyn_db_after_commit, %{})
    {cbs, rest} = Map.pop(all, {conn, level}, [])
    State.pput(:lyn_db_after_commit, rest)
    cbs
  end

  defp drop_after_commit(conn, level) do
    all = State.pget(:lyn_db_after_commit, %{})
    State.pput(:lyn_db_after_commit, Map.delete(all, {conn, level}))
  end

  defp run_callbacks(callbacks) do
    first_err =
      Enum.reduce(callbacks, nil, fn cb, err ->
        try do
          cb.()
          err
        rescue
          e -> err || {e, __STACKTRACE__}
        end
      end)

    case first_err do
      {e, st} -> reraise e, st
      nil -> :ok
    end
  end

  @doc """
  H-22: Strict identifier validation (`^[A-Za-z_][A-Za-z0-9_]*\\z`, no NUL bytes, no trailing newline)
  and driver-specific quoting.
  """
  def quote_identifier!(identifier, connection \\ "default") when is_binary(identifier) do
    check_no_nul!(identifier, "SQL identifier")
    drv = driver(connection)

    if identifier == "*" do
      "*"
    else
      parts = String.split(identifier, ".")

      if length(parts) > 2 do
        raise ArgumentError, "Invalid SQL identifier: #{inspect(identifier)}"
      end

      parts
      |> Enum.with_index()
      |> Enum.map_join(".", fn {part, idx} ->
        if part == "*" and idx == 1 do
          "*"
        else
          if not Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*\z/, part) do
            raise ArgumentError, "Invalid SQL identifier: #{inspect(identifier)}"
          end

          case drv do
            "mysql" -> "`#{part}`"
            "sqlsrv" -> "[#{part}]"
            _ -> "\"#{part}\""
          end
        end
      end)
    end
  end

  defp check_no_nul!(str, label) do
    if String.contains?(str, <<0>>) do
      raise ArgumentError, "#{label} must not contain NUL bytes"
    end
  end

  # --- Query Logging (Profiler & Studio)
  def enable_query_log(enabled \\ true) do
    State.put_global(@ns, :query_log_enabled, !!enabled)
  end

  def query_log_enabled? do
    State.get_global(@ns, :query_log_enabled, false)
  end

  def query_log do
    State.pget(:lyn_db_query_log_req, State.get_global(@ns, :query_log, []))
  end

  def flush_query_log do
    State.put_global(@ns, :query_log, [])
    State.pput(:lyn_db_query_log_req, [])
    :ok
  end

  defp record_query_log(conn_name, sql, bindings, t0_us, rows) do
    if query_log_enabled?() do
      dur_ms = Float.round((System.monotonic_time(:microsecond) - t0_us) / 1000.0, 3)

      entry = %{
        "connection" => conn_name,
        "sql" => short(sql, @max_logged_sql),
        "bindings" => Enum.map(bindings, &logged/1),
        "durationMs" => dur_ms,
        "rows" => rows,
        "time" => System.system_time(:millisecond) / 1000.0
      }

      global_log = State.get_global(@ns, :query_log, [])
      trimmed = Enum.take(global_log ++ [entry], -@max_query_log)
      State.put_global(@ns, :query_log, trimmed)

      req_log = State.pget(:lyn_db_query_log_req, [])
      State.pput(:lyn_db_query_log_req, Enum.take(req_log ++ [entry], -@max_query_log))
    end
  end

  # (hundreds of statements with a whole file in them would stay in memory, and nobody is shown more than their start)
  defp logged({:blob, bytes}), do: {:blob_size, byte_size(bytes)}
  defp logged(text) when is_binary(text), do: short(text, @max_logged_text)
  defp logged(value), do: value

  defp short(text, most), do: if(byte_size(text) > most, do: text |> binary_part(0, most) |> :binary.copy(), else: text)

  defp ensure_connected!(name) do
    on = if transaction_level(name) > 0, do: State.pget(:lyn_db_tx_on, %{})[name]
    # The first half of a transaction went with its connection: the rest must not be written on another one
    if on != nil and not Process.alive?(on), do: raise(Error, message: "The connection to the database was closed in the middle of a transaction", code: -1)

    case State.get_global(@ns, {:conn, name}) do
      %{pid: pid} = conn when is_pid(pid) ->
        if Process.alive?(pid) do
          conn
        else
          open_once!(name)
        end

      _ ->
        open_once!(name)
    end
  end

  # Another file in the place of the database's, such as a backup: the connection has ended with the old one, and what was asked
  # is asked of the new one
  defp ask(name, fun) do
    pid = ensure_connected!(name).pid

    case fun.(pid) do
      {:error, {@replaced, _}} ->
        SqlitePort.close(pid)
        fun.(ensure_connected!(name).pid)

      answer ->
        answer
    end
  end

  # Two requests may both be the first to use a connection: one opens it, and the other takes what that one opened
  defp open_once!(name) do
    :global.trans({{__MODULE__, name}, self()}, fn ->
      case State.get_global(@ns, {:conn, name}) do
        %{pid: pid} = conn when is_pid(pid) -> if Process.alive?(pid), do: conn, else: open_from_config!(name)
        _ -> open_from_config!(name)
      end
    end, [node()])
  end

  defp open_from_config!(name) do
    cfg =
      State.get_global(@ns, {:config, name}) ||
        raise RuntimeError, "No database connection registered for '#{name}'"

    case cfg.driver do
      "sqlite" ->
        path = sqlite_path(cfg.dsn)

        if path != ":memory:" and not String.starts_with?(path, "file:") do
          dir = Path.dirname(path)
          if dir != "." and dir != "", do: _ = File.mkdir_p(dir)
        end

        wal = cfg.wal and path != ":memory:"

        pid =
          case Process.whereis(Lyn.Db.PortSupervisor) do
            sup when is_pid(sup) -> DynamicSupervisor.start_child(sup, {SqlitePort, path: path, wal: wal})
            nil -> SqlitePort.start_link(path: path, wal: wal)
          end
          |> case do
            {:ok, p} -> p
            {:error, why} -> raise Error, message: "Can't open the database #{path}: #{open_problem(why)}", code: 14
          end

        conn = %{pid: pid, driver: "sqlite", dsn: cfg.dsn}
        State.put_global(@ns, {:conn, name}, conn)
        conn

      other ->
        raise RuntimeError, "Database driver '#{other}' requires an external adapter; built-in zero-dep driver supports sqlite:"
    end
  end

  defp open_problem({%{__exception__: true} = e, _}), do: Exception.message(e)
  defp open_problem({_code, why}) when is_binary(why), do: why
  defp open_problem(why), do: inspect(why)

  defp parse_driver(dsn) do
    case String.split(dsn, ":", parts: 2) do
      [scheme, _] -> String.downcase(scheme)
      _ -> "sqlite"
    end
  end

  # sqlite:database/app.sqlite is a file in the app's folder
  defp from_project("sqlite:" <> path = dsn) do
    if path == "" or String.starts_with?(path, [":", "file:"]), do: dsn, else: "sqlite:" <> Lyn.Project.expand_path(path)
  end

  defp from_project(dsn), do: dsn

  defp sqlite_path(dsn) do
    case String.split(dsn, ":", parts: 2) do
      ["sqlite", rest] -> rest
      _ -> dsn
    end
  end
end
