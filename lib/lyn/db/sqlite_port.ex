defmodule Lyn.Db.SqlitePort do
  @moduledoc """
  GenServer wrapping the zero-dependency `priv/lyn_sqlite_port` C worker process
  over `{:packet, 4}` length-prefixed binary framing.

  All processes share the connection, so a transaction has it for itself: between `begin/2` and `finish/2` the statements
  of other processes wait in line, up to 30 seconds. A task works inside the transaction of the process that started it
  (its `$callers`). When the process that holds a transaction dies, it is rolled back.
  """
  use GenServer, restart: :temporary

  @op_open 1
  @op_exec_raw 2
  @op_query 3
  @op_close 4
  @op_read 5
  @op_typed 6

  # Milliseconds that a statement waits for the transaction of another process
  @max_wait 30_000

  # Milliseconds that a statement may take, unless whoever asks says otherwise; 0 is no limit
  @statement_ms 30_000

  @gone "The connection to the database was closed: its program ended or didn't answer. The next statement opens another"

  @type_null 0
  @type_int 1
  @type_float 2
  @type_text 3
  @type_blob 4

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  # The server answers within its own time limits, so callers don't need one
  def exec_raw(pid, sql, ms \\ @statement_ms), do: call(pid, {:exec_raw, sql, ms})
  def query(pid, sql, bindings \\ [], ms \\ @statement_ms), do: call(pid, {:query, sql, bindings, ms})

  @doc """
  One statement that only reads: SQLite refuses it when it writes. Keeps the first `keep` rows, each a list of values,
  and counts them all in `count`. Stopped after `ms` milliseconds.
  """
  def read(pid, sql, keep, ms), do: call(pid, {:read, sql, keep, ms})

  @doc """
  SQL that somebody typed. Stopped after `ms` milliseconds; a transaction that it leaves open is rolled back, and the
  answer is the error -4: what the app writes next would be part of it otherwise.
  """
  def typed(pid, sql, ms), do: call(pid, {:typed, sql, ms})

  @doc "Starts a transaction with `sql` (`BEGIN`) and keeps other processes out until `finish/2`."
  def begin(pid, sql), do: call(pid, {:begin, sql})

  @doc "Ends the transaction with `sql`. A `COMMIT` that fails leaves it open, for a `ROLLBACK`."
  def finish(pid, sql), do: call(pid, {:finish, sql})

  # (an exit would carry the statement and its values into logs)
  defp call(pid, request) do
    GenServer.call(pid, {request, who()}, :infinity)
  catch
    :exit, _ -> {:error, {-1, @gone}}
  end

  defp who, do: [self() | Process.get(:"$callers", [])]

  def close(pid) do
    if Process.alive?(pid) do
      GenServer.call(pid, :close, 5_000)
    else
      :ok
    end
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(opts) do
    path = Keyword.fetch!(opts, :path)
    wal = if Keyword.get(opts, :wal, false), do: 1, else: 0
    bin = port_binary()
    # (its program may die: see :give_up)
    Process.flag(:trap_exit, true)

    port =
      Port.open({:spawn_executable, bin}, [
        :binary,
        {:packet, 4},
        :exit_status,
        :use_stdio
      ])

    frame = <<@op_open, byte_size(path)::big-unsigned-32, path::binary, wal::8>>

    case send_and_recv(port, frame) do
      {:ok, _} ->
        {:ok, %{port: port, path: path, owner: nil, waiting: :queue.new()}}

      {:error, reason} ->
        safe_close_port(port)
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:close, _from, %{port: port} = state) do
    _ = send_and_recv(port, <<@op_close>>)
    safe_close_port(port)
    {:stop, :normal, :ok, state}
  end

  def handle_call({request, who}, from, state) do
    if may_run?(state.owner, who) do
      {reply, state} = run(request, who, state)
      GenServer.reply(from, reply)
      {:noreply, next(state)}
    else
      ref = make_ref()
      timer = Process.send_after(self(), {:waited_too_long, ref}, @max_wait)
      {:noreply, %{state | waiting: :queue.in({ref, timer, request, who, from}, state.waiting)}}
    end
  end

  @impl true
  def handle_info({:DOWN, monitor, :process, pid, _reason}, %{owner: {pid, monitor}} = state) do
    _ = send_and_recv(state.port, raw_frame("ROLLBACK"))
    {:noreply, next(%{state | owner: nil})}
  end

  def handle_info({:waited_too_long, ref}, state) do
    {late, waiting} = Enum.split_with(:queue.to_list(state.waiting), &(elem(&1, 0) == ref))

    for {_ref, _timer, _request, _who, from} <- late do
      GenServer.reply(from, {:error, {-1, "Waited #{div(@max_wait, 1000)} seconds for the transaction of another process"}})
    end

    {:noreply, %{state | waiting: :queue.from_list(waiting)}}
  end

  # (between two statements)
  def handle_info({:EXIT, port, _reason}, %{port: port} = state), do: handle_info(:give_up, state)

  # An answer that never came would be taken for the next statement's: the connection ends, and the next use opens another
  # (those who wait learn it by that: see call/2)
  def handle_info(:give_up, state), do: {:stop, :normal, state}

  def handle_info(_message, state), do: {:noreply, state}

  defp may_run?(nil, _who), do: true
  defp may_run?({owner, _monitor}, who), do: owner in who

  # Lets those who waited have their turn, until one of them starts a transaction
  defp next(%{owner: nil} = state) do
    case :queue.out(state.waiting) do
      {:empty, _} ->
        state

      {{:value, {_ref, timer, request, who, from}}, waiting} ->
        Process.cancel_timer(timer)
        {reply, state} = run(request, who, %{state | waiting: waiting})
        GenServer.reply(from, reply)
        next(state)
    end
  end

  defp next(state), do: state

  defp run({:exec_raw, sql, ms}, _who, state), do: {send_and_recv(state.port, raw_frame(sql, ms), ms), state}

  defp run({:query, sql, bindings, ms}, _who, state) do
    frame =
      IO.iodata_to_binary([
        <<@op_query, ms::big-unsigned-32, byte_size(sql)::big-unsigned-32>>,
        sql,
        <<length(bindings)::big-unsigned-32>>,
        encode_bindings(bindings)
      ])

    {send_and_recv(state.port, frame, ms), state}
  end

  defp run({:read, sql, keep, ms}, _who, state) do
    port = state.port
    tell(port, <<@op_read, keep::big-unsigned-32, ms::big-unsigned-32, byte_size(sql)::big-unsigned-32, sql::binary>>)
    {await(port, ms + 5_000, &decode_read/1), state}
  end

  defp run({:typed, sql, ms}, _who, state) do
    tell(state.port, <<@op_typed, ms::big-unsigned-32, byte_size(sql)::big-unsigned-32, sql::binary>>)
    {await(state.port, ms + 5_000, &decode_response/1), state}
  end

  defp run({:begin, _sql}, _who, %{owner: {_, _}} = state) do
    {{:error, {1, "cannot start a transaction here: this task already runs inside the transaction of the process that started it"}}, state}
  end

  defp run({:begin, sql}, [pid | _], state) do
    case send_and_recv(state.port, raw_frame(sql)) do
      {:ok, _} = ok -> {ok, %{state | owner: {pid, Process.monitor(pid)}}}
      error -> {error, state}
    end
  end

  defp run({:finish, sql}, _who, state) do
    reply = send_and_recv(state.port, raw_frame(sql))

    if state.owner != nil and (match?({:ok, _}, reply) or sql != "COMMIT") do
      Process.demonitor(elem(state.owner, 1), [:flush])
      {reply, %{state | owner: nil}}
    else
      {reply, state}
    end
  end

  defp raw_frame(sql, ms \\ @statement_ms), do: <<@op_exec_raw, ms::big-unsigned-32, byte_size(sql)::big-unsigned-32, sql::binary>>

  @impl true
  def terminate(_reason, %{port: port}) do
    safe_close_port(port)
    :ok
  end

  defp safe_close_port(port) do
    if Port.info(port) != nil do
      Port.close(port)
    end
  catch
    _, _ -> :ok
  end

  # (the program counts the statement's time itself, and answers soon after)
  defp send_and_recv(port, frame, ms \\ @statement_ms) do
    tell(port, frame)
    await(port, if(ms == 0, do: :infinity, else: ms + 5_000), &decode_response/1)
  end

  # (a port that is gone has left a message, which `await/3` finds)
  defp tell(port, frame) do
    Port.command(port, frame)
  rescue
    ArgumentError -> false
  end

  defp await(port, ms, decode) do
    receive do
      {^port, {:data, resp}} ->
        decode.(resp)

      # (its {:EXIT, port, _} comes next)
      {^port, {:exit_status, status}} ->
        {:error, {status, "SQLite port exited unexpectedly with status #{status}"}}

      {:EXIT, ^port, _reason} ->
        send(self(), :give_up)
        {:error, {-1, @gone}}
    after
      ms ->
        send(self(), :give_up)
        {:error, {-1, "SQLite port query timed out"}}
    end
  end

  defp encode_bindings(bindings) do
    Enum.map(bindings, fn
      nil ->
        <<@type_null>>

      true ->
        <<@type_int, 1::big-signed-64>>

      false ->
        <<@type_int, 0::big-signed-64>>

      i when is_integer(i) ->
        <<@type_int, i::big-signed-64>>

      f when is_float(f) ->
        <<@type_float, f::big-float-64>>

      {:blob, b} when is_binary(b) ->
        <<@type_blob, byte_size(b)::big-unsigned-32, b::binary>>

      s when is_binary(s) ->
        <<@type_text, byte_size(s)::big-unsigned-32, s::binary>>

      a when is_atom(a) ->
        s = Atom.to_string(a)
        <<@type_text, byte_size(s)::big-unsigned-32, s::binary>>

      other ->
        raise ArgumentError, "Unsupported SQL binding value: #{inspect(other)}"
    end)
  end

  defp decode_response(<<1, code::big-signed-32, mlen::big-unsigned-32, msg::binary-size(mlen), _::binary>>) do
    {:error, {code, msg}}
  end

  defp decode_response(<<0, col_count::big-unsigned-32, rest::binary>>) do
    {cols, rest} = decode_strings(col_count, rest, [])
    <<row_count::big-unsigned-32, rest::binary>> = rest
    {rows, rest} = decode_rows(row_count, cols, rest, [])
    <<changes::big-signed-64, last_id::big-signed-64, _::binary>> = rest
    {:ok, %{columns: cols, rows: rows, changes: changes, last_insert_rowid: last_id}}
  end

  defp decode_response(other) do
    {:error, {-1, "Malformed SQLite port response (#{byte_size(other)} bytes)"}}
  end

  defp decode_read(<<0, col_count::big-unsigned-32, rest::binary>>) do
    {cols, <<kept::big-unsigned-32, rest::binary>>} = decode_strings(col_count, rest, [])
    {rows, <<count::big-signed-64, _::binary>>} = decode_lists(kept, col_count, rest, [])
    {:ok, %{columns: cols, rows: rows, count: count}}
  end

  defp decode_read(other), do: decode_response(other)

  defp decode_lists(0, _width, rest, acc), do: {Enum.reverse(acc), rest}

  defp decode_lists(n, width, rest, acc) do
    {row, rest} = Enum.map_reduce(List.duplicate(nil, width), rest, fn _, rest -> decode_val(rest) end)
    decode_lists(n - 1, width, rest, [row | acc])
  end

  defp decode_strings(0, rest, acc), do: {Enum.reverse(acc), rest}

  defp decode_strings(n, <<len::big-unsigned-32, str::binary-size(len), rest::binary>>, acc) do
    decode_strings(n - 1, rest, [str | acc])
  end

  defp decode_rows(0, _cols, rest, acc), do: {Enum.reverse(acc), rest}

  defp decode_rows(n, cols, rest, acc) do
    {row, rest} = decode_row_cols(cols, rest, %{})
    decode_rows(n - 1, cols, rest, [row | acc])
  end

  defp decode_row_cols([], rest, map), do: {map, rest}

  defp decode_row_cols([col | cols], rest, map) do
    {val, rest} = decode_val(rest)
    decode_row_cols(cols, rest, Map.put(map, col, val))
  end

  defp decode_val(<<@type_null, rest::binary>>), do: {nil, rest}
  defp decode_val(<<@type_int, v::big-signed-64, rest::binary>>), do: {v, rest}
  defp decode_val(<<@type_float, v::big-float-64, rest::binary>>), do: {v, rest}

  defp decode_val(<<@type_text, len::big-unsigned-32, s::binary-size(len), rest::binary>>),
    do: {s, rest}

  defp decode_val(<<@type_blob, len::big-unsigned-32, b::binary-size(len), rest::binary>>),
    do: {b, rest}

  @doc "The path of `priv/lyn_sqlite_port`, or nil where it wasn't built (there was no C compiler)."
  def program do
    # (never one that happens to be in the current folder)
    named = with root when root not in [nil, ""] <- System.get_env("LYN_PACKAGE_ROOT"), do: [Path.join(root, "priv")], else: (_ -> [])
    folders = named ++ [:code.priv_dir(:lyn) |> to_string(), Path.expand("../../priv", __DIR__), Path.expand("../../../priv", __DIR__)]

    folders |> Enum.map(&(&1 |> Path.join("lyn_sqlite_port") |> Path.expand())) |> Enum.find(&File.regular?/1)
  end

  @doc "Whether the program is there that talks to SQLite."
  def available?, do: program() != nil

  @doc "What to do when it isn't."
  def missing do
    "priv/lyn_sqlite_port binary not found: SQLite needs a C compiler and SQLite's headers. sudo apt install build-essential libsqlite3-dev " <>
      "(Ubuntu, Debian) or xcode-select --install (macOS), then run `mix compile` in Lyn's folder"
  end

  defp port_binary, do: program() || raise(RuntimeError, missing())
end
