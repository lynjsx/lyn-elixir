defmodule Lyn.Http.Pipeline do
  @moduledoc "Onion middleware pipeline runner."

  def run(req, [], destination) when is_function(destination, 1), do: destination.(req)

  def run(req, [mw | rest], destination) do
    next = fn next_req -> run(next_req, rest, destination) end
    invoke_middleware(mw, req, next)
  end

  defp invoke_middleware(fun, req, next) when is_function(fun, 2), do: fun.(req, next)

  defp invoke_middleware({mod, opts}, req, next) when is_atom(mod) do
    mod.call(req, next, opts)
  end

  defp invoke_middleware(mod, req, next) when is_atom(mod) do
    if function_exported?(mod, :call, 2) do
      mod.call(req, next)
    else
      raise RuntimeError, "Middleware #{inspect(mod)} does not export call/2"
    end
  end

  defp invoke_middleware(other, _req, _next) do
    raise RuntimeError, "Invalid middleware: #{inspect(other)}"
  end
end

defmodule Lyn.Http.SecurityHeaders do
  @moduledoc """
  Default security response headers middleware (H-05), applied automatically on every
  `Lyn.Http.App` response unless disabled via `App.without_security_headers/1` or overridden.
  """

  alias Lyn.Http.{Request, Response}

  @defaults %{
    "X-Content-Type-Options" => "nosniff",
    "X-Frame-Options" => "SAMEORIGIN",
    "Referrer-Policy" => "strict-origin-when-cross-origin",
    "Cross-Origin-Opener-Policy" => "same-origin",
    "Permissions-Policy" => "camera=(), microphone=(), geolocation=()",
    "Content-Security-Policy" => "base-uri 'self'; object-src 'none'; frame-ancestors 'self'"
  }

  @hsts "max-age=31536000"

  def defaults, do: @defaults
  def hsts, do: @hsts

  def new(overrides \\ %{}) when is_map(overrides) do
    {__MODULE__, overrides}
  end

  def call(%Request{} = req, next, overrides \\ %{}) do
    resp = next.(req)
    apply_headers(resp, req, overrides)
  end

  def apply_headers(%Response{} = resp, %Request{} = req, overrides \\ %{}) do
    base = if Request.secure?(req), do: Map.put(@defaults, "Strict-Transport-Security", @hsts), else: @defaults
    merged = Map.merge(base, Map.new(overrides, fn {k, v} -> {to_string(k), to_string(v)} end))

    active =
      merged
      |> Enum.reject(fn {_k, v} -> v == "" end)
      |> Map.new()

    Response.with_default_headers(resp, active)
  end
end

defmodule Lyn.Http.Cors do
  @moduledoc "Configurable CORS middleware rejecting `*` with `allow_credentials: true`."

  alias Lyn.Http.{Request, Response}

  def new(opts \\ []) do
    allowed_origins = Keyword.get(opts, :allowed_origins, ["*"])
    allow_credentials = !!Keyword.get(opts, :allow_credentials, false)

    if allow_credentials and "*" in allowed_origins do
      raise ArgumentError, "CORS cannot combine allow_credentials: true with allowed_origins: [\"*\"]"
    end

    cfg = %{
      allowed_origins: allowed_origins,
      allowed_methods: Keyword.get(opts, :allowed_methods, ["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"]),
      allowed_headers: Keyword.get(opts, :allowed_headers, ["Content-Type", "Authorization", "X-Lyn-Rpc", "X-CSRF-Token"]),
      allow_credentials: allow_credentials,
      max_age: Keyword.get(opts, :max_age, 600)
    }

    {__MODULE__, cfg}
  end

  def call(%Request{} = req, next, cfg \\ nil) do
    cfg = cfg || elem(new(), 1)
    origin = Request.header(req, "origin")

    cond do
      req.method == "OPTIONS" and is_binary(origin) and origin != "" ->
        resp = Response.new(204, %{}, "")
        attach_cors(resp, origin, cfg, true)

      true ->
        resp = next.(req)
        if is_binary(origin) and origin != "", do: attach_cors(resp, origin, cfg, false), else: resp
    end
  end

  defp attach_cors(resp, origin, cfg, preflight?) do
    allow_origin =
      cond do
        "*" in cfg.allowed_origins -> "*"
        origin in cfg.allowed_origins -> origin
        true -> nil
      end

    if is_nil(allow_origin) do
      resp
    else
      resp = Response.with_default_headers(resp, %{"Access-Control-Allow-Origin" => allow_origin})

      resp =
        if cfg.allow_credentials do
          Response.with_default_headers(resp, %{"Access-Control-Allow-Credentials" => "true"})
        else
          resp
        end

      resp =
        if allow_origin != "*" and (cfg.allow_credentials or not ("*" in cfg.allowed_origins)) do
          add_vary(resp, "Origin")
        else
          resp
        end

      if preflight? do
        Response.with_default_headers(resp, %{
          "Access-Control-Allow-Methods" => Enum.join(cfg.allowed_methods, ", "),
          "Access-Control-Allow-Headers" => Enum.join(cfg.allowed_headers, ", "),
          "Access-Control-Max-Age" => Integer.to_string(cfg.max_age)
        })
      else
        resp
      end
    end
  end

  def add_vary(%Response{} = resp, token) do
    existing = Response.header(resp, "vary")

    cond do
      existing == "*" ->
        resp

      is_nil(existing) or existing == "" ->
        Response.with_header(resp, "Vary", token)

      true ->
        parts = existing |> String.split(",") |> Enum.map(&String.trim/1)

        if Enum.any?(parts, &(String.downcase(&1) == String.downcase(token))) do
          resp
        else
          Response.with_header(resp, "Vary", Enum.join(parts ++ [token], ", "))
        end
    end
  end
end

defmodule Lyn.Http.Attributes do
  @moduledoc """
  Uniform declarative guard enforcer (H-13, H-14) applying `@rate_limit`, `@auth`,
  `@permission`, and `@middleware` in exact order to Pages, Endpoints, and RPCs alike.
  """

  alias Lyn.Admin.AdminPanel
  alias Lyn.Auth
  alias Lyn.Auth.RateLimiter
  alias Lyn.Http.{Pipeline, Request, Response}
  alias Lyn.Permissions
  alias Lyn.Runtime.RpcError
  alias Lyn.State

  def wrap_http(meta, %Request{} = req, handler, opts \\ []) when is_function(handler, 0) do
    is_page = Keyword.get(opts, :is_page, false)
    args = Keyword.get(opts, :args, %{})
    fn_key = Map.get(meta, :fqn) || Map.get(meta, :name) || "route"

    with {:ok, rl_headers} <- check_rate_limits(Map.get(meta, :rate_limits, []), fn_key, req, args),
         :ok <- AdminPanel.check_call(meta, req),
         :ok <- check_auth(Map.get(meta, :auth)),
         :ok <- check_permissions(Map.get(meta, :permissions, [])) do
      mws = Map.get(meta, :middlewares, [])
      resp = Pipeline.run(req, mws, fn _r -> handler.() end)
      Response.with_default_headers(resp, rl_headers)
    else
      {:rate_limited, max_v, retry_after} ->
        hdrs = %{
          "Retry-After" => Integer.to_string(retry_after),
          "X-RateLimit-Limit" => Integer.to_string(max_v),
          "X-RateLimit-Remaining" => "0"
        }

        if is_page and not Request.expects_json?(req) do
          Response.text("Too Many Requests", 429, hdrs)
        else
          Response.json(%{"error" => "Too Many Requests", "retryAfter" => retry_after}, 429, hdrs)
        end

      {:unauthenticated, redirect_url} ->
        if is_page and not Request.expects_json?(req) do
          Response.redirect(redirect_url || Auth.login_redirect(), external: true)
        else
          Response.json(%{"error" => "Unauthenticated"}, 401)
        end

      {:forbidden, msg} ->
        if is_page and not Request.expects_json?(req) do
          Response.text(msg, 403)
        else
          Response.json(%{"error" => msg}, 403)
        end
    end
  end

  def call_for_rpc(meta, bound_args, %Request{} = req, call_fn) when is_function(call_fn, 0) do
    fn_key = Map.get(meta, :fqn) || "rpc"
    params = Map.get(meta, :params, [])
    args_map = params |> Enum.zip(bound_args) |> Map.new(fn {p, v} -> {to_string(p.name), v} end)

    case check_rate_limits(Map.get(meta, :rate_limits, []), "rpc:" <> fn_key, req, args_map) do
      {:rate_limited, _max_v, retry_after} ->
        raise RpcError.new("Too Many Requests", 429, %{"retryAfter" => retry_after})

      {:ok, _} ->
        :ok
    end

    case AdminPanel.check_call(meta, req) do
      {:unauthenticated, _} -> raise RpcError.new("Unauthenticated", 401)
      {:forbidden, msg} -> raise RpcError.new(msg, 403)
      :ok -> :ok
    end

    case check_auth(Map.get(meta, :auth)) do
      {:unauthenticated, _} -> raise RpcError.new("Unauthenticated", 401)
      {:forbidden, msg} -> raise RpcError.new(msg, 403)
      :ok -> :ok
    end

    case check_permissions(Map.get(meta, :permissions, [])) do
      {:unauthenticated, _} -> raise RpcError.new("Unauthenticated", 401)
      {:forbidden, msg} -> raise RpcError.new(msg, 403)
      :ok -> :ok
    end

    mws = Map.get(meta, :middlewares, [])

    if mws == [] do
      call_fn.()
    else
      ref = make_ref()

      resp =
        Pipeline.run(req, mws, fn _r ->
          result = call_fn.()
          Process.put({:lyn_rpc_res, ref}, {:ok, result})
          Response.json(%{"ok" => true, "result" => result}, 200)
        end)

      case Process.delete({:lyn_rpc_res, ref}) do
        {:ok, result} when resp.status < 400 ->
          result

        _ ->
          if resp.status >= 400 do
            err_msg =
              case JSON.decode(resp.body) do
                {:ok, %{"error" => m}} -> m
                _ -> if resp.body != "", do: resp.body, else: "Request blocked"
              end

            raise RpcError.new(err_msg, resp.status)
          else
            case JSON.decode(resp.body) do
              {:ok, data} -> data
              _ -> nil
            end
          end
      end
    end
  end

  def with_request(%Request{} = req, fun) when is_function(fun, 0) do
    prev = State.pget(:lyn_req_current)
    State.pput(:lyn_req_current, req)

    try do
      fun.()
    after
      if prev, do: State.pput(:lyn_req_current, prev), else: State.pdelete(:lyn_req_current)
    end
  end

  def describe(meta) when is_map(meta) do
    badges = []

    badges =
      case Map.get(meta, :auth) do
        nil -> badges
        %{ability: nil} -> badges ++ ["@auth"]
        %{ability: ab} -> badges ++ ["@auth #{inspect(ab)}"]
      end

    badges =
      badges ++
        Enum.map(Map.get(meta, :rate_limits, []), fn rl ->
          by_s = if rl[:by], do: ", by: :#{rl[:by]}", else: ""
          "@rate_limit max: #{rl.max}, decay: #{rl.decay}#{by_s}"
        end)

    badges =
      badges ++
        Enum.map(Map.get(meta, :permissions, []), fn p ->
          "@permission #{inspect(p.key)}"
        end)

    badges =
      badges ++
        Enum.map(Map.get(meta, :middlewares, []), fn mw ->
          "@middleware #{inspect(mw)}"
        end)

    badges =
      case Map.get(meta, :admin) do
        nil -> badges
        %{hidden: true} -> badges
        adm -> badges ++ [if(adm[:type], do: "@admin type: #{inspect(adm[:type])}", else: "@admin")]
      end

    badges
  end

  defp check_rate_limits([], _fn_key, _req, _args), do: {:ok, %{}}

  defp check_rate_limits(limits, fn_key, req, args) do
    multi? = length(limits) > 1

    Enum.reduce_while(limits, {:ok, %{}}, fn rl, {:ok, _hdrs} ->
      base = rl[:key] || "http:#{fn_key}"
      base = if multi?, do: "#{base}:#{rl.decay}", else: base

      suffix =
        case rl[:by] do
          nil ->
            req.ip

          by_param ->
            p = to_string(by_param)
            val = Map.get(args, p, Request.input(req, p, ""))
            "#{p}=#{normalize_rl_arg(val)}"
        end

      bucket = "#{base}:#{suffix}"

      case RateLimiter.attempt(bucket, rl.max, rl.decay) do
        {:ok, rem} ->
          hdrs = %{
            "X-RateLimit-Limit" => Integer.to_string(rl.max),
            "X-RateLimit-Remaining" => Integer.to_string(rem)
          }

          {:cont, {:ok, hdrs}}

        {:error, retry_after} ->
          {:halt, {:rate_limited, rl.max, retry_after}}
      end
    end)
  end

  defp normalize_rl_arg(v) when is_binary(v), do: v |> String.trim() |> String.downcase()
  defp normalize_rl_arg(true), do: "1"
  defp normalize_rl_arg(false), do: "0"
  defp normalize_rl_arg(v) when is_list(v) or is_map(v), do: :crypto.hash(:sha256, JSON.encode!(v)) |> Base.encode16(case: :lower)
  defp normalize_rl_arg(v), do: to_string(v)

  defp check_auth(nil), do: :ok

  defp check_auth(%{ability: ability, redirect: redirect}) do
    cond do
      Auth.guest?() -> {:unauthenticated, redirect}
      ability != nil and not Auth.can?(ability) -> {:forbidden, "Forbidden"}
      true -> :ok
    end
  end

  defp check_permissions([]), do: :ok

  defp check_permissions(perms) do
    enforced = Enum.filter(perms, &Map.get(&1, :enforce, true))

    Enum.reduce_while(enforced, :ok, fn p, :ok ->
      if Permissions.allowed?(p.key) do
        {:cont, :ok}
      else
        if Auth.guest?() do
          {:halt, {:unauthenticated, nil}}
        else
          {:halt, {:forbidden, "Missing permission '#{p.key}'"}}
        end
      end
    end)
  end
end
