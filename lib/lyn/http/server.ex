defmodule Lyn.Http.Server do
  @moduledoc """
  Zero-dependency pure Erlang/OTP `:gen_tcp` concurrent HTTP/1.1 + native SSE server.
  - Spawns a lightweight BEAM process per incoming socket.
  - Rejects `Content-Length` exceeding limit with `413 Payload Too Large` BEFORE reading body (H-06).
  - Passes real socket peer IP via `:inet.peername/1` as `raw_peer` (H-01, H-12).
  - Streams live Server-Sent Events (`stream_fn`) for `/_lyn/hmr` and `/_lyn/live?stream=1`.
  - Never sends `X-Powered-By` or version banners (H-04).
  """

  alias Lyn.Dev.Activity
  alias Lyn.Http.{App, Request, Response}
  alias Lyn.Routing.Endpoints

  @doc "Returns `{:ok, server}`, or `{:error, reason}` when the port can't be used (`:eaddrinuse`, `:eacces`)."
  def start(app_or_handler, opts \\ []) do
    host = Keyword.get(opts, :host, "127.0.0.1")
    port = Keyword.get(opts, :port, 8080)
    max_body_override = Keyword.get(opts, :max_body_bytes)
    {:ok, ip_tuple} = parse_bind_host(host)

    options = [:binary, {:ip, ip_tuple}, {:packet, :raw}, {:active, false}, {:reuseaddr, true}, {:backlog, 256}]

    with {:ok, listen_sock} <- :gen_tcp.listen(port, options) do
      {:ok, actual_port} = :inet.port(listen_sock)
      if match?(%App{studio: %{}}, app_or_handler), do: Activity.start(app_or_handler.project)

      pid =
        spawn_link(fn ->
          accept_loop(listen_sock, app_or_handler, max_body_override)
        end)

      {:ok, %{pid: pid, socket: listen_sock, host: host, port: actual_port}}
    end
  end

  def stop(%{pid: pid, socket: sock}) do
    _ = :gen_tcp.close(sock)
    if Process.alive?(pid), do: Process.exit(pid, :normal)
    :ok
  end

  defp accept_loop(listen_sock, handler, max_body_override) do
    case :gen_tcp.accept(listen_sock) do
      {:ok, client} ->
        pid =
          spawn(fn ->
            receive do
              :yours -> serve_client(client, handler, max_body_override)
            after
              5_000 -> :gen_tcp.close(client)
            end
          end)

        # Who serves it owns it, and hears when the browser goes away
        _ = :gen_tcp.controlling_process(client, pid)
        send(pid, :yours)
        accept_loop(listen_sock, handler, max_body_override)

      {:error, :closed} ->
        :ok

      {:error, _} ->
        accept_loop(listen_sock, handler, max_body_override)
    end
  end

  defp serve_client(sock, handler, max_body_override) do
    case read_http_request(sock, peer_ip(sock), max_body_override) do
      {:ok, req} ->
        write_http_response(sock, req.method, answer(handler, req))

      {:error, :too_large} ->
        write_http_response(sock, nil, Response.json(%{"error" => "Payload Too Large"}, 413))
        read_away(sock)

      {:error, :bad_request} ->
        write_http_response(sock, nil, Response.text("Bad Request", 400))
        read_away(sock)

      {:error, _} ->
        :ok
    end
  after
    :gen_tcp.close(sock)
  end

  # The visitor is still sending. A connection that is closed with something unread in it is reset, and the answer lost with it:
  # so ours ends first, and what comes is thrown away, for a while and up to a size
  @read_away_ms 10_000
  @read_away_bytes 256 * 1024 * 1024

  defp read_away(sock) do
    _ = :gen_tcp.shutdown(sock, :write)
    read_away(sock, System.monotonic_time(:millisecond) + @read_away_ms, @read_away_bytes)
  end

  defp read_away(sock, until, left) do
    wait = until - System.monotonic_time(:millisecond)

    if wait > 0 and left > 0 do
      with {:ok, bytes} <- :gen_tcp.recv(sock, 0, min(wait, 2_000)), do: read_away(sock, until, left - byte_size(bytes))
    end
  end

  # In a process of its own: one that is linked to it and crashes takes it along, and the visitor still gets an answer
  defp answer(handler, req) do
    {pid, monitor} = spawn_monitor(fn -> exit({:answer, handler |> run(req) |> writable()}) end)

    receive do
      {:DOWN, ^monitor, :process, ^pid, {:answer, %Response{} = resp}} -> resp
      {:DOWN, ^monitor, :process, ^pid, reason} -> crashed(handler, req, reason)
    end
  end

  # An answer whose headers can't be written is a mistake like any other
  defp writable(%Response{} = resp) do
    for cookie <- resp.cookies, do: Response.validate_header_val!("Set-Cookie", cookie)
    %{resp | headers: Response.wire_headers(resp)}
  end

  defp run(%App{} = app, req), do: App.handle(app, req)
  defp run(fun, req) when is_function(fun, 1), do: fun.(req)

  defp crashed(%App{} = app, req, reason), do: App.crashed(app, req, reason)
  defp crashed(_, _, _), do: Response.text("Internal Server Error", 500)

  @doc false
  def peer_ip(sock) do
    case :inet.peername(sock) do
      {:ok, {ip_tuple, _port}} -> :inet.ntoa(ip_tuple) |> to_string()
      # Gone already: nobody knows who that was, so not the developer
      _ -> ""
    end
  end

  defp read_http_request(sock, peer_ip, max_body_override) do
    case read_headers_block(sock, "", 0) do
      {:ok, head_bin, leftover} ->
        case String.split(head_bin, "\r\n") do
          [req_line | hdr_lines] ->
            headers = parse_headers(hdr_lines)

            case String.split(req_line, " ", parts: 3) do
              [method, uri, _ver] when is_map(headers) ->
                ct = Map.get(headers, "content-type", "")
                max_bytes = max_body_override || Endpoints.max_body_bytes(ct)

                # H-06: Reject oversized Content-Length BEFORE buffering body!
                body_mode =
                  case {headers["transfer-encoding"], headers["content-length"]} do
                    {nil, length} -> parse_content_length(length)
                    # Two lengths: a proxy in front may have gone by the other one
                    {_, length} when length != nil -> :error
                    {coding, nil} -> if String.downcase(coding) == "chunked", do: :chunked, else: :error
                  end

                case body_mode do
                  {:ok, cl} when cl > max_bytes ->
                    {:error, :too_large}

                  {:ok, cl} ->
                    case read_exact_body(sock, leftover, cl) do
                      {:ok, body} ->
                        {:ok,
                         Request.new(
                           method: method,
                           uri: uri,
                           headers: headers,
                           body: body,
                           raw_peer: peer_ip
                         )}

                      err ->
                        err
                    end

                  :chunked ->
                    case read_chunked_body(sock, leftover, max_bytes, []) do
                      {:ok, body} ->
                        {:ok,
                         Request.new(
                           method: method,
                           uri: uri,
                           headers: headers,
                           body: body,
                           raw_peer: peer_ip
                         )}

                      err ->
                        err
                    end

                  :error ->
                    {:error, :bad_request}
                end

              _ ->
                {:error, :bad_request}
            end

          _ ->
            {:error, :bad_request}
        end

      err ->
        err
    end
  end

  defp read_headers_block(_sock, _buf, size) when size > 65_536, do: {:error, :bad_request}

  defp read_headers_block(sock, buf, size) do
    case :binary.match(buf, "\r\n\r\n") do
      {pos, 4} ->
        head = binary_part(buf, 0, pos)
        rest = binary_part(buf, pos + 4, byte_size(buf) - pos - 4)
        {:ok, head, rest}

      :nomatch ->
        case :gen_tcp.recv(sock, 0, 10_000) do
          {:ok, chunk} -> read_headers_block(sock, buf <> chunk, size + byte_size(chunk))
          {:error, r} -> {:error, r}
        end
    end
  end

  # A line that isn't "Name: value", or a second Host or length, makes the request a bad one (RFC 9112): left out, or read another
  # way than a proxy in front read it, it could hide who the request is for (see Lyn.Http.LocalVisitor)
  defp parse_headers(lines) do
    pairs =
      Enum.map(lines, fn line ->
        case Regex.run(~r/\A([!#$%&'*+\-.^_`|~0-9A-Za-z]+):([^\r\n]*)\z/, line) do
          [_, name, value] -> {name, String.replace(value, ~r/\A[ \t]+|[ \t]+\z/, "")}
          nil -> :error
        end
      end)

    names = for {name, _} <- pairs, do: String.downcase(name)
    twice? = Enum.any?(["host", "content-length", "transfer-encoding"], fn name -> Enum.count(names, &(&1 == name)) > 1 end)

    if :error in pairs or twice?, do: :error, else: Request.join_headers(pairs)
  end

  defp parse_content_length(nil), do: {:ok, 0}

  # Digits only: "+20" is no length, and another server would read it differently
  defp parse_content_length(s), do: if(s =~ ~r/\A[0-9]{1,18}\z/, do: {:ok, String.to_integer(s)}, else: :error)

  defp read_exact_body(sock, buf, target) do
    with {:ok, body, _} <- read_at_least(sock, buf, target), do: {:ok, body}
  end

  # ...and what came with it: the next piece may be in the same packet
  defp read_at_least(_sock, buf, target) when byte_size(buf) >= target do
    {:ok, binary_part(buf, 0, target), binary_part(buf, target, byte_size(buf) - target)}
  end

  defp read_at_least(sock, buf, target) do
    case :gen_tcp.recv(sock, 0, 15_000) do
      {:ok, chunk} -> read_at_least(sock, buf <> chunk, target)
      {:error, r} -> {:error, r}
    end
  end

  defp read_chunked_body(_sock, _buf, max_bytes, acc) when max_bytes < 0 do
    _ = acc
    {:error, :too_large}
  end

  defp read_chunked_body(sock, buf, max_bytes, acc) do
    case :binary.match(buf, "\r\n") do
      {pos, 2} ->
        hex = binary_part(buf, 0, pos) |> String.split(";") |> hd() |> String.trim()
        rest = binary_part(buf, pos + 2, byte_size(buf) - pos - 2)

        case if(hex =~ ~r/\A[0-9a-fA-F]{1,15}\z/, do: Integer.parse(hex, 16), else: :error) do
          {0, ""} ->
            with :ok <- read_trailers(sock, rest), do: {:ok, IO.iodata_to_binary(Enum.reverse(acc))}

          {len, ""} when len > max_bytes ->
            {:error, :too_large}

          {len, ""} ->
            case read_at_least(sock, rest, len + 2) do
              {:ok, chunk_with_crlf, more} ->
                data = binary_part(chunk_with_crlf, 0, len)
                read_chunked_body(sock, more, max_bytes - len, [data | acc])

              err ->
                err
            end

          _ ->
            {:error, :bad_request}
        end

      :nomatch ->
        case :gen_tcp.recv(sock, 0, 10_000) do
          {:ok, chunk} -> read_chunked_body(sock, buf <> chunk, max_bytes, acc)
          {:error, r} -> {:error, r}
        end
    end
  end

  # The body ends with an empty line, after headers that nobody asked for. An answer before all of it is there could be lost
  defp read_trailers(_sock, buf) when byte_size(buf) > 65_536, do: {:error, :bad_request}
  defp read_trailers(_sock, "\r\n" <> _), do: :ok

  defp read_trailers(sock, buf) do
    with :nomatch <- :binary.match(buf, "\r\n\r\n"),
         {:ok, chunk} <- :gen_tcp.recv(sock, 0, 10_000) do
      read_trailers(sock, buf <> chunk)
    else
      {:error, r} -> {:error, r}
      {_, 4} -> :ok
    end
  end

  # What a HEAD request gets are the headers alone: a body after them would be read as the next answer
  defp write_http_response(sock, method, %Response{stream_fn: stream_fn} = resp) when is_function(stream_fn, 1) do
    :ok = :gen_tcp.send(sock, head(resp, %{}))
    # Who writes is told when the browser goes away, and doesn't wait for one that reads nothing any more
    _ = :inet.setopts(sock, active: :once, send_timeout: 15_000, send_timeout_close: true)

    if method != "HEAD", do: stream_fn.(fn chunk -> :gen_tcp.send(sock, chunk) end)
  end

  defp write_http_response(sock, method, %Response{} = resp) do
    body = resp.body || ""
    # (a handler that leaves the body out for HEAD doesn't say how long it is)
    length = if method == "HEAD" and body == "", do: %{}, else: %{"Content-Length" => Integer.to_string(byte_size(body))}
    _ = :gen_tcp.send(sock, [head(resp, length) | if(method == "HEAD", do: [], else: [body])])
    :ok
  end

  defp head(resp, more) do
    more = Map.put(more, "Connection", "close")
    ours = more |> Map.keys() |> Enum.map(&String.downcase/1)
    headers = resp.headers |> Map.reject(fn {name, _} -> String.downcase(name) in ours end) |> Map.merge(more)
    lines = for {name, value} <- headers, do: "#{name}: #{value}\r\n"
    cookies = for cookie <- resp.cookies, do: "Set-Cookie: #{cookie}\r\n"
    ["HTTP/1.1 #{resp.status} #{status_reason(resp.status)}\r\n", lines, cookies, "\r\n"]
  end

  defp parse_bind_host("localhost"), do: {:ok, {127, 0, 0, 1}}
  defp parse_bind_host("0.0.0.0"), do: {:ok, {0, 0, 0, 0}}

  defp parse_bind_host(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, tuple} -> {:ok, tuple}
      _ -> {:ok, {127, 0, 0, 1}}
    end
  end

  defp status_reason(200), do: "OK"
  defp status_reason(201), do: "Created"
  defp status_reason(204), do: "No Content"
  defp status_reason(301), do: "Moved Permanently"
  defp status_reason(302), do: "Found"
  defp status_reason(303), do: "See Other"
  defp status_reason(304), do: "Not Modified"
  defp status_reason(307), do: "Temporary Redirect"
  defp status_reason(308), do: "Permanent Redirect"
  defp status_reason(400), do: "Bad Request"
  defp status_reason(401), do: "Unauthorized"
  defp status_reason(403), do: "Forbidden"
  defp status_reason(404), do: "Not Found"
  defp status_reason(405), do: "Method Not Allowed"
  defp status_reason(409), do: "Conflict"
  defp status_reason(413), do: "Payload Too Large"
  defp status_reason(415), do: "Unsupported Media Type"
  defp status_reason(422), do: "Unprocessable Entity"
  defp status_reason(429), do: "Too Many Requests"
  defp status_reason(500), do: "Internal Server Error"
  defp status_reason(502), do: "Bad Gateway"
  defp status_reason(503), do: "Service Unavailable"
  defp status_reason(status), do: if(status < 300, do: "OK", else: "Status #{status}")
end
