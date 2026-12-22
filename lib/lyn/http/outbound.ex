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

  Addresses on this machine and in private networks are refused, so that a URL that a visitor gives can't reach them.
  With `max_bytes:`, an answer that is larger is given up: `{:error, :too_large}`. The time limit then also counts for the
  whole of the answer, however slowly it comes: `{:error, :timeout}`.

  `allow_hosts: ["http://10.0.0.5:9000"]` lets through exactly these (scheme, host and port). Pass addresses from your
  own configuration there, never one that came with a request.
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

            uri = URI.parse(url)
            char_url = String.to_charlist(url)

            content_type =
              Enum.find_value(headers, "application/octet-stream", fn {k, v} ->
                if String.downcase(k) == "content-type", do: v
              end)

            char_headers =
              headers
              |> Enum.reject(fn {k, _} -> String.downcase(k) == "content-type" end)
              |> Enum.map(fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

            req =
              if method_atom in [:get, :head, :delete, :options] and body == "" do
                {char_url, char_headers}
              else
                {char_url, char_headers, String.to_charlist(content_type), body}
              end

            http_opts = [
              timeout: timeout_ms,
              connect_timeout: min(timeout_ms, 5_000),
              autoredirect: false,
              ssl: ssl_opts(uri.host)
            ]

            case Keyword.get(opts, :max_bytes) do
              nil -> :httpc.request(method_atom, req, http_opts, body_format: :binary)
              max -> request_limited(method_atom, req, http_opts, max, timeout_ms)
            end
            |> case do
              {:ok, {{_ver, status, _reason}, resp_headers, resp_body}} -> {:ok, %{status: status, headers: header_map(resp_headers), body: resp_body}}
              {:error, reason} -> {:error, reason}
            end
        end
    end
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

  @doc "H-29: SSRF URL validator refusing non-HTTP(S) schemes and private/loopback/metadata IPs unless `allow_private: true`."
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

      origin(uri) in Enum.map(Keyword.get(opts, :allow_hosts, []), &origin(URI.parse(&1))) ->
        :ok

      host in ["localhost", "localhost.localdomain"] or String.ends_with?(host, ".localhost") ->
        {:error, {:private_host, host}}

      private_ip_host?(host) ->
        {:error, {:private_ip, host}}

      true ->
        :ok
    end
  end

  defp plain_host(%URI{host: host}) do
    (host || "") |> String.trim() |> String.downcase() |> String.trim_leading("[") |> String.trim_trailing("]") |> String.trim_trailing(".")
  end

  defp origin(uri), do: {uri.scheme, plain_host(uri), uri.port}

  # An address as a tuple, whichever way it is written (127.1, 0x7f000001, ::ffff:127.0.0.1), or nil for a name
  defp address(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, {0, 0, 0, 0, 0, 0xFFFF, high, low}} -> {div(high, 256), rem(high, 256), div(low, 256), rem(low, 256)}
      {:ok, address} -> address
      _ -> nil
    end
  end

  defp link_local?(host) do
    case address(host) do
      {169, 254, _, _} -> true
      {a, _, _, _, _, _, _, _} when a in 0xFE80..0xFEBF -> true
      _ -> false
    end
  end

  defp private_ip_host?(host) do
    case address(host) do
      nil -> false
      {a, _, _, _} when a in [0, 10, 127] -> true
      {192, 168, _, _} -> true
      {172, b, _, _} when b in 16..31 -> true
      {100, b, _, _} when b in 64..127 -> true
      {0, 0, 0, 0, 0, 0, 0, last} when last in [0, 1] -> true
      {a, _, _, _, _, _, _, _} when a in 0xFC00..0xFDFF -> true
      _ -> false
    end
  end

  defp normalize_method(m) when is_atom(m), do: m
  defp normalize_method(m) when is_binary(m), do: m |> String.trim() |> String.downcase() |> String.to_atom()
end
