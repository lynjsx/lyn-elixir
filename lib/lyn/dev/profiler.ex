defmodule Lyn.Dev.Profiler do
  @moduledoc """
  Request & SQL Profiler backing Lyn Studio (80-entry atomic ring buffer with `0600`
  permissions and automatic redaction of sensitive headers, keys, RPC args, and SQL bindings).
  """

  alias Lyn.{Auth, Context, Db}
  alias Lyn.Http.{Request, Response}

  @max_entries 80
  @max_queries 50
  @max_body_chars 4096
  @redacted_headers MapSet.new(~w(cookie set-cookie authorization x-csrf-token x-api-key proxy-authorization))
  @secret_key_substrings ~w(password passwd pwd passphrase secret token api_key apikey private_key credit_card cvv ssn)

  defstruct [:cache_dir]

  def new(cache_dir) when is_binary(cache_dir) do
    File.mkdir_p!(cache_dir)
    %__MODULE__{cache_dir: cache_dir}
  end

  def record_compile(%__MODULE__{cache_dir: dir}, duration_ms, compiled_files, total_files) do
    payload = %{
      "durationMs" => Float.round(duration_ms * 1.0, 2),
      "compiledFiles" => compiled_files,
      "totalFiles" => total_files,
      "time" => DateTime.utc_now() |> DateTime.to_iso8601(),
      "timestamp" => System.system_time(:second)
    }

    write_atomic(Path.join(dir, "studio-compile.json"), JSON.encode!(payload))
  end

  def last_compile(%__MODULE__{cache_dir: dir}) do
    case File.read(Path.join(dir, "studio-compile.json")) do
      {:ok, raw} -> case JSON.decode(raw) do {:ok, m} -> m; _ -> nil end
      _ -> nil
    end
  end

  def record_request(%__MODULE__{} = prof, %Request{} = req, %Response{} = resp, duration_ms, queries \\ nil, error \\ nil) do
    qs = queries || Db.query_log()
    secrets = collect_secrets(req)
    redacted_queries = qs |> Enum.take(@max_queries) |> Enum.map(&redact_query(&1, secrets))
    total_sql_ms = redacted_queries |> Enum.map(&(&1["durationMs"] || 0.0)) |> Enum.sum() |> then(&Float.round(&1 * 1.0, 3))

    entry = %{
      "id" => :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower),
      "time" => DateTime.utc_now() |> Calendar.strftime("%H:%M:%S"),
      "timestamp" => System.system_time(:second),
      "method" => req.method,
      "uri" => req.uri,
      "path" => req.path,
      "ip" => req.ip,
      "status" => resp.status,
      "durationMs" => Float.round(duration_ms * 1.0, 2),
      "memoryMb" => Float.round(:erlang.memory(:total) / 1_048_576.0, 2),
      "route" => %{"kind" => route_kind(req.path), "pattern" => req.path, "handler" => "", "params" => %{}},
      "params" => %{
        "query" => redact_value(req.query, 0),
        "body" => redact_body(req),
        "files" => describe_files(req),
        "rpc" => if(req.path == "/_lyn/rpc", do: redact_rpc(req.body), else: nil)
      },
      "headers" => redact_headers(req.headers),
      "context" => %{
        "user" => summarize_user(Auth.user()),
        "isImpersonating" => Auth.impersonating?(),
        "values" => redact_value(Context.snapshot(), 0)
      },
      "response" => %{
        "status" => resp.status,
        "size" => byte_size(resp.body),
        "headers" => redact_headers(resp.headers),
        "preview" => excerpt(resp.body, 512)
      },
      "queryCount" => length(redacted_queries),
      "totalSqlMs" => total_sql_ms,
      "queries" => redacted_queries,
      "error" => error
    }

    append_entry(prof, entry)
  end

  def record_exception(%__MODULE__{} = prof, %Request{} = req, exception, duration_ms) do
    resp = Response.text(Exception.message(exception), 500)
    err_info = %{"class" => inspect(exception.__struct__), "message" => Exception.message(exception)}
    record_request(prof, req, resp, duration_ms, Db.query_log(), err_info)
  end

  def entries(%__MODULE__{cache_dir: dir}) do
    case File.read(Path.join(dir, "studio-profiler.json")) do
      {:ok, raw} -> case JSON.decode(raw) do {:ok, list} when is_list(list) -> list; _ -> [] end
      _ -> []
    end
  end

  def clear(%__MODULE__{cache_dir: dir}) do
    write_atomic(Path.join(dir, "studio-profiler.json"), "[]")
    :ok
  end

  defp append_entry(%__MODULE__{cache_dir: dir} = prof, entry) do
    entry = writable(entry)
    updated = [entry | entries(prof)] |> Enum.take(@max_entries)
    write_atomic(Path.join(dir, "studio-profiler.json"), JSON.encode!(updated))
    entry
  end

  # Requests and answers hold files and other bytes that aren't text, which JSON has no place for
  defp writable(s) when is_binary(s), do: if(String.valid?(s), do: s, else: "(#{byte_size(s)} bytes)")
  defp writable(v) when is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp writable(a) when is_atom(a), do: Atom.to_string(a)
  defp writable(l) when is_list(l), do: Enum.map(l, &writable/1)
  defp writable(m) when is_map(m) and not is_struct(m), do: Map.new(m, fn {k, v} -> {writable(to_string(k)), writable(v)} end)
  defp writable({:blob, b}) when is_binary(b), do: "(#{byte_size(b)} bytes)"
  defp writable(other), do: inspect(other, limit: 20, printable_limit: 200)

  # The start of a text, or nothing but its size when it isn't text. Cutting may split a character in two.
  defp excerpt(bytes, max) do
    start = binary_part(bytes, 0, min(byte_size(bytes), max * 4))

    case :unicode.characters_to_binary(start) do
      text when is_binary(text) -> String.slice(text, 0, max)
      {:incomplete, text, _} -> String.slice(text, 0, max)
      {:error, _, _} -> "(#{byte_size(bytes)} bytes)"
    end
  end

  defp describe_files(req) do
    for {field, files} <- req.files, file <- files do
      %{"field" => field, "name" => file.name, "size" => file.size, "type" => file.mime_type}
    end
  end

  defp write_atomic(path, data) do
    File.mkdir_p!(Path.dirname(path))
    tmp = "#{path}.#{:crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)}.tmp"
    File.write!(tmp, data)
    _ = File.chmod(tmp, 0o600)
    File.rename!(tmp, path)
    :ok
  rescue
    _ -> :ok
  end

  defp route_kind("/_lyn/rpc"), do: "rpc"
  defp route_kind("/api/" <> _), do: "endpoint"
  defp route_kind(_), do: "page"

  def redact_headers(headers) when is_map(headers) do
    Map.new(headers, fn {k, v} ->
      if MapSet.member?(@redacted_headers, String.downcase(to_string(k))), do: {to_string(k), "••••••••"}, else: {to_string(k), v}
    end)
  end

  defp redact_body(req) do
    cond do
      map_size(req.form) > 0 -> redact_value(req.form, 0)
      (j = Request.json(req)) != nil -> redact_value(j, 0)
      map_size(req.files) > 0 -> nil
      req.body != "" -> excerpt(req.body, @max_body_chars)
      true -> nil
    end
  end

  defp redact_rpc(body) do
    case JSON.decode(body) do
      {:ok, %{"batch" => items}} when is_list(items) ->
        %{"batch" => Enum.map(items, &redact_rpc_item/1)}

      {:ok, map} when is_map(map) ->
        redact_rpc_item(map)

      _ ->
        nil
    end
  end

  defp redact_rpc_item(%{"fn" => fn_name} = item) do
    args = Map.get(item, "args", [])
    entry = Lyn.Runtime.ServerRegistry.get(fn_name)

    redacted_args =
      cond do
        is_map(args) ->
          redact_value(args, 0)

        is_list(args) and entry != nil ->
          params = entry.params || []

          args
          |> Enum.with_index()
          |> Enum.map(fn {v, idx} ->
            pname = case Enum.at(params, idx) do %{name: n} -> n; _ -> "" end
            if sensitive_key?(pname), do: "••••••••", else: redact_value(v, 1)
          end)

        is_list(args) ->
          Enum.map(args, fn v -> if is_binary(v), do: "••••••••", else: v end)

        true ->
          args
      end

    %{"fn" => fn_name, "args" => redacted_args}
  end

  defp redact_rpc_item(other), do: redact_value(other, 0)

  defp redact_query(q, secrets) do
    bindings =
      (q["bindings"] || [])
      |> Enum.map(fn v ->
        cond do
          is_binary(v) and (String.starts_with?(v, ["$2a$", "$2b$", "$2y$", "$argon2", "$lyn-pbkdf2-"]) or MapSet.member?(secrets, v)) ->
            "••••••••"

          true ->
            v
        end
      end)

    Map.put(q, "bindings", bindings)
  end

  defp redact_value(_v, depth) when depth > 6, do: "[depth limit]"

  defp redact_value(m, depth) when is_map(m) and not is_struct(m) do
    m
    |> Enum.take(100)
    |> Map.new(fn {k, v} ->
      ks = to_string(k)
      if sensitive_key?(ks), do: {ks, "••••••••"}, else: {ks, redact_value(v, depth + 1)}
    end)
  end

  defp redact_value(l, depth) when is_list(l), do: l |> Enum.take(100) |> Enum.map(&redact_value(&1, depth + 1))
  defp redact_value(s, _depth) when is_binary(s) and byte_size(s) > 1024, do: String.slice(s, 0, 1024) <> "…"
  defp redact_value(other, _depth), do: other

  defp collect_secrets(req) do
    sources = [req.form, Request.json(req) || %{}]

    Enum.reduce(sources, MapSet.new(), fn m, acc ->
      extract_secret_strings(m, acc)
    end)
  end

  defp extract_secret_strings(m, acc) when is_map(m) do
    Enum.reduce(m, acc, fn {k, v}, a ->
      cond do
        sensitive_key?(to_string(k)) and is_binary(v) and v != "" -> MapSet.put(a, v)
        is_map(v) -> extract_secret_strings(v, a)
        true -> a
      end
    end)
  end

  defp extract_secret_strings(_, acc), do: acc

  defp sensitive_key?(k) do
    low = String.downcase(k)
    Enum.any?(@secret_key_substrings, &String.contains?(low, &1))
  end

  defp summarize_user(nil), do: nil

  defp summarize_user(u) when is_map(u) do
    Map.take(u, ["id", "name", "fullName", "email", "role", "status"])
  end
end
