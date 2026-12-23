defmodule Lyn.Http.Request do
  @moduledoc """
  Immutable HTTP request value object with trusted-proxy `client_ip/2` (H-12),
  cross-site / CSRF detection `is_cross_site?/1` (H-07), `path_of/1` anti-open-redirect
  normalization (H-09), and bounded raw multipart parsing (`MAX_MULTIPART_PARTS = 1000`, H-06).
  """

  alias Lyn.Config.Env
  alias Lyn.Http.UploadedFile
  alias Lyn.State

  @ns :http_request
  @max_multipart_parts 1000

  def max_multipart_parts, do: @max_multipart_parts

  defstruct method: "GET",
            uri: "/",
            path: "/",
            query: %{},
            headers: %{},
            body: "",
            cookies: %{},
            ip: "127.0.0.1",
            raw_peer: "",
            files: %{},
            form: %{},
            attributes: %{},
            https: false

  @doc """
  `raw_peer` is the address that connected: `Lyn.Http.LocalVisitor` tells the developer from a visitor by it, so a server
  adapter always passes it. Without it (or `ip`) nobody is local.

  `headers` may be a map, or a list in which a name comes more than once: those are joined, so that none hides another.
  """
  def new(opts \\ []) do
    method = Keyword.get(opts, :method, "GET") |> to_string() |> String.upcase()
    uri = Keyword.get(opts, :uri, Keyword.get(opts, :path, "/")) |> to_string()
    path = Keyword.get(opts, :path) || path_of(uri)

    headers = opts |> Keyword.get(:headers, %{}) |> join_headers()

    query =
      case Keyword.get(opts, :query) do
        q when is_map(q) and map_size(q) > 0 -> Map.new(q, fn {k, v} -> {to_string(k), v} end)
        _ -> parse_query_from_uri(uri)
      end

    cookies =
      case Keyword.get(opts, :cookies) do
        c when is_map(c) and map_size(c) > 0 -> Map.new(c, fn {k, v} -> {to_string(k), to_string(v)} end)
        _ -> parse_cookies(Map.get(headers, "cookie", ""))
      end

    body = Keyword.get(opts, :body, "") |> to_string()
    raw_peer = to_string(Keyword.get(opts, :raw_peer) || Keyword.get(opts, :ip))
    ip = Keyword.get(opts, :ip) || client_ip(raw_peer, Map.get(headers, "x-forwarded-for"))

    init_files = Keyword.get(opts, :files, %{})
    init_form = Keyword.get(opts, :form, %{})

    {form, files} =
      if map_size(init_files) == 0 and map_size(init_form) == 0 and body != "" do
        ct = Map.get(headers, "content-type", "") |> String.downcase()

        cond do
          String.starts_with?(ct, "multipart/form-data") ->
            parse_multipart(Map.get(headers, "content-type", ""), body)

          String.starts_with?(ct, "application/x-www-form-urlencoded") ->
            {decode_query(body), %{}}

          true ->
            {%{}, %{}}
        end
      else
        {normalize_form(init_form), normalize_files(init_files)}
      end

    %__MODULE__{
      method: method,
      uri: uri,
      path: path,
      query: query,
      headers: headers,
      body: body,
      cookies: cookies,
      ip: to_string(ip),
      raw_peer: raw_peer,
      files: files,
      form: form,
      attributes: Keyword.get(opts, :attributes, %{}),
      https: !!Keyword.get(opts, :https, false)
    }
  end

  @doc "Headers by their name in lower case. What a client sent in more than one line is joined, as HTTP says."
  def join_headers(headers) do
    Enum.reduce(headers, %{}, fn {k, v}, acc ->
      name = String.downcase(to_string(k))
      Map.update(acc, name, to_string(v), &(&1 <> if(name == "cookie", do: "; ", else: ", ") <> to_string(v)))
    end)
  end

  @doc "H-09: Preserves leading `//` and only strips explicit `scheme://host` from absolute-form request targets."
  def path_of(uri) when is_binary(uri) do
    no_q = uri |> String.split(~r/[?#]/, parts: 2) |> hd()

    cleaned =
      if Regex.match?(~r/^[A-Za-z][A-Za-z0-9+.\-]*:\/\//, no_q) do
        case URI.parse(no_q) do
          %URI{path: p} when is_binary(p) and p != "" -> p
          _ -> "/"
        end
      else
        no_q
      end

    if String.starts_with?(cleaned, "/"), do: cleaned, else: "/" <> cleaned
  end

  def header(%__MODULE__{headers: h}, name, default \\ nil) do
    Map.get(h, String.downcase(to_string(name)), default)
  end

  def bearer_token(%__MODULE__{} = req) do
    case header(req, "authorization") do
      nil ->
        nil

      auth ->
        case Regex.run(~r/^\s*Bearer\s+(.+)\z/i, auth) do
          [_, tok] -> String.trim(tok)
          _ -> nil
        end
    end
  end

  def expects_json?(%__MODULE__{} = req) do
    accept = String.downcase(header(req, "accept", ""))
    ct = String.downcase(header(req, "content-type", ""))
    String.contains?(accept, "application/json") or String.contains?(ct, "application/json") or header(req, "x-lyn-rpc") == "1"
  end

  def json(%__MODULE__{body: ""}), do: nil

  def json(%__MODULE__{body: body}) do
    if Lyn.Runtime.ServerRegistry.json_depth(body) > 64 do
      nil
    else
      case JSON.decode(body) do
        {:ok, map} when is_map(map) -> map
        _ -> nil
      end
    end
  end

  def input(%__MODULE__{} = req, key, default \\ nil) do
    k = to_string(key)

    cond do
      Map.has_key?(req.form, k) -> Map.get(req.form, k)
      (j = json(req)) != nil and Map.has_key?(j, k) -> Map.get(j, k)
      Map.has_key?(req.query, k) -> Map.get(req.query, k)
      true -> default
    end
  end

  def file(%__MODULE__{files: files}, key) do
    case Map.get(files, to_string(key), []) do
      [first | _] -> first
      _ -> nil
    end
  end

  def files(%__MODULE__{files: files}, key), do: Map.get(files, to_string(key), [])
  def has_file?(%__MODULE__{} = req, key), do: (f = file(req, key)) != nil and UploadedFile.valid?(f)
  def all_files(%__MODULE__{files: files}), do: files

  def with_attr(%__MODULE__{attributes: a} = req, key, val), do: %{req | attributes: Map.put(a, key, val)}
  def attr(%__MODULE__{attributes: a}, key, default \\ nil), do: Map.get(a, key, default)

  # --- Trusted Proxies & Client IP (H-12) ---
  def trust_proxies(proxies) when is_list(proxies) do
    State.put_global(@ns, :trusted_proxies, Enum.map(proxies, &to_string/1))
    :ok
  end

  def reset_trusted_proxies do
    State.delete_global(@ns, :trusted_proxies)
    :ok
  end

  def trusted_proxies do
    case State.get_global(@ns, :trusted_proxies) do
      list when is_list(list) ->
        list

      nil ->
        case Env.raw("LYN_TRUSTED_PROXIES") do
          nil -> []
          "" -> []
          s -> s |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
        end
    end
  end

  def set_mesh_client_ip(nil), do: State.pdelete(:lyn_mesh_client_ip)

  def set_mesh_client_ip(ip) when is_binary(ip) do
    if valid_ip?(ip), do: State.pput(:lyn_mesh_client_ip, ip)
    :ok
  end

  def client_ip(peer \\ "127.0.0.1", forwarded_for \\ nil) do
    case State.pget(:lyn_mesh_client_ip) do
      mesh_ip when is_binary(mesh_ip) ->
        mesh_ip

      nil ->
        peer_ip = peer_address(peer)
        trusted = trusted_proxies()

        if trusted == [] or not is_binary(forwarded_for) or String.trim(forwarded_for) == "" or
             not ("*" in trusted or ip_in_ranges?(peer_ip, trusted)) do
          peer_ip
        else
          # Walk X-Forwarded-For right-to-left (H-12)
          hops =
            forwarded_for
            |> String.split(",")
            |> Enum.map(&(String.trim(&1) |> strip_ip_port()))
            |> Enum.reverse()

          walk_xff(hops, trusted, peer_ip)
        end
    end
  end

  # Nobody known connected (a Unix socket): that counts as the proxy on this computer, as far as proxies go
  defp peer_address(peer) when peer in [nil, ""], do: "127.0.0.1"
  defp peer_address(peer), do: strip_ip_port(peer)

  defp walk_xff([], _trusted, fallback), do: fallback

  defp walk_xff([hop | rest], trusted, fallback) do
    if not valid_ip?(hop) do
      fallback
    else
      if ip_in_ranges?(hop, trusted) do
        walk_xff(rest, trusted, hop)
      else
        hop
      end
    end
  end

  def secure?(%__MODULE__{https: true}), do: true

  def secure?(%__MODULE__{} = req) do
    trusted = trusted_proxies()
    peer = peer_address(req.raw_peer)

    if trusted != [] and ("*" in trusted or ip_in_ranges?(peer, trusted)) do
      proto = header(req, "x-forwarded-proto", "") |> String.split(",") |> hd() |> String.trim() |> String.downcase()
      proto == "https"
    else
      false
    end
  end

  @doc "H-07: Detects cross-site browser requests via Sec-Fetch-Site and Origin vs Host."
  def is_cross_site?(%__MODULE__{} = req) do
    sfs = header(req, "sec-fetch-site")
    origin = header(req, "origin")
    host = header(req, "host")

    cond do
      is_binary(sfs) and sfs != "" and not (String.downcase(sfs) in ["same-origin", "none"]) ->
        true

      is_binary(origin) and origin != "" ->
        not same_origin?(origin, host)

      true ->
        false
    end
  end

  def same_origin?(origin, host) when is_binary(origin) and is_binary(host) and host != "" do
    if String.downcase(String.trim(origin)) == "null" do
      false
    else
      uri = URI.parse(origin)

      if is_binary(uri.host) and uri.host != "" do
        def_port = if uri.scheme == "https", do: 443, else: 80
        o_port = uri.port || def_port
        {h_host, h_port} = parse_host_port(host, def_port)
        String.downcase(uri.host) == String.downcase(h_host) and o_port == h_port
      else
        false
      end
    end
  end

  def same_origin?(_, _), do: false

  def parse_host_port(host, default_port) do
    h = String.trim(host)

    cond do
      String.starts_with?(h, "[") ->
        case Regex.run(~r/^\[([^\]]+)\](?::(\d+))?\z/, h) do
          [_, ip] -> {ip, default_port}
          [_, ip, p] -> {ip, String.to_integer(p)}
          _ -> {h, default_port}
        end

      String.contains?(h, ":") ->
        case String.split(h, ":", parts: 2) do
          [name, p] ->
            case Integer.parse(p) do
              {pi, ""} -> {name, pi}
              _ -> {h, default_port}
            end

          _ ->
            {h, default_port}
        end

      true ->
        {h, default_port}
    end
  end

  @doc "H-06: Bounded raw multipart/form-data parser capped at MAX_MULTIPART_PARTS (1000)."
  def parse_multipart(content_type, body) when is_binary(content_type) and is_binary(body) do
    case Regex.run(~r/boundary=(?:"([^"]+)"|([^\s;]+))/i, content_type) do
      [_, b1, b2] ->
        boundary = if b1 != "", do: b1, else: b2
        delim = "--" <> boundary
        chunks = String.split(body, delim, parts: @max_multipart_parts + 2)

        # Discard preamble
        parts =
          case chunks do
            [_preamble | rest] -> Enum.take(rest, @max_multipart_parts)
            _ -> []
          end

        Enum.reduce(parts, {%{}, %{}}, fn part, {form_acc, files_acc} ->
          trimmed = String.trim_leading(part, "\r\n")

          if trimmed == "" or String.starts_with?(trimmed, "--") do
            {form_acc, files_acc}
          else
            split_part =
              case String.split(trimmed, "\r\n\r\n", parts: 2) do
                # (only the line break before the boundary: a file may end in some of its own)
                [h, b] -> {h, String.replace_suffix(b, "\r\n", "")}
                _ ->
                  case String.split(trimmed, "\n\n", parts: 2) do
                    [h, b] -> {h, String.replace_suffix(b, "\n", "")}
                    _ -> nil
                  end
              end

            case split_part do
              nil ->
                {form_acc, files_acc}

              {hdrs_raw, part_body} ->
                hdrs = parse_part_headers(hdrs_raw)
                disp = Map.get(hdrs, "content-disposition", "")

                case Regex.run(~r/\bname="([^"]+)"/i, disp) do
                  [_, raw_name] ->
                    case Regex.run(~r/\bfilename="([^"]*)"/i, disp) do
                      [_, fname] ->
                        if fname == "" and part_body == "" do
                          {form_acc, files_acc}
                        else
                          clean_key = String.trim_trailing(raw_name, "[]")
                          mime = Map.get(hdrs, "content-type", "application/octet-stream")
                          file = UploadedFile.from_bytes(if(fname == "", do: "upload.bin", else: fname), part_body, mime)
                          {form_acc, Map.update(files_acc, clean_key, [file], &(&1 ++ [file]))}
                        end

                      nil ->
                        if String.ends_with?(raw_name, "[]") do
                          k = String.trim_trailing(raw_name, "[]")
                          {Map.update(form_acc, k, [part_body], &(List.wrap(&1) ++ [part_body])), files_acc}
                        else
                          {Map.put(form_acc, raw_name, part_body), files_acc}
                        end
                    end

                  _ ->
                    {form_acc, files_acc}
                end
            end
          end
        end)

      _ ->
        {%{}, %{}}
    end
  end

  defp parse_part_headers(raw) do
    raw
    |> String.split(~r/\r?\n/)
    |> Enum.reduce(%{}, fn line, acc ->
      case String.split(line, ":", parts: 2) do
        [k, v] -> Map.put(acc, String.downcase(String.trim(k)), String.trim(v))
        _ -> acc
      end
    end)
  end

  def parse_cookies(raw) when is_binary(raw) do
    raw
    |> String.split(";")
    |> Enum.reduce(%{}, fn pair, acc ->
      case String.split(String.trim(pair), "=", parts: 2) do
        [k, v] when k != "" ->
          key = String.trim(k)
          if Map.has_key?(acc, key), do: acc, else: Map.put(acc, key, decode_part(String.trim(v)))

        _ ->
          acc
      end
    end)
  end

  defp parse_query_from_uri(uri) do
    case String.split(uri, "?", parts: 2) do
      [_, qs] ->
        qs |> String.split("#", parts: 2) |> hd() |> decode_query()

      _ ->
        %{}
    end
  end

  # As URI.decode_query/1, but a % that starts no escape is a % instead of an error
  defp decode_query(text) do
    for pair <- String.split(text, "&"), pair != "", into: %{} do
      case String.split(pair, "=", parts: 2) do
        [key, value] -> {decode_part(key), decode_part(value)}
        [key] -> {decode_part(key), ""}
      end
    end
  end

  defp decode_part(text), do: text |> String.replace("+", " ") |> decode_path()

  @doc "A part of a path, or of a query, with its escapes decoded. A % that starts no escape stays."
  def decode_path(text), do: Regex.replace(~r/%([0-9a-fA-F]{2})/, text, fn _, hex -> Base.decode16!(hex, case: :mixed) end)

  defp normalize_form(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp normalize_form(_), do: %{}

  defp normalize_files(m) when is_map(m) do
    Map.new(m, fn {k, v} -> {to_string(k), List.wrap(v)} end)
  end

  defp normalize_files(_), do: %{}

  defp strip_ip_port(s) do
    t = String.trim(s)

    cond do
      String.starts_with?(t, "[") ->
        case Regex.run(~r/^\[([^\]]+)\]/, t) do
          [_, ip] -> ip
          _ -> t
        end

      Regex.match?(~r/^\d+\.\d+\.\d+\.\d+:\d+\z/, t) ->
        t |> String.split(":") |> hd()

      true ->
        t
    end
  end

  def valid_ip?(ip) when is_binary(ip) do
    String.valid?(ip) and match?({:ok, _}, :inet.parse_address(String.to_charlist(ip)))
  end

  def ip_in_ranges?(ip, ranges) when is_binary(ip) and is_list(ranges) do
    case :inet.parse_address(String.to_charlist(ip)) do
      {:ok, addr} ->
        Enum.any?(ranges, fn
          "*" -> false
          range -> ip_matches_range?(addr, range)
        end)

      _ ->
        false
    end
  end

  defp ip_matches_range?(addr, range) do
    case String.split(range, "/", parts: 2) do
      [net_s, prefix_s] ->
        with {:ok, net} <- :inet.parse_address(String.to_charlist(net_s)),
             {prefix, ""} <- Integer.parse(prefix_s),
             true <- tuple_size(addr) == tuple_size(net) do
          bits = if tuple_size(addr) == 4, do: 32, else: 128
          clamped = min(max(0, prefix), bits)
          mask_shift = bits - clamped
          addr_int = ip_to_int(addr)
          net_int = ip_to_int(net)
          Bitwise.bsr(addr_int, mask_shift) == Bitwise.bsr(net_int, mask_shift)
        else
          _ -> false
        end

      [exact] ->
        case :inet.parse_address(String.to_charlist(exact)) do
          {:ok, net} -> addr == net
          _ -> false
        end
    end
  end

  defp ip_to_int({a, b, c, d}) do
    Bitwise.bsl(a, 24) + Bitwise.bsl(b, 16) + Bitwise.bsl(c, 8) + d
  end

  defp ip_to_int({a, b, c, d, e, f, g, h}) do
    Enum.reduce([a, b, c, d, e, f, g, h], 0, fn part, acc -> Bitwise.bsl(acc, 16) + part end)
  end
end
