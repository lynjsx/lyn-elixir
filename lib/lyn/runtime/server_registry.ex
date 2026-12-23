defmodule Lyn.Runtime.ServerRegistry do
  @moduledoc """
  Direct Server Function (RPC) registry & `POST /_lyn/rpc` dispatcher (H-02, H-06, H-07, H-13, H-18, H-24).
  Answers only for the functions the browser code of some `.lynx` file calls (`register_calls/3`); any other function it
  knows is for the app's own code, endpoints and the admin console, and unknown to a caller from outside.
  Enforces POST, JSON Content-Type, `X-Lyn-Rpc: 1`, `Sec-Fetch-Site`, `Origin` vs `Host`,
  body limit (1 MiB), JSON depth 64, batch max 100, strict parameter type checking & coercion,
  no extra/unknown args, attribute guards, and microservice mesh delegation.
  """

  alias Lyn.Admin.AdminPanel
  alias Lyn.Auth
  alias Lyn.Config.Env
  alias Lyn.Dev.{ErrorPage, Profiler}
  alias Lyn.Http.{Attributes, Request, Response}
  alias Lyn.Runtime.{Failure, RpcError}
  alias Lyn.Service.{Mesh, ServiceAuth}
  alias Lyn.State
  alias Lyn.Validation.ValidationError

  @ns :server_registry
  @calls :server_calls
  @header "x-lyn-rpc"
  @max_batch 100
  @default_max_body 1_048_576
  @max_json_depth 64

  def header, do: @header
  def max_batch, do: @max_batch
  def max_body_bytes, do: State.get_global(@ns, :max_body_bytes, @default_max_body)

  def configure(opts \\ []) do
    Enum.each(opts, fn {k, v} -> State.put_global(@ns, k, v) end)
    :ok
  end

  # H-02: Debug details are ALWAYS false in production
  def debug? do
    not Env.is_production?() and State.get_global(@ns, :debug, false)
  end

  def register(fqn, entry) when is_binary(fqn) and is_map(entry) do
    key = String.downcase(fqn)
    stored = Map.put(entry, :fqn, fqn)
    State.put_global(@ns, {:fn, key}, stored)
    # find/1 and find/2 have one name, and are two functions
    State.put_global(@ns, {:fn_arity, key, length(Map.get(entry, :params) || [])}, stored)

    # Also index by Elixir module name (`Mod.NameLynx.fn_name`) for aliased cross-file RPC calls
    if mod = Map.get(entry, :module) do
      mod_s =
        case mod do
          a when is_atom(a) -> a |> Atom.to_string() |> String.replace_prefix("Elixir.", "")
          b when is_binary(b) -> b
          _ -> nil
        end

      fn_name = Map.get(entry, :name)

      if is_binary(mod_s) and is_binary(fn_name) do
        alt_key = String.downcase("#{mod_s}.#{fn_name}")
        if alt_key != key, do: State.put_global(@ns, {:fn_alias, alt_key}, key)
      end
    end

    :ok
  end

  @doc "Forgets a function that `file` no longer has. One with the same name from another file stays."
  def unregister(fqn, file) when is_binary(fqn) do
    key = String.downcase(fqn)

    case State.get_global(@ns, {:fn, key}) do
      %{file: ^file} ->
        State.delete_global(@ns, {:fn, key})
        for {{:fn_alias, _} = alias_key, ^key} <- State.list_global(@ns), do: State.delete_global(@ns, alias_key)
        :ok

      _ ->
        :ok
    end
  end

  def get(fqn) when is_binary(fqn) do
    key = String.downcase(fqn)

    case State.get_global(@ns, {:fn, key}) do
      nil ->
        case State.get_global(@ns, {:fn_alias, key}) do
          nil -> nil
          real_key -> State.get_global(@ns, {:fn, real_key})
        end

      entry ->
        entry
    end
  end

  @doc """
  Says which server functions the browser code of a compiled file calls: `[{name, number of arguments, line}]` (the line
  may be left out). It replaces what the same file said before, so a function that lost its last caller is closed again.
  """
  def register_calls(module, file, calls) when is_atom(module) and is_list(calls) do
    State.put_global(@calls, module, %{file: file, on_disk: File.regular?(file), calls: calls})
    :ok
  end

  @doc "Where browser code calls a function: `[{file, line or nil}]`, in order."
  def callers(entry) do
    names = names_of(entry)
    params = Map.get(entry, :params) || []
    given = Enum.count(params, &(not Map.get(&1, :optional, false)))..length(params)

    for {_, %{calls: calls} = from} <- State.list_global(@calls),
        lines = for(call <- calls, elem(call, 0) in names, elem(call, 1) in given, do: line_of(call)),
        lines != [],
        # (a file that is gone calls nothing)
        not from.on_disk or File.regular?(from.file),
        line <- lines,
        uniq: true,
        do: {from.file, line}
  end

  defp line_of({_, _, line}), do: line
  defp line_of({_, _}), do: nil

  # The names browser code has for a function: by its folder, and by its module where that is aliased
  defp names_of(entry) do
    module = entry |> Map.get(:module) |> to_string() |> String.replace_prefix("Elixir.", "")
    [entry.fqn, "#{module}.#{Map.get(entry, :name)}"]
  end

  @doc "Whether a function can be called over RPC."
  def callable?(entry), do: callers(entry) != []

  # The function an RPC may run under this very name, or nil. The console's own calls between services may run any.
  defp callable(fn_name, args) do
    with %{} = last <- get(fn_name), true <- fn_name in names_of(last) do
      key = String.downcase(last.fqn)
      same_name = for {{:fn_arity, ^key, n}, entry} <- State.list_global(@ns), entry.fqn == last.fqn, do: {n, entry}
      open = for {n, entry} <- Enum.sort(same_name), State.pget(:lyn_admin_granted, false) or callable?(entry), do: {n, entry}
      count = if is_list(args), do: length(args), else: map_size(args)

      case Enum.find(open, List.last(open), fn {n, _} -> n >= count end) do
        {_, entry} -> entry
        nil -> nil
      end
    else
      _ -> nil
    end
  end

  def all do
    State.list_global(@ns)
    |> Enum.filter(fn {k, _} -> match?({:fn, _}, k) end)
    |> Enum.map(fn {_, v} -> v end)
  end

  def reset do
    State.clear_global(@ns)
    State.clear_global(@calls)
    :ok
  end

  @doc "Handles an incoming HTTP `POST /_lyn/rpc` request with full CSRF/origin/size/depth/auth checks."
  def handle(%Request{} = req) do
    max_bytes = max_body_bytes()
    content_type = (Request.header(req, "content-type") || "") |> String.split(";") |> hd() |> String.trim() |> String.downcase()
    rpc_hdr = Request.header(req, @header)
    sec_fetch = Request.header(req, "sec-fetch-site")
    origin = Request.header(req, "origin")
    host = Request.header(req, "host")
    content_len = Request.header(req, "content-length")

    cond do
      req.method != "POST" ->
        Response.json(%{"ok" => false, "error" => "Method not allowed"}, 405, %{"Allow" => "POST"})

      content_type != "application/json" ->
        Response.json(%{"ok" => false, "error" => "Content-Type must be application/json"}, 415)

      rpc_hdr != "1" ->
        Response.json(%{"ok" => false, "error" => "Missing X-Lyn-Rpc header"}, 403)

      is_binary(sec_fetch) and sec_fetch != "" and not (String.downcase(sec_fetch) in ["same-origin", "none"]) ->
        Response.json(%{"ok" => false, "error" => "Cross-site RPC request blocked"}, 403)

      is_binary(origin) and origin != "" and not same_origin_host?(origin, host) ->
        Response.json(%{"ok" => false, "error" => "Origin mismatch"}, 403)

      byte_size(req.body) > max_bytes or exceeds_content_length?(content_len, max_bytes) ->
        Response.json(%{"ok" => false, "error" => "Request body too large"}, 413)

      true ->
        with :ok <- check_mesh_service_auth(req),
             {:ok, payload} <- decode_rpc_json(req.body) do
          dispatch_payload(payload, req)
        else
          {:error, status, msg} ->
            Response.json(%{"ok" => false, "error" => msg}, status)
        end
    end
  end

  defp check_mesh_service_auth(req) do
    hop =
      case Request.header(req, "x-lyn-hop") do
        nil -> 0
        s -> case Integer.parse(s) do {i, _} -> i; _ -> 0 end
      end

    if Code.ensure_loaded?(Mesh), do: Mesh.set_current_hop(hop)

    self_svc = if Code.ensure_loaded?(Mesh), do: Mesh.self_name(), else: nil

    if is_binary(self_svc) and self_svc != "" and self_svc != "gateway" do
      case ServiceAuth.verify_request(req, audience: self_svc) do
        {:ok, claims} ->
          if is_map(claims["user"]), do: Auth.set_propagated_user(claims["user"])
          if is_binary(claims["ip"]), do: Request.set_mesh_client_ip(claims["ip"])
          # The caller checked the console's authorization, which only it can
          if claims["console"] === true, do: State.pput(:lyn_admin_granted, true)
          :ok

        {:error, status, msg} ->
          {:error, status, msg}
      end
    else
      :ok
    end
  end

  defp decode_rpc_json(body) do
    if json_depth(body) > @max_json_depth do
      {:error, 400, "JSON nesting depth exceeds maximum (#{@max_json_depth})"}
    else
      case JSON.decode(body) do
        {:ok, map} when is_map(map) -> {:ok, map}
        _ -> {:error, 400, "Invalid JSON RPC body"}
      end
    end
  end

  defp dispatch_payload(%{"batch" => items}, req) when is_list(items) do
    Profiler.note_route("rpc", "batch", "batch")

    cond do
      items == [] ->
        Response.json(%{"ok" => false, "error" => "Batch cannot be empty"}, 400)

      length(items) > @max_batch ->
        Response.json(%{"ok" => false, "error" => "Batch exceeds maximum of #{@max_batch} calls"}, 400)

      true ->
        results =
          Enum.map(items, fn
            %{"fn" => fn_name} = item when is_binary(fn_name) ->
              args = Map.get(item, "args", [])

              case invoke(fn_name, args, req) do
                {:ok, result} ->
                  %{"ok" => true, "result" => result}

                {:error, status, msg, data} ->
                  err = %{"ok" => false, "error" => msg, "status" => status}
                  if data, do: Map.put(err, "data", data), else: err
              end

            _ ->
              %{"ok" => false, "error" => "Invalid batch entry", "status" => 400}
          end)

        Response.json(%{"ok" => true, "results" => results}, 200)
    end
  end

  defp dispatch_payload(%{"fn" => fn_name} = payload, req) when is_binary(fn_name) do
    Profiler.note_route("rpc", fn_name, fn_name)
    args = Map.get(payload, "args", [])

    case invoke(fn_name, args, req) do
      {:ok, result} ->
        Response.json(%{"ok" => true, "result" => result}, 200)

      {:error, status, msg, data} ->
        body = %{"ok" => false, "error" => msg}
        body = if data, do: Map.put(body, "data", data), else: body
        Response.json(body, status)
    end
  end

  defp dispatch_payload(_, _req) do
    Response.json(%{"ok" => false, "error" => "Missing 'fn' in RPC payload"}, 400)
  end

  def invoke(fn_name, args, req) when is_binary(fn_name) do
    cond do
      not Regex.match?(~r/^[A-Za-z_][A-Za-z0-9_]*([\.\\][A-Za-z_][A-Za-z0-9_]*)*\z/, fn_name) ->
        {:error, 404, "Server function '#{fn_name}' not found", nil}

      not (is_list(args) or is_map(args)) ->
        {:error, 400, "RPC 'args' must be a list or object", nil}

      true ->
        case callable(fn_name, args) do
          nil ->
            {:error, 404, "Server function '#{fn_name}' not found", nil}

          entry ->
            do_invoke(entry, args, req)
        end
    end
  end

  defp do_invoke(entry, args, req) do
    if guard_allows?(entry.fqn, args), do: execute_entry(entry, args, req), else: {:error, 403, "Forbidden", nil}
  end

  defp execute_entry(entry, args, req) do
    # Remote microservice forwarding if @service points elsewhere
    svc = Map.get(entry, :service)

    if is_binary(svc) and svc != "" and Code.ensure_loaded?(Mesh) and Mesh.should_forward?(svc) do
      case AdminPanel.check_call(entry, req) do
        :ok -> Mesh.forward_rpc(svc, entry.fqn, args, req, console: AdminPanel.admin_only?(entry))
        {:unauthenticated, _} -> {:error, 401, "Unauthenticated", nil}
        {:forbidden, msg} -> {:error, 403, msg, nil}
      end
    else
      try do
        bound_args = bind_arguments!(entry.params || [], args, entry.fqn)

        result =
          Attributes.call_for_rpc(entry, bound_args, req, fn ->
            apply(entry.handler, bound_args)
          end)

        {:ok, normalize_rpc_result(result)}
      rescue
        e in ValidationError ->
          {:error, 422, e.message, e.data}

        e in RpcError ->
          {:error, e.status, e.message, e.data}

        e ->
          failed(entry, e, req)
      catch
        # (an exit, as of a call to a process that took too long, or a throw)
        kind, reason -> failed(entry, Failure.of(kind, reason, __STACKTRACE__), req)
      end
    end
  end

  defp failed(entry, e, req) do
    case map_exception(e) do
      %RpcError{} = re ->
        {:error, re.status, re.message, re.data}

      _ ->
        report(e, "RPC #{entry.fqn}")
        {:error, 500, ErrorPage.told(e, req, "Server function #{entry.fqn}() failed"), nil}
    end
  end

  @doc "H-24: Strict positional & named argument binding with type checking and coercion."
  def bind_arguments!(params, args, fn_name) when is_list(args) do
    required_count = Enum.count(params, &(not Map.get(&1, :optional, false)))
    max_count = length(params)
    given = length(args)

    if given < required_count do
      raise RpcError.new("Too few arguments for #{fn_name}(): expected at least #{required_count}, got #{given}", 400)
    end

    if given > max_count do
      raise RpcError.new("Too many arguments for #{fn_name}(): expected at most #{max_count}, got #{given}", 400)
    end

    params
    |> Enum.with_index()
    |> Enum.map(fn {p, idx} ->
      if idx < given do
        coerce_arg!(Enum.at(args, idx), p)
      else
        Map.get(p, :default)
      end
    end)
  end

  def bind_arguments!(params, args, fn_name) when is_map(args) do
    str_args = Map.new(args, fn {k, v} -> {to_string(k), v} end)
    known = MapSet.new(Enum.map(params, &to_string(&1.name)))

    unknown =
      str_args
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(known, &1))

    if unknown != [] do
      raise RpcError.new("Unknown named argument(s) for #{fn_name}(): #{Enum.join(unknown, ", ")}", 400)
    end

    Enum.map(params, fn p ->
      pname = to_string(p.name)

      cond do
        Map.has_key?(str_args, pname) ->
          coerce_arg!(Map.get(str_args, pname), p)

        Map.get(p, :optional, false) ->
          Map.get(p, :default)

        true ->
          raise RpcError.new("Missing required argument '#{pname}' for #{fn_name}()", 400)
      end
    end)
  end

  defp coerce_arg!(val, %{type: nil}), do: val
  defp coerce_arg!(val, %{type: :any}), do: val
  defp coerce_arg!(val, %{type: :mixed}), do: val

  defp coerce_arg!(nil, %{nullable: true}), do: nil
  defp coerce_arg!(nil, %{name: name, type: t}), do: raise(RpcError.new("Argument '#{name}' cannot be null (expected #{t})", 400))

  defp coerce_arg!(val, %{name: name, type: t}) do
    case t do
      t when t in [:int, :integer, "int", "integer"] ->
        cond do
          is_integer(val) -> val
          is_float(val) and Float.floor(val) == val -> trunc(val)
          true -> raise RpcError.new("Argument '#{name}' must be an integer", 400)
        end

      t when t in [:float, :number, "float", "number"] ->
        cond do
          is_float(val) -> val
          is_integer(val) -> val * 1.0
          true -> raise RpcError.new("Argument '#{name}' must be a float", 400)
        end

      t when t in [:string, :binary, "string", "binary"] ->
        if is_binary(val), do: val, else: raise(RpcError.new("Argument '#{name}' must be a string", 400))

      t when t in [:bool, :boolean, "bool", "boolean"] ->
        if is_boolean(val), do: val, else: raise(RpcError.new("Argument '#{name}' must be a boolean", 400))

      t when t in [:list, :array, "list", "array"] ->
        if is_list(val) or is_map(val), do: val, else: raise(RpcError.new("Argument '#{name}' must be a list/array", 400))

      t when t in [:map, :object, "map", "object"] ->
        if is_map(val), do: val, else: raise(RpcError.new("Argument '#{name}' must be a map/object", 400))

      _ ->
        val
    end
  end

  defp normalize_rpc_result(%Lyn.Db.Model{} = rec), do: Lyn.Db.Model.to_map(rec)
  defp normalize_rpc_result(list) when is_list(list), do: Enum.map(list, &normalize_rpc_result/1)
  defp normalize_rpc_result(map) when is_map(map) and not is_struct(map),
    do: Map.new(map, fn {k, v} -> {to_string(k), normalize_rpc_result(v)} end)
  defp normalize_rpc_result(a) when is_atom(a) and a not in [nil, true, false], do: Atom.to_string(a)
  defp normalize_rpc_result(other), do: other

  @doc "Whether the app's own guard for RPC lets this function be called with these arguments."
  def guard_allows?(fqn, args) do
    case State.get_global(@ns, :guard) do
      guard when is_function(guard, 2) -> guard.(fqn, args) === true
      _ -> true
    end
  end

  @doc "The `RpcError` that the app's exception mapper makes of an error, or nil."
  def map_exception(e) do
    case State.get_global(@ns, :exception_mapper) do
      fun when is_function(fun, 1) -> fun.(e)
      _ -> nil
    end
  end

  @doc "Whether the app has said where errors go."
  def logs?, do: is_function(State.get_global(@ns, :logger), 2)

  def report(e, context \\ "") do
    case State.get_global(@ns, :logger) do
      fun when is_function(fun, 2) -> fun.(e, context)
      _ -> :ok
    end
  end

  defp same_origin_host?(origin, host) when is_binary(origin) and is_binary(host) and host != "" do
    if String.downcase(String.trim(origin)) == "null" do
      false
    else
      uri = URI.parse(origin)

      if is_binary(uri.host) and uri.host != "" do
        origin_port = uri.port || if(uri.scheme == "https", do: 443, else: 80)
        {h_name, h_port} = split_host_port(host, if(uri.scheme == "https", do: 443, else: 80))
        String.downcase(uri.host) == String.downcase(h_name) and origin_port == h_port
      else
        false
      end
    end
  end

  defp same_origin_host?(_, _), do: false

  defp split_host_port(host, default_port) do
    trimmed = String.trim(host)

    cond do
      String.starts_with?(trimmed, "[") ->
        case Regex.run(~r/^\[([^\]]+)\](?::(\d+))?\z/, trimmed) do
          [_, h] -> {h, default_port}
          [_, h, p] -> {h, String.to_integer(p)}
          _ -> {trimmed, default_port}
        end

      String.contains?(trimmed, ":") ->
        case String.split(trimmed, ":", parts: 2) do
          [h, p] ->
            case Integer.parse(p) do
              {pi, ""} -> {h, pi}
              _ -> {trimmed, default_port}
            end

          _ ->
            {trimmed, default_port}
        end

      true ->
        {trimmed, default_port}
    end
  end

  defp exceeds_content_length?(nil, _max), do: false

  defp exceeds_content_length?(len_str, max) do
    case Integer.parse(String.trim(len_str)) do
      {n, ""} -> n > max
      _ -> false
    end
  end

  @doc "Measures maximum JSON array/object nesting depth without decoding (H-06)."
  def json_depth(bin) when is_binary(bin), do: scan_depth(bin, 0, 0, false, false)

  defp scan_depth(<<>>, _cur, max_d, _in_str, _esc), do: max_d
  defp scan_depth(<<_c, rest::binary>>, cur, max_d, true, true), do: scan_depth(rest, cur, max_d, true, false)
  defp scan_depth(<<"\\", rest::binary>>, cur, max_d, true, false), do: scan_depth(rest, cur, max_d, true, true)
  defp scan_depth(<<"\"", rest::binary>>, cur, max_d, true, false), do: scan_depth(rest, cur, max_d, false, false)
  defp scan_depth(<<_c, rest::binary>>, cur, max_d, true, false), do: scan_depth(rest, cur, max_d, true, false)
  defp scan_depth(<<"\"", rest::binary>>, cur, max_d, false, false), do: scan_depth(rest, cur, max_d, true, false)

  defp scan_depth(<<c, rest::binary>>, cur, max_d, false, false) when c in [?{, ?[] do
    nc = cur + 1
    scan_depth(rest, nc, max(max_d, nc), false, false)
  end

  defp scan_depth(<<c, rest::binary>>, cur, max_d, false, false) when c in [?}, ?]] do
    scan_depth(rest, max(0, cur - 1), max_d, false, false)
  end

  defp scan_depth(<<_c, rest::binary>>, cur, max_d, false, false), do: scan_depth(rest, cur, max_d, false, false)
end
