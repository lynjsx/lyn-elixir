defmodule Lyn.Redis do
  @moduledoc """
  A small Redis client (RESP2 over TCP or TLS) for what Lyn keeps there: the cache, sessions, live events.

      Lyn.Redis.command("redis://:secret@10.0.0.5:6379/0", ["GET", "name"])
      #=> {:ok, "value"} | {:ok, nil} | {:error, "why"}

  Each call opens a connection and closes it; `pipeline/3` sends several commands over one. `rediss://` is TLS, with the
  certificate checked. Errors never hold the address, as it can have a password in it.
  """

  @max_reply 64 * 1024 * 1024

  def command(url, args, opts \\ []) do
    with {:ok, [reply]} <- pipeline(url, [args], opts), do: reply
  end

  @doc "Sends all commands, then reads all replies: `{:ok, [{:ok, value} | {:error, message}]}` or `{:error, message}`."
  def pipeline(url, commands, opts \\ []) do
    timeout = Keyword.get(opts, :timeout, 2000)

    with {:ok, target} <- parse_url(url),
         {:ok, conn} <- connect(target, timeout) do
      try do
        hello = hello(target)
        deadline = System.monotonic_time(:millisecond) + timeout

        with :ok <- send_all(conn, Enum.map(hello ++ commands, &encode/1)),
             {:ok, replies} <- read_replies(conn, length(hello) + length(commands), "", deadline, []) do
          {first, rest} = Enum.split(replies, length(hello))

          case Enum.find(first, &match?({:error, _}, &1)) do
            nil -> {:ok, rest}
            _ -> {:error, "Redis refused the password or the database number"}
          end
        end
      after
        close(conn)
      end
    end
  end

  @doc "A command as Redis reads it."
  def encode(args) when is_list(args) do
    body = Enum.map(args, fn arg -> s = to_string(arg); ["$", Integer.to_string(byte_size(s)), "\r\n", s, "\r\n"] end)
    IO.iodata_to_binary(["*", Integer.to_string(length(args)), "\r\n" | body])
  end

  @doc "Reads one reply: `{{:ok, value} | {:error, message}, rest}`, or `:more` when it isn't all there yet."
  def decode(bin) do
    case :binary.split(bin, "\r\n") do
      [<<type, line::binary>>, rest] -> decode(type, line, rest)
      _ -> :more
    end
  end

  defp decode(?+, line, rest), do: {{:ok, line}, rest}
  defp decode(?-, line, rest), do: {{:error, line}, rest}
  defp decode(?:, line, rest), do: {{:ok, String.to_integer(line)}, rest}
  defp decode(?$, "-1", rest), do: {{:ok, nil}, rest}
  defp decode(?*, "-1", rest), do: {{:ok, nil}, rest}

  defp decode(?$, line, rest) do
    size = String.to_integer(line)

    case rest do
      <<value::binary-size(^size), "\r\n", rest::binary>> -> {{:ok, value}, rest}
      _ -> :more
    end
  end

  defp decode(?*, line, rest), do: decode_items(String.to_integer(line), rest, [])

  defp decode_items(0, rest, acc), do: {{:ok, Enum.reverse(acc)}, rest}

  defp decode_items(n, bin, acc) do
    case decode(bin) do
      {{:ok, item}, rest} -> decode_items(n - 1, rest, [item | acc])
      {{:error, _} = error, rest} -> decode_items(n - 1, rest, [error | acc])
      :more -> :more
    end
  end

  defp parse_url(url) do
    uri = URI.parse(to_string(url))
    db = String.trim_leading(uri.path || "", "/")

    cond do
      uri.scheme not in ["redis", "rediss", "tls"] -> {:error, "A Redis address starts with redis:// or rediss://"}
      db != "" and not Regex.match?(~r/\A\d+\z/, db) -> {:error, "The database in a Redis address is a number"}
      true -> {:ok, %{host: uri.host || "127.0.0.1", port: uri.port || 6379, tls: uri.scheme != "redis", user: uri.userinfo, db: db}}
    end
  end

  defp connect(%{host: host, port: port, tls: tls}, timeout) do
    opts = [:binary, active: false, nodelay: true, send_timeout: timeout, send_timeout_close: true]

    result =
      if tls do
        _ = Application.ensure_all_started(:ssl)
        :ssl.connect(String.to_charlist(host), port, opts ++ Lyn.Http.Outbound.ssl_opts(host), timeout)
      else
        :gen_tcp.connect(String.to_charlist(host), port, opts, timeout)
      end

    case result do
      {:ok, sock} -> {:ok, {if(tls, do: :ssl, else: :gen_tcp), sock}}
      {:error, {:tls_alert, _}} -> {:error, "Redis: the TLS certificate isn't accepted"}
      {:error, reason} -> {:error, "Can't connect to Redis (#{if is_atom(reason), do: reason, else: "error"})"}
    end
  end

  # (a password may have %-escapes in an address)
  defp hello(%{user: user, db: db}) do
    auth =
      case user && String.split(user, ":", parts: 2) do
        none when none in [nil, [""], ["", ""]] -> []
        ["", pass] -> [["AUTH", URI.decode(pass)]]
        [name, pass] -> [["AUTH", URI.decode(name), URI.decode(pass)]]
        [pass] -> [["AUTH", URI.decode(pass)]]
      end

    auth ++ if(db == "", do: [], else: [["SELECT", db]])
  end

  defp send_all({mod, sock}, data) do
    case mod.send(sock, data) do
      :ok -> :ok
      {:error, _} -> {:error, "Lost the connection to Redis"}
    end
  end

  defp read_replies(_conn, 0, _buf, _deadline, acc), do: {:ok, Enum.reverse(acc)}

  defp read_replies({mod, sock} = conn, n, buf, deadline, acc) do
    case decode(buf) do
      {reply, rest} ->
        read_replies(conn, n - 1, rest, deadline, [reply | acc])

      :more when byte_size(buf) > @max_reply ->
        {:error, "The answer of Redis is too large"}

      :more ->
        # What is missing of a large value is read in one go
        case mod.recv(sock, missing(buf), max(0, deadline - System.monotonic_time(:millisecond))) do
          {:ok, more} -> read_replies(conn, n, buf <> more, deadline, acc)
          {:error, :timeout} -> {:error, "Redis didn't answer in time"}
          {:error, _} -> {:error, "Lost the connection to Redis"}
        end
    end
  end

  defp missing(<<"$", _::binary>> = buf) do
    with [<<"$", size::binary>>, rest] <- :binary.split(buf, "\r\n"),
         {n, ""} when n <= @max_reply <- Integer.parse(size) do
      (n + 2 - byte_size(rest)) |> max(0) |> min(8 * 1024 * 1024)
    else
      _ -> 0
    end
  end

  defp missing(_), do: 0

  defp close({mod, sock}), do: mod.close(sock)
end
