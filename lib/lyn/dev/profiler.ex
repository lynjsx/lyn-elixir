defmodule Lyn.Dev.Profiler do
  @moduledoc """
  The requests that Studio's Profiler shows, with their SQL: the last 80, at most 50 queries each, in a file of the cache
  folder that only this user can read. Secrets stay out of it, see `Lyn.Dev.Redact`.
  """

  alias Lyn.{Auth, Context, Db, State}
  alias Lyn.Dev.{Mask, Redact}
  alias Lyn.Http.{Request, Response, SafeJson}
  alias Lyn.Runtime.ServerRegistry

  @max_entries 80
  @max_queries 50
  @max_body 4096
  @max_preview 512

  defstruct [:cache_dir]

  def new(cache_dir) when is_binary(cache_dir), do: %__MODULE__{cache_dir: cache_dir}

  # --- What is running --------------------------------------------------------------------------------------------------

  @doc "Says what answers this request: a page, an endpoint or a server function, and the values its address gave."
  def note_route(kind, pattern, handler, params \\ %{}) do
    State.pput(:lyn_route, %{"kind" => kind, "pattern" => pattern, "handler" => handler, "params" => params})
  end

  # --- Recording --------------------------------------------------------------------------------------------------------

  def record_compile(%__MODULE__{} = profiler, duration_ms, compiled_files, total_files) do
    write(compile_file(profiler), %{
      "durationMs" => rounded(duration_ms),
      "compiledFiles" => compiled_files,
      "totalFiles" => total_files,
      "time" => clock(),
      "timestamp" => now()
    })
  end

  @doc "The last time files were compiled, or nil."
  def last_compile(%__MODULE__{} = profiler) do
    with %{} = compile <- read(compile_file(profiler)), do: compile, else: (_ -> nil)
  end

  @doc "Keeps a request and its answer. A request is never answered with an error because of this."
  def record_request(%__MODULE__{} = profiler, %Request{} = req, %Response{} = resp, duration_ms, queries \\ nil, error \\ nil) do
    entry = entry(req, resp, duration_ms, queries || Db.query_log(), error)

    # Two requests that end together must both be kept
    :global.trans({{__MODULE__, profiler.cache_dir}, self()}, fn -> write(entries_file(profiler), Enum.take([entry | entries(profiler)], @max_entries)) end, [node()])
    :ok
  end

  def record_exception(%__MODULE__{} = profiler, %Request{} = req, exception, duration_ms, stacktrace \\ []) do
    where = Enum.find_value(stacktrace, "", fn entry -> info = elem(entry, tuple_size(entry) - 1); if info[:file], do: " (#{info[:file]}:#{info[:line] || 0})" end)
    record_request(profiler, req, Response.text("", 500), duration_ms, nil, "#{inspect(exception.__struct__)}: #{Exception.message(exception)}#{where}")
  end

  @doc "The requests kept, the newest first."
  def entries(%__MODULE__{} = profiler) do
    case read(entries_file(profiler)) do
      list when is_list(list) -> Enum.filter(list, &is_map/1)
      _ -> []
    end
  end

  def clear(%__MODULE__{} = profiler) do
    _ = File.rm(entries_file(profiler))
    :ok
  end

  # --- One request ------------------------------------------------------------------------------------------------------

  defp entry(req, resp, duration_ms, queries, error) do
    route = State.pget(:lyn_route)
    route_params = (route && route["params"]) || %{}
    {kind, body} = body(req)
    {body, in_arguments} = if kind == :fields, do: arguments(body), else: {body, []}

    secrets =
      Enum.uniq(in_arguments ++ Redact.secrets(req.query) ++ Redact.secrets(route_params) ++ if(kind == :fields, do: Redact.secrets(body), else: []))
      |> List.delete(Redact.mask())

    shown = if kind == :text, do: body_text(body, secrets), else: Redact.value(body, secrets)

    %{
      "id" => Base.encode16(:crypto.strong_rand_bytes(4), case: :lower),
      "time" => clock(),
      "timestamp" => now(),
      "method" => req.method,
      "uri" => Redact.text(req.uri, secrets),
      "path" => req.path |> Redact.forget(secrets) |> Mask.urls(),
      "ip" => req.ip,
      "status" => resp.status,
      "durationMs" => rounded(duration_ms),
      "memoryMb" => rounded(:erlang.memory(:total) / 1_048_576),
      "route" => route && Redact.value(route, secrets),
      "params" => %{
        "query" => Redact.value(req.query, secrets),
        "route" => Redact.value(route_params, secrets),
        "body" => shown,
        "rpc" => if(is_map(body) and (is_map_key(body, "fn") or is_map_key(body, "batch")), do: shown)
      },
      "headers" => Redact.headers(req.headers, secrets),
      "context" => %{
        "user" => asked(fn -> user(secrets) end),
        "isImpersonating" => asked(&Auth.impersonating?/0) == true,
        "values" => Redact.value(Context.snapshot(), secrets)
      },
      "response" => %{
        "status" => resp.status,
        "size" => byte_size(resp.body),
        "headers" => Redact.headers(resp.headers, secrets),
        "preview" => preview(resp.body, secrets)
      },
      "queryCount" => length(queries),
      "totalSqlMs" => queries |> Enum.map(&(&1["durationMs"] || 0)) |> Enum.sum() |> rounded(),
      "queries" => for(query <- Enum.take(queries, @max_queries), do: query(query, secrets)),
      "error" => error && error |> Mask.message() |> Redact.text(secrets)
    }
  end

  defp query(query, secrets) do
    %{
      "connection" => to_string(query["connection"]),
      "sql" => Redact.statement(query["sql"], secrets),
      "bindings" => Redact.bindings(query["sql"], query["bindings"] || [], secrets),
      "durationMs" => query["durationMs"],
      "rows" => query["rows"],
      "time" => query["time"]
    }
  end

  # The fields of the request, or its text when it has none that can be read
  defp body(%Request{} = req) do
    cond do
      map_size(req.form) > 0 or map_size(req.files) > 0 -> {:fields, Map.merge(req.form, files(req))}
      String.trim(req.body) == "" -> {:none, nil}
      # (JSON that was sent as text, too)
      json = decoded(req.body) -> {:fields, json}
      true -> {:text, req.body}
    end
  end

  defp files(req) do
    for {field, files} <- req.files, into: %{} do
      {field, for(file <- List.wrap(files), do: "#{file.name} (#{file.mime_type}, #{file.size} bytes)")}
    end
  end

  # An object or a list, or nil
  defp decoded(text) do
    if String.trim_leading(text) |> String.starts_with?(["{", "["]) and ServerRegistry.json_depth(text) <= 64 do
      with {:ok, json} when is_map(json) or is_list(json) <- JSON.decode(text), do: json, else: (_ -> nil)
    end
  rescue
    _ -> nil
  end

  # Server functions take their arguments by position, so their names are those of the function. Of a function that isn't
  # known, no text is kept. Gives the payload without secrets, and what they were
  defp arguments(%{"batch" => calls} = payload) when is_list(calls) do
    {shown, secrets} = calls |> Enum.map(&arguments/1) |> Enum.unzip()
    {%{payload | "batch" => shown}, List.flatten(secrets)}
  end

  defp arguments(%{"fn" => name, "args" => args} = payload) when is_list(args) do
    names = with true <- is_binary(name), %{params: params} <- ServerRegistry.get(name), do: Enum.map(params || [], & &1.name), else: (_ -> nil)

    {shown, secrets} =
      args
      |> Enum.with_index()
      |> Enum.map(fn {value, i} ->
        secret? = if names, do: Redact.sensitive?(Enum.at(names, i) || List.last(names) || ""), else: is_binary(value)
        if secret?, do: {Redact.mask(), Redact.secrets(value, true)}, else: {value, []}
      end)
      |> Enum.unzip()

    {%{payload | "args" => shown}, List.flatten(secrets)}
  end

  defp arguments(payload), do: {payload, []}

  defp body_text(body, secrets) do
    part = Redact.cut(body, @max_body)

    cond do
      not String.valid?(part) -> Redact.size(body)
      byte_size(body) > @max_body -> Redact.text(part, secrets) <> "… (truncated)"
      true -> Redact.text(part, secrets)
    end
  end

  defp preview("", _secrets), do: nil

  defp preview(body, secrets) do
    if json = byte_size(body) <= 1_000_000 && decoded(body) do
      Redact.value(json, secrets)
    else
      part = Redact.cut(body, 16 * @max_preview)

      if String.valid?(part) do
        # (before the cut, which could leave half a secret)
        text = Redact.forget(part, secrets)
        Redact.text(Redact.cut(text, @max_preview), secrets) <> if(byte_size(text) > @max_preview, do: "…", else: "")
      else
        Redact.size(body)
      end
    end
  end

  defp user(secrets) do
    with %{} = user <- Auth.user(), summary when summary != %{} <- Map.take(Auth.account(user) || user, ["id", "name", "fullName", "email", "role", "status"]) do
      Redact.value(summary, secrets)
    else
      _ -> nil
    end
  end

  # (nil while sessions or accounts can't be read: the page itself may not need them)
  defp asked(question) do
    question.()
  rescue
    _ -> nil
  end

  # --- Files ------------------------------------------------------------------------------------------------------------

  defp entries_file(profiler), do: Path.join(profiler.cache_dir, "studio-profiler.json")
  defp compile_file(profiler), do: Path.join(profiler.cache_dir, "studio-compile.json")

  defp read(path) do
    with {:ok, text} <- File.read(path), {:ok, json} <- JSON.decode(text), do: json, else: (_ -> nil)
  end

  # Without a word when the folder can't be written: Studio works without a profiler
  defp write(path, term) do
    tmp = "#{path}.#{Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)}.tmp"

    with :ok <- File.mkdir_p(Path.dirname(path)), :ok <- File.write(tmp, "", [:exclusive]), :ok <- File.chmod(tmp, 0o600), :ok <- File.write(tmp, SafeJson.encode(term)) do
      File.rename(tmp, path)
    end

    :ok
  end

  defp rounded(number), do: Float.round(number * 1.0, 2)
  defp now, do: System.system_time(:millisecond) / 1000
  defp clock, do: :calendar.local_time() |> NaiveDateTime.from_erl!() |> Calendar.strftime("%H:%M:%S")
end
