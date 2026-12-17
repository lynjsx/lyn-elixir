defmodule Lyn.Db.SqlitePort do
  @moduledoc """
  GenServer wrapping the zero-dependency `priv/lyn_sqlite_port` C worker process
  over `{:packet, 4}` length-prefixed binary framing.
  """
  use GenServer, restart: :temporary

  @op_open 1
  @op_exec_raw 2
  @op_query 3
  @op_close 4

  @type_null 0
  @type_int 1
  @type_float 2
  @type_text 3
  @type_blob 4

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  def exec_raw(pid, sql, timeout \\ 30_000) do
    GenServer.call(pid, {:exec_raw, sql}, timeout)
  end

  def query(pid, sql, bindings \\ [], timeout \\ 30_000) do
    GenServer.call(pid, {:query, sql, bindings}, timeout)
  end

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
        {:ok, %{port: port, path: path}}

      {:error, reason} ->
        safe_close_port(port)
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:exec_raw, sql}, _from, %{port: port} = state) do
    frame = <<@op_exec_raw, byte_size(sql)::big-unsigned-32, sql::binary>>
    {:reply, send_and_recv(port, frame), state}
  end

  def handle_call({:query, sql, bindings}, _from, %{port: port} = state) do
    encoded_params = encode_bindings(bindings)

    frame =
      IO.iodata_to_binary([
        <<@op_query, byte_size(sql)::big-unsigned-32>>,
        sql,
        <<length(bindings)::big-unsigned-32>>,
        encoded_params
      ])

    {:reply, send_and_recv(port, frame), state}
  end

  def handle_call(:close, _from, %{port: port} = state) do
    _ = send_and_recv(port, <<@op_close>>)
    safe_close_port(port)
    {:stop, :normal, :ok, state}
  end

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

  defp send_and_recv(port, frame) do
    Port.command(port, frame)

    receive do
      {^port, {:data, resp}} ->
        decode_response(resp)

      {^port, {:exit_status, status}} ->
        {:error, {status, "SQLite port exited unexpectedly with status #{status}"}}
    after
      30_000 ->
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

  defp port_binary do
    candidates = [
      Path.join([System.get_env("LYN_PACKAGE_ROOT") || "", "priv", "lyn_sqlite_port"]),
      Path.join([:code.priv_dir(:lyn) |> to_string(), "lyn_sqlite_port"]),
      Path.expand("../../priv/lyn_sqlite_port", __DIR__),
      Path.expand("../../../priv/lyn_sqlite_port", __DIR__)
    ]

    Enum.find(candidates, fn p -> p != "" and File.exists?(p) end) ||
      raise RuntimeError,
            "priv/lyn_sqlite_port binary not found. Run `mix compile` to build the SQLite port driver."
  end
end
