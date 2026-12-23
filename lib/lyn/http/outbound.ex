defmodule Lyn.Http.Outbound do
  @moduledoc """
  Hardened outbound HTTP client (H-08, H-31):
  - Never follows redirects (`autoredirect: false`) so auth/API headers never leak cross-host.
  - Enforces TLS certificate + hostname verification (`verify_peer`, system CA bundle).
  - Validates header names (RFC 7230 token) and rejects CR, LF, NUL in names and values.
  - Enforces explicit timeouts.
  """

  @header_name_re ~r/^[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/

  @doc "Validates outgoing header pairs against CR/LF/NUL injection and RFC 7230 field-name syntax."
  def validate_headers!(headers) when is_list(headers) or is_map(headers) do
    Enum.map(headers, fn {k, v} ->
      name = to_string(k)
      val = to_string(v)

      if not Regex.match?(@header_name_re, name) do
        raise ArgumentError, "Invalid outgoing HTTP header name: #{inspect(name)}"
      end

      if String.contains?(name <> val, ["\r", "\n", <<0>>]) do
        raise ArgumentError, "Outgoing HTTP header contains forbidden control characters (CR/LF/NUL)"
      end

      {name, val}
    end)
  end

  @doc "Builds verified Erlang `:ssl` transport options for TLS connections."
  def ssl_opts(host \\ nil) do
    cacerts =
      try do
        :public_key.cacerts_get()
      rescue
        _ -> []
      end

    base = [
      verify: :verify_peer,
      cacerts: cacerts,
      depth: 3,
      customize_hostname_check: [
        match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
      ]
    ]

    if is_binary(host) and host != "" do
      Keyword.put(base, :server_name_indication, String.to_charlist(host))
    else
      base
    end
  end

  @doc """
  Sends an HTTP request without following redirects and with strict TLS verification.
  Returns `{:ok, %{status: int, headers: map, body: binary}}` or `{:error, reason}`.
  Supports injectable `:sender` callback for deterministic tests.

  Addresses on this machine and in private networks are refused, also those that a host name leads to, so that a URL that a
  visitor gives can't reach them. The name is looked up once, and the request goes to the address that was looked at.
  With `max_bytes:`, an answer that is larger is given up: `{:error, :too_large}`. The time limit then also counts for the
  whole of the answer, however slowly it comes: `{:error, :timeout}`.

  `allow_hosts: ["http://10.0.0.5:9000"]` lets through exactly these (scheme, host and port). Pass addresses from your
  own configuration there, never one that came with a request. `resolver: fn host -> [{93, 184, 215, 14}] end` looks up names
  instead of the computer's own way.
  """
  def request(method, url, opts \\ []) when is_binary(url) do
    method_atom = normalize_method(method)
    headers = validate_headers!(Keyword.get(opts, :headers, []))
    body = Keyword.get(opts, :body, "")
    timeout_ms = trunc(Keyword.get(opts, :timeout, 10.0) * 1000)
    sender = Keyword.get(opts, :sender)

    if String.contains?(url, ["\r", "\n", <<0>>]) do
      raise ArgumentError, "Outgoing URL contains control characters"
    end

    cond do
      is_function(sender, 4) ->
        sender.(method_atom, url, headers, body)

      is_function(sender, 1) ->
        sender.(%{method: method_atom, url: url, headers: Map.new(headers), body: body})

      true ->
        case validate_url(url, Keyword.take(opts, [:allow_private, :allow_hosts])) do
          {:error, reason} ->
            {:error, reason}

          :ok ->
            :inets.start()
            :ssl.start()
            uri = %{URI.parse(url) | fragment: nil}
            ask = &send_to(method_atom, uri, &1, headers, body, timeout_ms, Keyword.get(opts, :max_bytes))

            # Addresses of the app's own settings may be private ones
            configured? = opts[:allow_private] == true or allowed_host?(uri, opts)
            resolver = opts[:resolver]

            if configured? and resolver == nil do
              ask.(nil)
            else
              with {:ok, addresses} <- addresses(uri, timeout_ms, resolver || (&lookup/1), configured?), do: first_that_connects(addresses, ask)
            end
        end
    end
  end

  # What the name stands for is looked up once, and the request goes to that very address: a name that gives another answer
  # the next time gains nothing
  defp addresses(uri, timeout_ms, resolver, any?) do
    host = plain_host(uri)

    found =
      case address(host) do
        nil ->
          task = Task.async(fn -> resolver.(host) end)
          with nil <- Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill), do: {:ok, :timeout}

        address ->
          {:ok, [address]}
      end

    case found do
      {:ok, :timeout} -> {:error, :timeout}
      {:ok, []} -> {:error, {:failed_connect, [{:to_address, {String.to_charlist(host), uri.port}}, {:inet, [:inet], :nxdomain}]}}
      {:ok, addresses} -> if any? or Enum.all?(addresses, &(&1 |> plain_address() |> public?())), do: {:ok, addresses}, else: {:error, {:private_ip, host}}
      {:exit, reason} -> {:error, reason}
    end
  end

  # (IPv4 first: not every computer that knows IPv6 addresses can reach them)
  defp lookup(host) do
    for family <- [:inet, :inet6], {:ok, found} <- [:inet.getaddrs(String.to_charlist(host), family)], address <- found, uniq: true, do: address
  end

  defp first_that_connects([address | more], ask) do
    case ask.(address) do
      {:error, {:failed_connect, _}} when more != [] -> first_that_connects(more, ask)
      result -> result
    end
  end

  defp send_to(method, uri, address, headers, body, timeout_ms, max_bytes) do
    named = fn name -> Enum.find_value(headers, fn {k, v} -> if String.downcase(k) == name, do: v end) end
    host = if named.("host"), do: [], else: [{"Host", host_header(uri)}]
    target = if address, do: %{uri | host: address |> :inet.ntoa() |> to_string(), authority: nil}, else: uri
    char_url = target |> URI.to_string() |> String.to_charlist()

    char_headers =
      for {k, v} <- host ++ headers, String.downcase(k) != "content-type", do: {String.to_charlist(k), String.to_charlist(v)}

    req =
      if method in [:get, :head, :delete, :options] and body == "" do
        {char_url, char_headers}
      else
        {char_url, char_headers, String.to_charlist(named.("content-type") || "application/octet-stream"), body}
      end

    http_opts = [
      timeout: timeout_ms,
      connect_timeout: min(timeout_ms, 5_000),
      autoredirect: false,
      # (the certificate has to be for the name, whatever address the request goes to)
      ssl: ssl_opts(uri.host)
    ]

    case max_bytes do
      nil -> :httpc.request(method, req, http_opts, body_format: :binary)
      max -> request_limited(method, req, http_opts, max, timeout_ms)
    end
    |> case do
      {:ok, {{_ver, status, _reason}, resp_headers, resp_body}} -> {:ok, %{status: status, headers: header_map(resp_headers), body: resp_body}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp host_header(%URI{host: host, port: port, scheme: scheme}) do
    host = if String.contains?(host, ":"), do: "[#{host}]", else: host
    if port in [nil, URI.default_port(scheme)], do: host, else: "#{host}:#{port}"
  end

  defp header_map(headers), do: Map.new(headers, fn {k, v} -> {String.downcase(to_string(k)), to_string(v)} end)

  # The answer comes in parts, so that a large or slow one can be given up. In a process of its own: a part may still come
  # after that, and would be taken for something else by whoever asked
  defp request_limited(method, req, http_opts, max, timeout_ms) do
    until = System.monotonic_time(:millisecond) + timeout_ms

    Task.async(fn ->
      with {:ok, ref} <- :httpc.request(method, req, http_opts, sync: false, stream: :self, body_format: :binary) do
        result = receive_parts(ref, max, until, [], 0)
        if match?({:error, _}, result), do: :httpc.cancel_request(ref)
        result
      end
    end)
    |> Task.await(:infinity)
  end

  defp receive_parts(ref, max, until, parts, size) do
    receive do
      {:http, {^ref, :stream_start, _}} -> receive_parts(ref, max, until, parts, size)
      {:http, {^ref, :stream, part}} when size + byte_size(part) > max -> {:error, :too_large}
      {:http, {^ref, :stream, part}} -> receive_parts(ref, max, until, [part | parts], size + byte_size(part))
      # (only a 200 comes in parts)
      {:http, {^ref, :stream_end, headers}} -> {:ok, {{~c"HTTP/1.1", 200, ~c"OK"}, headers, parts |> Enum.reverse() |> IO.iodata_to_binary()}}
      {:http, {^ref, {:error, reason}}} -> {:error, reason}
      {:http, {^ref, {{_, _, _}, _, body} = answer}} -> if byte_size(body) > max, do: {:error, :too_large}, else: {:ok, answer}
    after
      max(0, until - System.monotonic_time(:millisecond)) -> {:error, :timeout}
    end
  end

  @doc """
  Whether an address may be asked, by how it is written: HTTP or HTTPS, and not at this machine or in a private network
  (unless `allow_private: true`). Names aren't looked up here; `request/3` does that when it sends.
  """
  def validate_url(url, opts \\ []) when is_binary(url) do
    uri = URI.parse(url)
    host = plain_host(uri)

    cond do
      uri.scheme not in ["http", "https"] ->
        {:error, {:disallowed_scheme, uri.scheme}}

      host == "" ->
        {:error, :missing_host}

      Keyword.get(opts, :allow_private, false) ->
        :ok

      host == "metadata.google.internal" or link_local?(host) ->
        # Where clouds hand out credentials: nobody's service is there
        {:error, {:private_host, host}}

      allowed_host?(uri, opts) ->
        :ok

      host in ["localhost", "localhost.localdomain"] or String.ends_with?(host, ".localhost") ->
        {:error, {:private_host, host}}

      address(host) != nil and not public?(address(host)) ->
        {:error, {:private_ip, host}}

      true ->
        :ok
    end
  end

  defp allowed_host?(uri, opts), do: origin(uri) in Enum.map(Keyword.get(opts, :allow_hosts, []), &origin(URI.parse(&1)))

  defp plain_host(%URI{host: host}) do
    (host || "") |> String.trim() |> String.downcase() |> String.trim_leading("[") |> String.trim_trailing("]") |> String.trim_trailing(".")
  end

  defp origin(uri), do: {uri.scheme, plain_host(uri), uri.port}

  # An address as a tuple, whichever way it is written (127.1, 0x7f000001, ::ffff:127.0.0.1), or nil for a name
  defp address(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, address} -> plain_address(address)
      _ -> nil
    end
  end

  defp plain_address({0, 0, 0, 0, 0, 0xFFFF, high, low}), do: {div(high, 256), rem(high, 256), div(low, 256), rem(low, 256)}
  defp plain_address(address), do: address

  defp link_local?(host) do
    case address(host) do
      {169, 254, _, _} -> true
      {a, _, _, _, _, _, _, _} when a in 0xFE80..0xFEBF -> true
      _ -> false
    end
  end

  # Not this machine, a private or shared network, the ranges for tests and examples, nor those for many receivers
  defp public?({a, b, c, _}) do
    not (a in [0, 10, 127] or a >= 224 or
           (a == 100 and b in 64..127) or
           (a == 169 and b == 254) or
           (a == 172 and b in 16..31) or
           (a == 192 and b == 168) or
           (a == 192 and b == 0 and c in [0, 2]) or
           (a == 198 and b in 18..19) or
           (a == 198 and b == 51 and c == 100) or
           (a == 203 and b == 0 and c == 113))
  end

  # The addresses given out so far (2000::/3), without those that hold an IPv4 address and those for examples
  defp public?({0x2002, _, _, _, _, _, _, _}), do: false
  defp public?({0x2001, b, _, _, _, _, _, _}) when b < 0x200 or b == 0xDB8, do: false
  defp public?({0x3FFF, b, _, _, _, _, _, _}) when b < 0x1000, do: false
  defp public?({a, _, _, _, _, _, _, _}), do: a in 0x2000..0x3FFF

  defp normalize_method(m) when is_atom(m), do: m
  defp normalize_method(m) when is_binary(m), do: m |> String.trim() |> String.downcase() |> String.to_atom()
end
