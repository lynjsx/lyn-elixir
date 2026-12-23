defmodule Lyn.Routing.Endpoints do
  @moduledoc """
  JSON & Multipart HTTP endpoint dispatcher (`@route` on server functions) with
  50 MB upload / 1 MB JSON body limits (H-06), cross-site non-JSON CSRF protection (H-07),
  depth-64 JSON decoding, `Request`/`UploadedFile` injection, and uniform attribute guards (H-13).
  """

  alias Lyn.Dev.{ErrorPage, Profiler}
  alias Lyn.Http.{Attributes, Request, Response, UploadedFile}
  alias Lyn.Project
  alias Lyn.Routing.RouteTable
  alias Lyn.Runtime.{Failure, RpcError, ServerRegistry}
  alias Lyn.Validation.ValidationError

  @multipart_max_bytes 52_428_800

  defstruct project: nil

  def new(project), do: %__MODULE__{project: project}

  def max_body_bytes(content_type \\ "") do
    ct = content_type |> to_string() |> String.downcase()

    if String.starts_with?(ct, "multipart/form-data") do
      max(@multipart_max_bytes, ServerRegistry.max_body_bytes())
    else
      ServerRegistry.max_body_bytes()
    end
  end

  def handle(%__MODULE__{project: project}, %Request{} = req) do
    routes = Project.route_table(project)
    matches = RouteTable.match_endpoints(routes, req.path)
    effective_method = if req.method == "HEAD", do: "GET", else: req.method

    case Enum.find(matches, fn {r, _params} -> r.method == effective_method end) do
      {route, path_params} ->
        Profiler.note_route("endpoint", route.path, route.function.fqn, path_params)
        resp = execute_endpoint(route, path_params, req)
        if req.method == "HEAD", do: %{resp | body: ""}, else: resp

      nil ->
        cond do
          matches == [] ->
            nil

          req.method == "OPTIONS" ->
            allow = allowed_methods(matches, routes, req.path)
            Response.new(204, %{"Allow" => allow}, "")

          req.method in ["GET", "HEAD"] ->
            # Fall through to Pages
            nil

          true ->
            allow = allowed_methods(matches, routes, req.path)
            Response.json(%{"error" => "Method Not Allowed"}, 405, %{"Allow" => allow})
        end
    end
  end

  defp execute_endpoint(route, path_params, req) do
    fn_meta = ServerRegistry.get(route.function.fqn) || route.function
    ct_raw = Request.header(req, "content-type", "")
    ct = ct_raw |> String.split(";") |> hd() |> String.trim() |> String.downcase()
    limit = max_body_bytes(ct)

    if byte_size(req.body) > limit do
      Response.json(%{"error" => "Payload Too Large"}, 413)
    else
      case bind_endpoint_args(fn_meta, route.method, path_params, req, ct) do
        {:error, status, msg} ->
          Response.json(%{"error" => msg}, status)

        {:ok, bound_args, args_map} ->
          Attributes.with_request(req, fn ->
            Attributes.wrap_http(
              fn_meta,
              req,
              fn -> invoke_endpoint(fn_meta, bound_args, req) end,
              is_page: false,
              args: args_map
            )
          end)
      end
    end
  end

  defp invoke_endpoint(fn_meta, bound_args, req) do
    try do
      res = apply(fn_meta.handler, bound_args)

      case res do
        %Response{} = r -> r
        nil -> Response.new(204, %{"Cache-Control" => "no-store"}, "")
        other -> Response.json(other, 200)
      end
    rescue
      e in ValidationError ->
        Response.json(%{"error" => e.message, "data" => e.data, "errors" => e.errors}, 422)

      e in RpcError ->
        body = %{"error" => e.message}
        body = if e.data, do: Map.put(body, "data", e.data), else: body
        Response.json(body, e.status)

      e ->
        failed(e, fn_meta, req)
    catch
      kind, reason -> failed(Failure.of(kind, reason, __STACKTRACE__), fn_meta, req)
    end
  end

  defp failed(e, fn_meta, req) do
    ServerRegistry.report(e, "Endpoint #{fn_meta.fqn}")
    Response.json(%{"error" => ErrorPage.told(e, req, "Internal Server Error")}, 500)
  end

  defp bind_endpoint_args(fn_meta, method, path_params, req, ct) do
    params = fn_meta.params || []
    takes_request? = Enum.any?(params, &request_param?/1)
    takes_upload? = Enum.any?(params, &upload_param?/1)

    if method in ["POST", "PUT", "PATCH"] do
      is_json? = ct == "application/json" or String.ends_with?(ct, "+json")
      is_multipart? = ct == "multipart/form-data"
      is_form? = ct == "application/x-www-form-urlencoded"

      cond do
        req.body != "" and not is_json? and not (is_multipart? and (takes_upload? or takes_request?)) and
            not ((is_form? or ct != "") and takes_request?) ->
          {:error, 415, "Unsupported Media Type"}

        # H-07: Non-JSON state-changing bodies from cross-site origins are rejected
        not is_json? and Request.is_cross_site?(req) ->
          {:error, 403, "Cross-site request blocked"}

        is_json? and req.body != "" ->
          if ServerRegistry.json_depth(req.body) > 64 do
            {:error, 400, "JSON nesting depth exceeded"}
          else
            case JSON.decode(req.body) do
              {:ok, body_map} when is_map(body_map) ->
                resolve_param_values(params, path_params, body_map, req, :json)

              _ ->
                {:error, 400, "Request body must be a valid JSON object"}
            end
          end

        true ->
          resolve_param_values(params, path_params, req.form, req, :form)
      end
    else
      resolve_param_values(params, path_params, req.query, req, :query)
    end
  end

  defp resolve_param_values(params, path_params, source_map, req, mode) do
    # Reject body keys colliding with path parameters
    if mode in [:json, :form] and Enum.any?(Map.keys(path_params), &Map.has_key?(source_map, &1)) do
      {:error, 400, "Body parameters cannot override URL path parameters"}
    else
      Enum.reduce_while(params, {:ok, [], %{}}, fn p, {:ok, list_acc, map_acc} ->
        cond do
          request_param?(p) ->
            {:cont, {:ok, list_acc ++ [req], Map.put(map_acc, p.name, req)}}

          upload_param?(p) ->
            case Request.file(req, p.name) do
              %UploadedFile{} = f ->
                {:cont, {:ok, list_acc ++ [f], Map.put(map_acc, p.name, f)}}

              nil ->
                if p.optional or p.nullable do
                  {:cont, {:ok, list_acc ++ [p.default], Map.put(map_acc, p.name, p.default)}}
                else
                  {:halt, {:error, 400, "Missing required uploaded file '#{p.name}'"}}
                end
            end

          Map.has_key?(path_params, p.name) ->
            val = Map.fetch!(path_params, p.name)
            {:cont, {:ok, list_acc ++ [val], Map.put(map_acc, p.name, val)}}

          Map.has_key?(source_map, p.name) ->
            raw = Map.fetch!(source_map, p.name)

            case cast_endpoint_val(raw, p, mode) do
              {:ok, v} -> {:cont, {:ok, list_acc ++ [v], Map.put(map_acc, p.name, v)}}
              :error -> {:halt, {:error, 400, "Invalid value for parameter '#{p.name}'"}}
            end

          p.optional ->
            {:cont, {:ok, list_acc ++ [p.default], Map.put(map_acc, p.name, p.default)}}

          true ->
            {:halt, {:error, 400, "Missing required parameter '#{p.name}'"}}
        end
      end)
    end
  end

  defp cast_endpoint_val(nil, %{nullable: true}, _mode), do: {:ok, nil}
  defp cast_endpoint_val(nil, %{type: nil}, _mode), do: {:ok, nil}
  defp cast_endpoint_val(val, %{type: nil}, _mode), do: {:ok, val}
  defp cast_endpoint_val(val, p, :json) do
    try do
      [coerced] = ServerRegistry.bind_arguments!([p], [val], "endpoint")
      {:ok, coerced}
    rescue
      _ -> :error
    end
  end
  defp cast_endpoint_val(val, p, _query_or_form), do: RouteTable.cast(val, p.type)

  defp request_param?(p), do: p.type in ["Request", "Lyn.Http.Request", :request] or p.name == "request"
  defp upload_param?(p), do: p.type in ["UploadedFile", "Lyn.Http.UploadedFile", :uploaded_file]

  defp allowed_methods(matches, routes, path) do
    ep_methods = Enum.map(matches, fn {r, _} -> r.method end)
    page_methods = if RouteTable.match_page(routes, path), do: ["GET", "HEAD"], else: []
    (ep_methods ++ page_methods ++ ["OPTIONS"]) |> Enum.uniq() |> Enum.sort() |> Enum.join(", ")
  end
end
