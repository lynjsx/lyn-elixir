defmodule Lyn.Test.FakeRedis do
  @moduledoc """
  A Redis for tests: the commands that Lyn sends, over TCP, with a password if one is given. Its scripts are the ones in
  Lyn's source, done in Elixir. Answers go out in small pieces, as they may on a network.
  """
  use GenServer

  def start(opts \\ []) do
    {:ok, pid} = GenServer.start(__MODULE__, opts)
    port = GenServer.call(pid, :port)
    auth = if opts[:password], do: ":#{URI.encode_www_form(opts[:password])}@", else: ""
    %{pid: pid, port: port, url: "redis://#{auth}127.0.0.1:#{port}"}
  end

  def stop(%{pid: pid}), do: if(Process.alive?(pid), do: GenServer.stop(pid), else: :ok)
  def data(%{pid: pid}), do: GenServer.call(pid, :data)
  def commands(%{pid: pid}), do: GenServer.call(pid, :commands)

  @impl true
  def init(opts) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, backlog: 128, ip: {127, 0, 0, 1}])
    server = self()
    spawn_link(fn -> accept(listen, server, opts[:password]) end)
    {:ok, %{listen: listen, data: %{}, commands: []}}
  end

  defp accept(listen, server, password) do
    with {:ok, sock} <- :gen_tcp.accept(listen) do
      pid = spawn(fn -> receive(do: (:go -> serve(sock, server, password, password == nil, ""))) end)
      :gen_tcp.controlling_process(sock, pid)
      send(pid, :go)
      accept(listen, server, password)
    end
  end

  defp serve(sock, server, password, allowed, buf) do
    case Lyn.Redis.decode(buf) do
      {{:ok, [cmd | args]}, rest} ->
        {reply, allowed} =
          case {String.upcase(cmd), allowed} do
            {"AUTH", _} -> if List.last(args) == password, do: {:ok, true}, else: {{:error, "WRONGPASS"}, false}
            {_, false} -> {{:error, "NOAUTH Authentication required."}, false}
            {"SELECT", _} -> {:ok, true}
            {up, _} -> {GenServer.call(server, {up, args}), true}
          end

        send_slowly(sock, IO.iodata_to_binary(encode(reply)))
        serve(sock, server, password, allowed, rest)

      :more ->
        with {:ok, more} <- :gen_tcp.recv(sock, 0), do: serve(sock, server, password, allowed, buf <> more)
    end
  end

  defp send_slowly(sock, <<a::binary-size(7), b::binary-size(5000), rest::binary>>) do
    :gen_tcp.send(sock, a)
    Process.sleep(2)
    :gen_tcp.send(sock, b)
    :gen_tcp.send(sock, rest)
  end

  defp send_slowly(sock, data), do: :gen_tcp.send(sock, data)

  defp encode(:ok), do: "+OK\r\n"
  defp encode(nil), do: "$-1\r\n"
  defp encode({:error, m}), do: ["-", m, "\r\n"]
  defp encode(n) when is_integer(n), do: [":", Integer.to_string(n), "\r\n"]
  defp encode(s) when is_binary(s), do: ["$", Integer.to_string(byte_size(s)), "\r\n", s, "\r\n"]
  defp encode(l) when is_list(l), do: ["*", Integer.to_string(length(l)), "\r\n" | Enum.map(l, &encode/1)]

  @impl true
  def handle_call(:port, _, s), do: {:reply, s.listen |> :inet.port() |> elem(1), s}
  def handle_call(:data, _, s), do: {:reply, Map.new(s.data, fn {k, {v, _}} -> {k, v} end), s}
  def handle_call(:commands, _, s), do: {:reply, Enum.reverse(s.commands), s}

  def handle_call({cmd, args}, _, s) do
    now = now()
    data = Map.reject(s.data, fn {_, {_, until}} -> until != nil and until <= now end)
    {reply, data} = run(cmd, args, data)
    {:reply, reply, %{s | data: data, commands: [[cmd | args] | s.commands]}}
  end

  defp run("GET", [k], d), do: {value(d, k), d}
  defp run("STRLEN", [k], d), do: {byte_size(value(d, k) || ""), d}
  defp run("DEL", keys, d), do: {Enum.count(keys, &Map.has_key?(d, &1)), Map.drop(d, keys)}

  defp run("TTL", [k], d) do
    case d[k] do
      nil -> {-2, d}
      {_, nil} -> {-1, d}
      {_, until} -> {div(until - now() + 999, 1000), d}
    end
  end

  defp run("SET", [k, v | opts], d) do
    until =
      case opts |> Enum.map(&String.upcase/1) |> Enum.chunk_every(2, 1) |> Enum.find(&match?([o, _] when o in ["EX", "PX"], &1)) do
        ["EX", n] -> now() + String.to_integer(n) * 1000
        ["PX", n] -> now() + String.to_integer(n)
        nil -> nil
      end

    cond do
      "NX" in opts and Map.has_key?(d, k) -> {nil, d}
      "XX" in opts and not Map.has_key?(d, k) -> {nil, d}
      true -> {:ok, Map.put(d, k, {v, until})}
    end
  end

  defp run("SCAN", ["0", "MATCH", pattern, "COUNT", _], d) do
    prefix = String.trim_trailing(pattern, "*") |> String.replace("\\", "")
    {["0", d |> Map.keys() |> Enum.filter(&String.starts_with?(&1, prefix))], d}
  end

  defp run("ZRANGEBYSCORE", [k, score, score], d), do: {for({id, text} <- value(d, k) || [], to_string(id) == score, do: text), d}

  defp run("EVAL", [script, n | rest], d) do
    {keys, args} = Enum.split(rest, String.to_integer(n))

    cond do
      script =~ "INCR" and script =~ "ZADD" -> publish(keys, args, d)
      script =~ "ZRANGEBYSCORE" -> since(keys, args, d)
      script =~ "ZREVRANGE" -> newest(keys, args, d)
      script =~ "INCR" -> count(keys, args, d)
      script =~ "DEL" -> if(value(d, hd(keys)) == hd(args), do: {1, Map.delete(d, hd(keys))}, else: {0, d})
    end
  end

  defp run(cmd, _, d), do: {{:error, "ERR unknown command '#{cmd}'"}, d}

  # Lyn.Live.RedisTransport
  defp publish([seq, set], [event | rest], d) do
    id = max(String.to_integer(value(d, seq) || "0") + 1, String.to_integer(List.last(rest)))
    list = (value(d, set) || []) ++ [{id, "{\"id\":#{id}," <> event}]
    {id, d |> Map.put(seq, {Integer.to_string(id), nil}) |> Map.put(set, {list, nil})}
  end

  defp since([seq | sets], [after_id, limit], d) do
    found =
      for set <- sets do
        (value(d, set) || []) |> Enum.filter(&(elem(&1, 0) > String.to_integer(after_id))) |> Enum.take(String.to_integer(limit)) |> Enum.map(&elem(&1, 1))
      end

    {[value(d, seq) || "0" | found], d}
  end

  # (Redis writes a score as it likes: `17` or `1.7e+01`)
  defp newest(sets, [limit], d) do
    {for(set <- sets, do: (value(d, set) || []) |> Enum.reverse() |> Enum.take(String.to_integer(limit)) |> Enum.map(&to_string(elem(&1, 0)))), d}
  end

  # Lyn.Auth.RateLimiter
  defp count([k], [seconds | _], d) do
    {hits, until} = d[k] || {"0", now() + String.to_integer(seconds) * 1000}
    hits = String.to_integer(hits) + 1
    {hits, Map.put(d, k, {Integer.to_string(hits), until})}
  end

  defp value(d, k), do: with({v, _} <- d[k], do: v)
  defp now, do: System.monotonic_time(:millisecond)
end
