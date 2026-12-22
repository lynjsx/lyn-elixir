defmodule Lyn.Http.App do
  @moduledoc """
  Standalone HTTP front controller matching `phpeir`'s exact dispatch & security order:
  1. Studio (`/_lyn/studio*`, for this computer only, BEFORE middleware/CORS/SecurityHeaders, off in prod — H-01)
  2. HMR (`/_lyn/hmr`, tells only that a file changed, `Studio.refuse_request`, BEFORE middleware/CORS, off in prod — H-01)
  3. Session load + Default `SecurityHeaders` (H-05) + Global Middleware Pipeline + Profiler
  4. RPC (`/_lyn/rpc`)
  5. Admin Console (`/_lyn/admin*`, without a sign-in for this computer only, fail-closed in prod)
  6. Realtime `Live` (`/_lyn/live`, GET only, 1..32 channels, deny-by-default, ETag 304, native SSE — H-19)
  7. Runtime JS (`/_lyn/lyn.js`, `?part=nav|hmr`, immutable cache)
  8. Dev refresh + `Server-Timing`
  9. JSON Endpoints -> Pages -> Static files in `public/` (H-10 traversal/dotfile/symlink checks)
  10. Dev `ErrorPage` (dev only!) / generic 500 in prod (H-02) + Session `Set-Cookie` headers!
  """

  alias Lyn.Admin.AdminPanel
  alias Lyn.Auth
  alias Lyn.Auth.{RateLimiter, Session}
  alias Lyn.Compiler.CompileError
  alias Lyn.Config.Env
  alias Lyn.Db
  alias Lyn.Dev.{ErrorPage, Hmr, Profiler, Studio}
  alias Lyn.Http.{Attributes, Pipeline, Request, Response, SecurityHeaders}
  alias Lyn.Live
  alias Lyn.Live.Push
  alias Lyn.Project
  alias Lyn.Routing.{Endpoints, Pages}
  alias Lyn.Runtime.{BrowserRuntime, ComponentRegistry, ServerRegistry}
  alias Lyn.Service.Mesh
  alias Lyn.State

  defstruct project: nil,
            rpc_path: "/_lyn/rpc",
            runtime_path: "/_lyn/lyn.js",
            lang: "en",
            middlewares: [],
            security_headers: true,
            hmr: nil,
            studio: nil,
            profiler: nil,
            admin: nil,
            public_dir: nil,
            head_fn: nil

  def new(%Project{} = project, opts \\ []) do
    project = Project.run_bootstrap(project)
    RateLimiter.use_default_directory(Path.join(project.cache_dir, "ratelimit"))
    default_pub = Path.join(project.root, "public")

    %__MODULE__{
      project: project,
      rpc_path: Keyword.get(opts, :rpc_path, "/_lyn/rpc"),
      runtime_path: Keyword.get(opts, :runtime_path, "/_lyn/lyn.js"),
      lang: Keyword.get(opts, :lang, "en"),
      public_dir: Keyword.get(opts, :public_dir, if(File.dir?(default_pub), do: default_pub, else: nil)),
      head_fn: Keyword.get(opts, :head_fn)
    }
  end

  def from_config(lyn_json_path, opts \\ []) do
    lyn_json_path |> Project.from_config() |> new(opts)
  end

  def use_middleware(%__MODULE__{middlewares: mws} = app, mw) do
    %{app | middlewares: mws ++ List.wrap(mw)}
  end

  def without_security_headers(%__MODULE__{} = app), do: %{app | security_headers: false}

  def hot(%__MODULE__{} = app, opts \\ []) do
    refuse_in_production!("App.hot/2 (HMR & dev tooling)")
    pub = Keyword.get(opts, :public_dir, app.public_dir)
    hmr = Hmr.new(app.project, pub)
    app = %{app | hmr: hmr, public_dir: pub}
    app = if is_nil(app.studio), do: studio(app, opts), else: app
    app = if is_nil(app.admin), do: %{app | admin: AdminPanel.new(app.project, allow_loopback_dev: true, has_studio: true, rpc_path: app.rpc_path)}, else: app
    ComponentRegistry.set_debug(true)
    ServerRegistry.configure(debug: true)
    app
  end

  def studio(%__MODULE__{} = app, opts \\ []) do
    refuse_in_production!("App.studio/2 (Lyn Studio)")
    prof = Profiler.new(app.project.cache_dir)
    Db.enable_query_log(true)
    st = Studio.new(app.project, prof, Keyword.put(opts, :middlewares_fn, fn -> describe_middlewares(app) end))
    %{app | studio: st, profiler: prof}
  end

  def admin(%__MODULE__{} = app, opts \\ []) do
    has_gate? =
      Keyword.get(opts, :guard) != nil or
        Keyword.get(opts, :ability) != nil or
        Keyword.get(opts, :authenticate) != nil or
        AdminPanel.has_env_credentials?()

    if not has_gate? do
      refuse_in_production!("App.admin/2 without guard, ability, authenticate, or LYN_ADMIN_PASSWORD*")
    end

    panel = AdminPanel.new(app.project, Keyword.put_new(opts, :rpc_path, app.rpc_path))
    %{app | admin: panel}
  end

  def describe_middlewares(%__MODULE__{middlewares: mws, security_headers: sh}) do
    list =
      Enum.map(mws, fn
        {mod, _opts} -> inspect(mod)
        mod when is_atom(mod) -> inspect(mod)
        fun when is_function(fun) -> "Closure"
        other -> inspect(other)
      end)

    if sh and not has_security_headers_mw?(mws) do
      ["Lyn.Http.SecurityHeaders (default)" | list]
    else
      list
    end
  end

  @doc "Processes an `%Request{}` through the complete Lyn HTTP lifecycle and returns `%Response{}`."
  def handle(%__MODULE__{} = app, %Request{} = req) do
    State.reset_request_state()
    # Who is asking may be in the request itself (see Auth.use_stateless_token/1)
    State.pput(:lyn_req_current, req)
    # (asked of the request as it came, before any middleware)
    if ComponentRegistry.debug?(), do: State.pput(:lyn_source_maps, Studio.shows_source?(app.studio, req))

    try do
      cond do
        # 1. Studio runs BEFORE global middleware & SecurityHeaders, using raw peer IP (H-01)
        app.studio != nil and Studio.handles?(app.studio, req.path) ->
          Session.load_from_request(req)
          raw_req = %{req | ip: req.raw_peer}
          resp = Studio.handle(%{app.studio | app_middlewares_fn: fn -> describe_middlewares(app) end}, raw_req)
          attach_session_cookies(resp, req)

        # 2. HMR runs BEFORE global middleware & CORS, guarded by Studio.refuse_request (H-01)
        app.hmr != nil and req.path == Hmr.path() ->
          raw_req = %{req | ip: req.raw_peer}

          case Studio.refuse_request(app.studio, raw_req) do
            %Response{} = denied -> denied
            nil -> Hmr.response(app.hmr, raw_req)
          end

        true ->
          Session.load_from_request(req)
          t0 = System.monotonic_time(:microsecond)
          if app.profiler, do: Db.flush_query_log()

          resp =
            try do
              inner =
                Pipeline.run(req, app.middlewares, fn r ->
                  dispatch_core(app, r)
                end)

              app |> apply_default_security_headers(inner, req) |> keep_versions_apart()
            rescue
              e ->
                if app.profiler do
                  dur_ms = (System.monotonic_time(:microsecond) - t0) / 1000.0
                  Profiler.record_exception(app.profiler, req, e, dur_ms)
                end

                cond do
                  app.hmr != nil and not match?(%CompileError{}, e) ->
                    ErrorPage.render(e, __STACKTRACE__, req, app.project)

                  app.hmr != nil ->
                    ErrorPage.render(e, __STACKTRACE__, req, app.project)

                  true ->
                    ServerRegistry.report(e, "#{req.method} #{req.path}")
                    generic_500(req)
                end
            end

          if app.profiler != nil and req.path != app.runtime_path and req.path != Hmr.path() do
            dur_ms = (System.monotonic_time(:microsecond) - t0) / 1000.0
            Profiler.record_request(app.profiler, req, resp, dur_ms)
          end

          attach_session_cookies(resp, req)
      end
    after
      State.reset_request_state()
    end
  end

  defp dispatch_core(app, req) do
    Mesh.boot_from_env()
    # Functions marked @admin ask the console who may call them, at every way in
    # (hot/2 may be called before or after admin/2)
    admin = app.admin && %{app.admin | development: app.hmr != nil}
    if admin, do: State.pput(:lyn_admin_panel, admin)
    State.pput(:lyn_req_current, req)
    path = req.path

    cond do
      # 1. RPC endpoint
      path == app.rpc_path ->
        Attributes.with_request(req, fn ->
          Project.boot(app.project)
          ServerRegistry.handle(req)
        end)

      # 2. Admin Console
      app.admin != nil and AdminPanel.handles?(app.admin, path) ->
        Project.boot(app.project)
        AdminPanel.handle(admin, req)

      # 3. Realtime Live endpoint (H-19)
      path == Live.path() ->
        handle_live(app, req)

      # 4. Browser Runtime JS assets (`/_lyn/lyn.js`)
      path == app.runtime_path ->
        handle_runtime_asset(req)

      # 5. Dev refresh + Endpoints -> Pages -> Static Files
      true ->
        if app.hmr != nil do
          t_c0 = System.monotonic_time(:microsecond)
          res = Project.refresh(app.project)
          c_ms = Float.round((System.monotonic_time(:microsecond) - t_c0) / 1000.0, 2)
          if app.profiler, do: Profiler.record_compile(app.profiler, c_ms, res.compiled, res.total)

          t_r0 = System.monotonic_time(:microsecond)
          resp = route_request(app, req)
          r_ms = Float.round((System.monotonic_time(:microsecond) - t_r0) / 1000.0, 2)
          timing = "lyn-compile;dur=#{c_ms};desc=\"#{res.compiled} file(s)\", lyn-render;dur=#{r_ms}"
          Response.with_header(resp, "Server-Timing", timing)
        else
          Project.boot(app.project)
          route_request(app, req)
        end
    end
  end

  defp route_request(app, req) do
    ep = Endpoints.new(app.project)

    case Endpoints.handle(ep, req) do
      %Response{} = resp ->
        resp

      nil ->
        # Check static files in `public/` before falling through to Pages (H-10)
        case serve_static_file(app.public_dir, req) do
          %Response{} = static_resp ->
            static_resp

          nil ->
            pages =
              Pages.new(app.project,
                rpc_path: app.rpc_path,
                runtime_path: app.runtime_path,
                hmr_url: if(app.hmr, do: Hmr.path(), else: nil),
                lang: app.lang,
                head_fn: app.head_fn
              )

            pages |> Pages.handle(req) |> keep_versions_apart()
        end
    end
  end

  # In development a page is one thing for the developer, with source maps, and another for everybody else: no cache may
  # give one's to the other. Said to the app's middleware, which may keep pages, and again after it
  defp keep_versions_apart(resp) do
    if State.pget(:lyn_two_versions, false) do
      headers = Map.reject(resp.headers, fn {name, _} -> String.downcase(name) in ["cache-control", "etag", "last-modified", "expires"] end)
      Response.with_header(%{resp | headers: headers}, "Cache-Control", "no-store")
    else
      resp
    end
  end

  # H-19: Realtime Live polling + ETag 304 + native SSE
  defp handle_live(app, req) do
    if req.method != "GET" do
      Response.json(%{"error" => "Method Not Allowed"}, 405, %{"Allow" => "GET"})
    else
      Project.boot(app.project)

      channels =
        Map.get(req.query, "channels", "")
        |> to_string()
        |> String.split(",")
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.uniq()

      cond do
        channels == [] ->
          Response.json(%{"error" => "Specify at least one channel"}, 400)

        length(channels) > 32 ->
          Response.json(%{"error" => "Too many channels (max 32)"}, 400)

        true ->
          user = Auth.user()

          case Enum.find(channels, &(not Live.can_subscribe?(&1, user))) do
            forbidden when is_binary(forbidden) ->
              Response.json(%{"error" => "Forbidden channel: #{forbidden}"}, 403)

            nil ->
              # (an EventSource that comes back by itself still has the old `since` in its address)
              since =
                [Map.get(req.query, "since"), Request.header(req, "last-event-id")]
                |> Enum.map(fn raw -> case Integer.parse(to_string(raw)) do {n, _} when n >= 0 -> n; _ -> 0 end end)
                |> Enum.max()

              accept = String.downcase(Request.header(req, "accept", ""))

              if Map.get(req.query, "stream") == "1" or String.contains?(accept, "text/event-stream") do
                if Push.offer?(req, channels) do
                  Response.sse(fn emit -> Push.stream(emit, req, channels, since) end)
                else
                  Response.json(%{"error" => "No place for another open answer. Ask without stream=1"}, 429, %{"Retry-After" => "8"})
                end
              else
                data = Live.since(channels, since)
                hub = Live.hub_connection_for(channels) || own_push(req, channels, data["cursor"])
                etag = "W/\"live-#{data["cursor"]}\""

                if is_nil(hub) and data["events"] == [] and Request.header(req, "if-none-match") == etag do
                  Response.new(304, %{"ETag" => etag, "Cache-Control" => "no-store"}, "")
                else
                  payload = if hub, do: Map.merge(data, hub), else: data
                  Response.json(payload, 200, %{"ETag" => etag})
                end
              end
          end
      end
    end
  end

  # Where Lyn's browser script goes on listening, if there is a place for it
  defp own_push(req, channels, cursor) do
    if Push.offer?(req, channels) do
      %{"hubUrl" => "#{Live.path()}?" <> URI.encode_query(%{"stream" => "1", "channels" => Enum.join(channels, ","), "since" => cursor})}
    end
  end

  defp handle_runtime_asset(req) do
    part = Map.get(req.query, "part", "lyn") |> to_string()
    part = if part == "", do: "lyn", else: part

    if not BrowserRuntime.part?(part) do
      Response.text("Not Found", 404)
    else
      v = Map.get(req.query, "v", "")
      cache = if v == BrowserRuntime.version(), do: "public, max-age=31536000, immutable", else: "no-cache"
      code = BrowserRuntime.script(part)
      Response.make(code, "application/javascript; charset=utf-8", 200, %{"Cache-Control" => cache})
    end
  end

  # H-10: Hardened static file serving (blocks traversal, %2e%2e, \, dotfiles except .well-known, symlink escape)
  def serve_static_file(nil, _req), do: nil
  def serve_static_file(_pub_dir, %Request{method: m}) when m not in ["GET", "HEAD"], do: nil
  def serve_static_file(_pub_dir, %Request{path: "/"}), do: nil

  def serve_static_file(pub_dir, %Request{path: raw_path} = req) do
    decoded_once = safe_uri_decode(raw_path)
    decoded_twice = safe_uri_decode(decoded_once)

    cond do
      String.contains?(raw_path, ["\\", <<0>>]) or
        String.contains?(decoded_once, ["\\", "..", <<0>>]) or
          String.contains?(decoded_twice, ["\\", "..", <<0>>]) ->
        Response.text("Forbidden", 403)

      true ->
        segs = decoded_once |> String.trim_leading("/") |> String.split("/", trim: true)

        dotfile? =
          Enum.any?(segs, fn s ->
            String.starts_with?(s, ".") and s != ".well-known"
          end)

        if dotfile? do
          Response.text("Forbidden", 403)
        else
          root_real = resolve_realpath(pub_dir)
          cand = Path.join([root_real | segs])

          if File.regular?(cand) do
            cand_real = resolve_realpath(cand)

            if is_binary(cand_real) and String.starts_with?(cand_real, root_real <> "/") do
              body = if req.method == "HEAD", do: "", else: File.read!(cand_real)
              Response.make(body, mime_for_path(cand_real), 200, %{"Cache-Control" => "public, max-age=3600"})
            else
              Response.text("Forbidden", 403)
            end
          else
            nil
          end
        end
    end
  end

  defp safe_uri_decode(s) do
    URI.decode(s)
  rescue
    _ -> s
  end

  defp resolve_realpath(path), do: follow_links(Path.expand(path), 16)
  defp follow_links(_, 0), do: nil

  defp follow_links(path, depth) do
    case File.read_link(path) do
      {:ok, target} ->
        follow_links(Path.expand(target, Path.dirname(path)), depth - 1)

      {:error, _} ->
        parent = Path.dirname(path)

        if parent == path do
          path
        else
          case follow_links(parent, depth - 1) do
            nil -> nil
            rp -> Path.join(rp, Path.basename(path))
          end
        end
    end
  end

  defp mime_for_path(path) do
    case String.downcase(Path.extname(path)) do
      ".css" -> "text/css; charset=utf-8"
      ".js" -> "application/javascript; charset=utf-8"
      ".mjs" -> "application/javascript; charset=utf-8"
      ".json" -> "application/json; charset=utf-8"
      ".svg" -> "image/svg+xml"
      ".png" -> "image/png"
      ".jpg" -> "image/jpeg"
      ".jpeg" -> "image/jpeg"
      ".gif" -> "image/gif"
      ".webp" -> "image/webp"
      ".ico" -> "image/x-icon"
      ".woff2" -> "font/woff2"
      ".woff" -> "font/woff"
      ".txt" -> "text/plain; charset=utf-8"
      ".xml" -> "application/xml; charset=utf-8"
      ".html" -> "text/html; charset=utf-8"
      _ -> "application/octet-stream"
    end
  end

  defp apply_default_security_headers(%__MODULE__{security_headers: false}, resp, _req), do: resp

  defp apply_default_security_headers(%__MODULE__{middlewares: mws}, resp, req) do
    if has_security_headers_mw?(mws) do
      resp
    else
      SecurityHeaders.apply_headers(resp, req)
    end
  end

  defp has_security_headers_mw?(mws) do
    Enum.any?(mws, fn
      SecurityHeaders -> true
      {SecurityHeaders, _} -> true
      _ -> false
    end)
  end

  # The session is written here. When that fails the visitor is told, not left with an answer that says it went well
  defp attach_session_cookies(resp, req) do
    Enum.reduce(Session.response_cookies(req), resp, fn c, acc ->
      Response.add_cookie(acc, c)
    end)
  rescue
    e ->
      ServerRegistry.report(e, "the session of #{req.method} #{req.path}")
      generic_500(req)
  end

  defp generic_500(req) do
    resp =
      if Request.expects_json?(req) do
        Response.json(%{"error" => "Internal Server Error"}, 500)
      else
        Response.html(
          "<!doctype html><html><head><meta charset=\"utf-8\"><title>500 Internal Server Error</title></head><body><h1>500 Internal Server Error</h1></body></html>",
          500,
          %{"Cache-Control" => "no-store"}
        )
      end

    SecurityHeaders.apply_headers(resp, req)
  end

  def refuse_in_production!(what) do
    if Env.is_production?() do
      raise RuntimeError, "#{what} is refused in production (LYN_ENV/APP_ENV=production)"
    end
  end
end
