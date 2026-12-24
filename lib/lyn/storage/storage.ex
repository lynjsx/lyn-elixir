defmodule Lyn.Storage.LocalDisk do
  @moduledoc """
  Hardened local filesystem storage disk (H-17, H-30):
  - Atomic temp-file + rename writes.
  - Blocks `..`, backslashes, NUL bytes, AND symlink escapes (verifies nearest existing ancestor resolves within root).
  - HMAC-SHA256 expiring temporary URLs (`VERB:path:exp`) checked with `Env.check_secret!` and `:crypto.hash_equals/2`.
  """

  alias Lyn.Config.Env

  defstruct root: nil, base_url: "/storage", signing_key: nil

  def new(root, opts \\ []) when is_binary(root) do
    File.mkdir_p!(root)

    %__MODULE__{
      root: Path.expand(root),
      base_url: Keyword.get(opts, :base_url, "/storage") |> String.trim_trailing("/"),
      signing_key: Keyword.get(opts, :signing_key)
    }
  end

  def sanitize!(path, allow_empty \\ false) when is_binary(path) do
    if String.contains?(path, [<<0>>, "\\"]) do
      raise ArgumentError, "Storage path contains forbidden character (NUL or backslash)"
    end

    segs = String.split(path, "/", trim: true)

    if Enum.any?(segs, &(&1 == "..")) do
      raise ArgumentError, "Storage path traversal ('..') is forbidden: #{inspect(path)}"
    end

    clean = segs |> Enum.reject(&(&1 == ".")) |> Enum.join("/")

    if clean == "" and not allow_empty do
      raise ArgumentError, "Storage path cannot be empty"
    end

    clean
  end

  @doc "H-30: Resolves path and ensures nearest existing ancestor does not symlink outside root."
  def resolve!(%__MODULE__{root: root}, path, allow_empty \\ false) do
    clean = sanitize!(path, allow_empty)
    root_real = realpath(root)
    full = if clean == "", do: root_real, else: Path.join(root_real, clean)

    probe = nearest_existing_or_link(full)
    probe_real = realpath(probe)

    if probe_real != root_real and not String.starts_with?(probe_real, root_real <> "/") do
      raise ArgumentError, "Storage path escapes disk root via symlink: #{inspect(path)}"
    end

    full
  end

  def put(%__MODULE__{} = d, path, contents, _metadata \\ %{}) when is_binary(contents) do
    full = resolve!(d, path)
    File.mkdir_p!(Path.dirname(full))
    tmp = "#{full}.#{:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower)}.tmp"

    try do
      File.write!(tmp, contents)
      File.rename!(tmp, full)
      true
    rescue
      e ->
        _ = File.rm(tmp)
        reraise e, __STACKTRACE__
    end
  end

  def get(%__MODULE__{} = d, path) do
    full = resolve!(d, path)
    if File.regular?(full), do: File.read!(full), else: nil
  end

  def exists?(%__MODULE__{} = d, path) do
    full = resolve!(d, path)
    File.regular?(full)
  end

  def size(%__MODULE__{} = d, path) do
    full = resolve!(d, path)

    case File.stat(full) do
      {:ok, %{size: sz, type: :regular}} -> sz
      _ -> nil
    end
  end

  def delete(%__MODULE__{} = d, path) do
    full = resolve!(d, path)

    if File.regular?(full) do
      File.rm!(full)
      true
    else
      false
    end
  end

  def list(%__MODULE__{} = d, prefix \\ "") do
    clean_prefix = sanitize!(prefix, true)
    base = resolve!(d, clean_prefix, true)
    root_real = realpath(d.root)

    if File.dir?(base) do
      Path.wildcard(Path.join([base, "**", "*"]))
      |> Enum.filter(&File.regular?/1)
      |> Enum.map(fn p ->
        real = realpath(p)
        if String.starts_with?(real, root_real <> "/"), do: Path.relative_to(real, root_real), else: nil
      end)
      |> Enum.reject(&is_nil/1)
      |> Enum.sort()
    else
      []
    end
  end

  def url(%__MODULE__{base_url: base_url}, path) do
    clean = sanitize!(path)
    encoded = clean |> String.split("/") |> Enum.map_join("/", &URI.encode_www_form/1) |> String.replace("+", "%20")
    "#{base_url}/#{encoded}"
  end

  def temporary_url(%__MODULE__{} = d, path, ttl_seconds \\ 900, method \\ "GET", now \\ nil) do
    clean = sanitize!(path)
    key = signing_key!(d)
    ts = now || System.system_time(:second)
    exp = ts + max(1, trunc(ttl_seconds))
    verb = method |> to_string() |> String.upcase()
    sig = :crypto.mac(:hmac, :sha256, key, "#{verb}:#{clean}:#{exp}") |> Base.encode16(case: :lower)
    "#{url(d, clean)}?expires=#{exp}&method=#{verb}&signature=#{sig}"
  end

  def verify_temporary_url(%__MODULE__{} = d, path, expires, signature, method \\ "GET", now \\ nil)
      when is_binary(signature) do
    ts = now || System.system_time(:second)

    if not is_integer(expires) or expires < ts do
      false
    else
      try do
        clean = sanitize!(path)
        key = signing_key!(d)
        verb = method |> to_string() |> String.upcase()
        expected = :crypto.mac(:hmac, :sha256, key, "#{verb}:#{clean}:#{expires}") |> Base.encode16(case: :lower)
        byte_size(signature) == byte_size(expected) and :crypto.hash_equals(signature, expected)
      rescue
        _ -> false
      end
    end
  end

  defp signing_key!(%__MODULE__{signing_key: sk}) do
    raw = sk || Env.raw("APP_KEY") || ""
    Env.check_secret!(raw, "LocalDisk signing key (APP_KEY)")
  end

  defp nearest_existing_or_link(path) do
    cond do
      match?({:ok, _}, File.lstat(path)) -> path
      Path.dirname(path) == path -> path
      true -> nearest_existing_or_link(Path.dirname(path))
    end
  end

  defp realpath(path), do: resolve_links(Path.expand(path), 0)
  defp resolve_links(path, depth) when depth > 20, do: path

  defp resolve_links(path, depth) do
    case File.read_link(path) do
      {:ok, target} ->
        resolve_links(Path.expand(target, Path.dirname(path)), depth + 1)

      {:error, _} ->
        parent = Path.dirname(path)
        if parent == path, do: path, else: Path.join(resolve_links(parent, depth + 1), Path.basename(path))
    end
  end
end

defmodule Lyn.Storage.S3Disk do
  @moduledoc """
  Zero-dependency AWS Signature Version 4 S3/R2/MinIO storage disk using `Lyn.Http.Outbound`
  (no redirects, verified TLS, H-31).
  """

  alias Lyn.Http.Outbound
  alias Lyn.Storage.LocalDisk

  defstruct bucket: nil,
            region: "us-east-1",
            access_key: nil,
            secret_key: nil,
            endpoint: nil,
            path_style: true,
            public_url: nil,
            timeout: 10.0,
            http_sender: nil

  def new(opts) do
    region = Keyword.get(opts, :region, "us-east-1")

    %__MODULE__{
      bucket: Keyword.fetch!(opts, :bucket),
      region: region,
      access_key: Keyword.fetch!(opts, :access_key),
      secret_key: Keyword.fetch!(opts, :secret_key),
      endpoint: Keyword.get(opts, :endpoint) || "https://s3.#{region}.amazonaws.com",
      path_style: Keyword.get(opts, :path_style, true),
      public_url: Keyword.get(opts, :public_url),
      timeout: Keyword.get(opts, :timeout, 10.0),
      http_sender: Keyword.get(opts, :http_sender)
    }
  end

  def put(%__MODULE__{} = d, path, contents, metadata \\ %{}) do
    key = LocalDisk.sanitize!(path)
    extra = Map.put_new(metadata, "Content-Type", "application/octet-stream")

    case signed_request(d, :put, key, "", extra, contents) do
      {:ok, %{status: status}} -> status in 200..299
      {:error, reason} -> raise RuntimeError, "S3 PUT error: #{inspect(reason)}"
    end
  end

  def get(%__MODULE__{} = d, path) do
    key = LocalDisk.sanitize!(path)

    case signed_request(d, :get, key, "", %{}, "") do
      {:ok, %{status: 404}} -> nil
      {:ok, %{status: s, body: body}} when s in 200..299 -> body
      {:ok, %{status: s}} -> raise RuntimeError, "S3 GET failed with HTTP #{s}"
      {:error, reason} -> raise RuntimeError, "S3 GET error: #{inspect(reason)}"
    end
  end

  def exists?(%__MODULE__{} = d, path) do
    key = LocalDisk.sanitize!(path)

    case signed_request(d, :head, key, "", %{}, "") do
      {:ok, %{status: s}} -> s in 200..299
      _ -> false
    end
  end

  def size(%__MODULE__{} = d, path) do
    key = LocalDisk.sanitize!(path)

    case signed_request(d, :head, key, "", %{}, "") do
      {:ok, %{status: s, headers: h}} when s in 200..299 ->
        case Integer.parse(Map.get(h, "content-length", "")) do
          {n, ""} -> n
          _ -> nil
        end

      _ ->
        nil
    end
  end

  def delete(%__MODULE__{} = d, path) do
    key = LocalDisk.sanitize!(path)

    case signed_request(d, :delete, key, "", %{}, "") do
      {:ok, %{status: s}} -> s in 200..299 or s == 404
      _ -> false
    end
  end

  def list(%__MODULE__{} = d, prefix \\ "") do
    clean_p = LocalDisk.sanitize!(prefix, true)
    list_pages(d, clean_p, nil, MapSet.new(), [])
  end

  defp list_pages(d, prefix, token, seen, acc) do
    params = [{"list-type", "2"}]
    params = if prefix != "", do: params ++ [{"prefix", prefix}], else: params
    params = if token, do: params ++ [{"continuation-token", token}], else: params
    qs = canonical_query(params)

    case signed_request(d, :get, "", qs, %{}, "") do
      {:ok, %{status: s, body: body}} when s in 200..299 ->
        keys =
          Regex.scan(~r/<Key>([^<]*)<\/Key>/, body)
          |> Enum.map(fn [_, k] -> decode_xml(k) end)

        acc2 = acc ++ keys
        truncated? = String.contains?(body, "<IsTruncated>true</IsTruncated>")

        next_tok =
          case Regex.run(~r/<NextContinuationToken>([^<]+)<\/NextContinuationToken>/, body) do
            [_, t] -> decode_xml(t)
            _ -> nil
          end

        if truncated? and next_tok != nil and not MapSet.member?(seen, next_tok) do
          list_pages(d, prefix, next_tok, MapSet.put(seen, next_tok), acc2)
        else
          Enum.sort(acc2)
        end

      {:ok, %{status: s}} ->
        raise RuntimeError, "S3 ListObjectsV2 failed with HTTP #{s}"

      {:error, reason} ->
        raise RuntimeError, "S3 ListObjectsV2 error: #{inspect(reason)}"
    end
  end

  def url(%__MODULE__{public_url: pub} = d, path) do
    key = LocalDisk.sanitize!(path)

    if is_binary(pub) and pub != "" do
      "#{String.trim_trailing(pub, "/")}/#{aws_encode_path(key)}"
    else
      {full_url, _host, _canon_uri} = build_target(d, key)
      full_url
    end
  end

  def temporary_url(%__MODULE__{} = d, path, ttl_seconds \\ 900, method \\ "GET", now \\ nil) do
    key = LocalDisk.sanitize!(path)
    dt = if now, do: DateTime.from_unix!(now), else: DateTime.utc_now()
    amz_date = Calendar.strftime(dt, "%Y%m%dT%H%M%SZ")
    date_stamp = Calendar.strftime(dt, "%Y%m%d")
    scope = "#{date_stamp}/#{d.region}/s3/aws4_request"
    expires = min(604_800, max(1, trunc(ttl_seconds)))
    verb = method |> to_string() |> String.upcase()

    {base_url, host, canon_uri} = build_target(d, key)

    qs =
      canonical_query([
        {"X-Amz-Algorithm", "AWS4-HMAC-SHA256"},
        {"X-Amz-Credential", "#{d.access_key}/#{scope}"},
        {"X-Amz-Date", amz_date},
        {"X-Amz-Expires", Integer.to_string(expires)},
        {"X-Amz-SignedHeaders", "host"}
      ])

    canon_req = "#{verb}\n#{canon_uri}\n#{qs}\nhost:#{host}\n\nhost\nUNSIGNED-PAYLOAD"
    sig = compute_sigv4(d.secret_key, date_stamp, d.region, amz_date, scope, canon_req)
    "#{base_url}?#{qs}&X-Amz-Signature=#{sig}"
  end

  defp signed_request(d, method, key, qs, extra_headers, body) do
    dt = DateTime.utc_now()
    amz_date = Calendar.strftime(dt, "%Y%m%dT%H%M%SZ")
    date_stamp = Calendar.strftime(dt, "%Y%m%d")
    scope = "#{date_stamp}/#{d.region}/s3/aws4_request"
    verb = method |> Atom.to_string() |> String.upcase()
    payload_hash = :crypto.hash(:sha256, body) |> Base.encode16(case: :lower)

    {base_url, host, canon_uri} = build_target(d, key)
    full_url = if qs == "", do: base_url, else: "#{base_url}?#{qs}"

    base_hdrs = %{
      "host" => host,
      "x-amz-content-sha256" => payload_hash,
      "x-amz-date" => amz_date
    }

    extra_low = Map.new(extra_headers, fn {k, v} -> {String.downcase(to_string(k)), to_string(v)} end)
    all_hdrs = Map.merge(extra_low, base_hdrs)
    sorted_keys = all_hdrs |> Map.keys() |> Enum.sort()
    signed_headers = Enum.join(sorted_keys, ";")
    canon_headers = Enum.map_join(sorted_keys, "\n", fn k -> "#{k}:#{String.trim(all_hdrs[k])}" end) <> "\n"

    canon_req = "#{verb}\n#{canon_uri}\n#{qs}\n#{canon_headers}\n#{signed_headers}\n#{payload_hash}"
    sig = compute_sigv4(d.secret_key, date_stamp, d.region, amz_date, scope, canon_req)
    auth = "AWS4-HMAC-SHA256 Credential=#{d.access_key}/#{scope}, SignedHeaders=#{signed_headers}, Signature=#{sig}"

    send_hdrs = Map.put(all_hdrs, "authorization", auth) |> Map.to_list()
    Outbound.request(method, full_url, headers: send_hdrs, body: body, timeout: d.timeout, sender: d.http_sender, allow_hosts: [full_url])
  end

  defp compute_sigv4(secret, date_stamp, region, amz_date, scope, canon_req) do
    hash = :crypto.hash(:sha256, canon_req) |> Base.encode16(case: :lower)
    string_to_sign = "AWS4-HMAC-SHA256\n#{amz_date}\n#{scope}\n#{hash}"

    k_date = :crypto.mac(:hmac, :sha256, "AWS4" <> secret, date_stamp)
    k_region = :crypto.mac(:hmac, :sha256, k_date, region)
    k_service = :crypto.mac(:hmac, :sha256, k_region, "s3")
    k_signing = :crypto.mac(:hmac, :sha256, k_service, "aws4_request")
    :crypto.mac(:hmac, :sha256, k_signing, string_to_sign) |> Base.encode16(case: :lower)
  end

  defp build_target(%__MODULE__{endpoint: ep, bucket: bucket, path_style: path_style}, key) do
    uri = URI.parse(ep)
    port_suffix = if uri.port && uri.port not in [80, 443], do: ":#{uri.port}", else: ""
    enc_key = if key == "", do: "", else: aws_encode_path(key)

    if path_style do
      host = "#{uri.host}#{port_suffix}"
      canon_uri = if enc_key == "", do: "/#{aws_uri_encode(bucket)}", else: "/#{aws_uri_encode(bucket)}/#{enc_key}"
      {"#{uri.scheme}://#{host}#{canon_uri}", host, canon_uri}
    else
      host = "#{bucket}.#{uri.host}#{port_suffix}"
      canon_uri = if enc_key == "", do: "/", else: "/#{enc_key}"
      {"#{uri.scheme}://#{host}#{canon_uri}", host, canon_uri}
    end
  end

  defp aws_encode_path(path), do: path |> String.split("/") |> Enum.map_join("/", &aws_uri_encode/1)

  defp aws_uri_encode(str) do
    for <<b <- str>>, into: "" do
      if (b >= ?A and b <= ?Z) or (b >= ?a and b <= ?z) or (b >= ?0 and b <= ?9) or b in [?-, ?_, ?., ?~] do
        <<b>>
      else
        "%" <> (Integer.to_string(b, 16) |> String.pad_leading(2, "0") |> String.upcase())
      end
    end
  end

  defp canonical_query(pairs) do
    pairs
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.map_join("&", fn {k, v} -> "#{aws_uri_encode(k)}=#{aws_uri_encode(v)}" end)
  end

  defp decode_xml(s) do
    # (in one go: "&amp;lt;" is the text "&lt;")
    Regex.replace(~r/&(?:amp|lt|gt|quot|apos);/, s, &%{"&amp;" => "&", "&lt;" => "<", "&gt;" => ">", "&quot;" => "\"", "&apos;" => "'"}[&1])
  end
end

defmodule Lyn.Storage do
  @moduledoc "Unified Storage facade managing local and S3/R2/MinIO disks."

  alias Lyn.State
  alias Lyn.Storage.{LocalDisk, S3Disk}

  @ns :storage

  def configure(disks, default \\ "local") when is_map(disks) do
    Enum.each(disks, fn {name, disk} -> register(name, disk) end)
    State.put_global(@ns, :default, to_string(default))
    :ok
  end

  def register(name, disk, make_default \\ false) do
    k = to_string(name)
    State.put_global(@ns, {:disk, k}, disk)
    if make_default, do: State.put_global(@ns, :default, k)
    :ok
  end

  def fake(disk_name \\ "local", signing_key \\ "test-signing-key-0123456789abcdef0123456789") do
    dir = Path.join(System.tmp_dir!(), "lyn-storage-fake-#{:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower)}")
    d = LocalDisk.new(dir, signing_key: signing_key)
    register(disk_name, d, true)
    d
  end

  def disk(name \\ nil) do
    k = to_string(name || State.get_global(@ns, :default, "local"))

    case State.get_global(@ns, {:disk, k}) do
      nil ->
        d = LocalDisk.new(Lyn.Project.expand_path("storage"))
        register(k, d)
        d

      d ->
        d
    end
  end

  def put(path, contents, metadata \\ %{}, disk_name \\ nil), do: dispatch(disk(disk_name), :put, [path, contents, metadata])
  def get(path, disk_name \\ nil), do: dispatch(disk(disk_name), :get, [path])
  def exists?(path, disk_name \\ nil), do: dispatch(disk(disk_name), :exists?, [path])
  def size(path, disk_name \\ nil), do: dispatch(disk(disk_name), :size, [path])
  def delete(path, disk_name \\ nil), do: dispatch(disk(disk_name), :delete, [path])
  def list(prefix \\ "", disk_name \\ nil), do: dispatch(disk(disk_name), :list, [prefix])
  def url(path, disk_name \\ nil), do: dispatch(disk(disk_name), :url, [path])
  def temporary_url(path, ttl \\ 900, method \\ "GET", disk_name \\ nil), do: dispatch(disk(disk_name), :temporary_url, [path, ttl, method])

  def reset do
    State.clear_global(@ns)
    :ok
  end

  defp dispatch(%LocalDisk{} = d, fun, args), do: apply(LocalDisk, fun, [d | args])
  defp dispatch(%S3Disk{} = d, fun, args), do: apply(S3Disk, fun, [d | args])
end
