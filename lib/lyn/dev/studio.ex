defmodule Lyn.Dev.Studio do
  @moduledoc """
  Lyn Studio (`/_lyn/studio`) — full developer management UI matching Lyn PHP:
  - H-01 security gate: off in production, only for a visitor at this computer, Host DNS-rebinding guard,
    `Sec-Fetch-Site`/Origin rejection on reads and mutations, `X-Lyn-Studio: 1` on mutations,
    runs BEFORE global middleware and CORS.
  - All 8 tabs & 25+ API endpoints (Overview + masked `.env`, Routes/RPC/Services/Playground, Component graph,
    Auth/Impersonation + Middleware Matrix, DB Browser + SQL Runner + Migrations + Queue Monitor,
    UI Kit + Online Explorer + CRUD Generator + Export/Install, Profiler, Diagnostics).
  """

  alias Lyn.{Auth, Db, Project, Queue}
  alias Lyn.Config.Env
  alias Lyn.Db.{Migrator, Query, Schema}
  alias Lyn.Dev.Profiler
  alias Lyn.Http.{Attributes, LocalVisitor, Request, Response}
  alias Lyn.Runtime.{ComponentRegistry, ServerRegistry}
  alias Lyn.Service.Mesh
  alias Lyn.Ui.{RemoteRegistry, UiKit}

  @prefix "/_lyn/studio"
  @header "x-lyn-studio"
  @hosts_env "LYN_STUDIO_HOSTS"

  def prefix, do: @prefix

  defstruct [:project, :profiler, :app_middlewares_fn, :guard, :migrations_dir, :allowed_hosts]

  def new(%Project{} = project, %Profiler{} = profiler, opts \\ []) do
    %__MODULE__{
      project: project,
      profiler: profiler,
      app_middlewares_fn: Keyword.get(opts, :middlewares_fn, fn -> [] end),
      guard: Keyword.get(opts, :guard),
      migrations_dir: Keyword.get(opts, :migrations_dir) || Path.join(project.root, "database/migrations"),
      allowed_hosts: Keyword.get(opts, :allowed_hosts, [])
    }
  end

  def handles?(%__MODULE__{}, path) when is_binary(path) do
    path == @prefix or String.starts_with?(path, @prefix <> "/")
  end

  @doc "H-01: Shared Host / Sec-Fetch-Site / Origin gate used by both Studio and HMR."
  def refuse_request(%__MODULE__{} = studio, %Request{} = req) do
    cond do
      err = host_error(studio, req) ->
        Response.json(%{"error" => err}, 403)

      String.downcase(Request.header(req, "sec-fetch-site", "")) == "cross-site" ->
        Response.json(%{"error" => "Cross-site access to dev tools is forbidden"}, 403)

      err = cross_origin_error(req) ->
        Response.json(%{"error" => err}, 403)

      true ->
        nil
    end
  end

  def handle(%__MODULE__{} = studio, %Request{} = req) do
    cond do
      Env.is_production?() ->
        Response.json(%{"error" => "Lyn Studio is disabled in production"}, 403)

      resp = refuse_request(studio, req) ->
        resp

      resp = check_peer_or_guard(studio, req) ->
        resp

      true ->
        sub = String.replace_prefix(req.path, @prefix, "") |> String.trim_leading("/")
        dispatch(studio, req, sub)
    end
  end

  defp check_peer_or_guard(%__MODULE__{guard: guard}, req) when is_function(guard, 1) do
    if guard.(req) === true, do: nil, else: Response.json(%{"error" => "Forbidden"}, 403)
  end

  defp check_peer_or_guard(%__MODULE__{guard: nil}, req) do
    if LocalVisitor.local?(req.raw_peer, req.headers) do
      nil
    else
      Response.json(%{"error" => "Studio is only accessible from loopback (127.0.0.1 / ::1)" <> LocalVisitor.reason(req.headers)}, 403)
    end
  end

  @doc "Whether this visitor's pages reload by themselves: the developer's, and with a guard those of whom it lets in."
  def reloads_for?(%__MODULE__{guard: nil}, %Request{} = req), do: LocalVisitor.local?(req.raw_peer, req.headers)
  def reloads_for?(%__MODULE__{}, %Request{}), do: true

  @doc "What refuses a request to `/_lyn/hmr`, or nil."
  def refuse_reload(%__MODULE__{} = studio, %Request{} = req) do
    refuse_request(studio, req) || if(LocalVisitor.local?(req.raw_peer, req.headers), do: nil, else: check_peer_or_guard(studio, req))
  end

  defp host_error(%__MODULE__{guard: guard, allowed_hosts: extra}, req) do
    host = Request.header(req, "host", "")
    allowed = allowed_host_names(extra)

    cond do
      host == "" ->
        nil

      guard != nil and allowed == [] ->
        nil

      true ->
        {h_name, _} = Request.parse_host_port(host, 80)
        low = String.downcase(h_name)

        ok? =
          low in allowed or
            (guard == nil and (low == "localhost" or String.ends_with?(low, ".localhost") or Request.valid_ip?(low)))

        if ok?, do: nil, else: "Host '#{String.replace_invalid(h_name)}' is not allowed for Lyn Studio (DNS rebinding protection)"
    end
  end

  defp allowed_host_names(extra) do
    env_list =
      (Env.raw(@hosts_env) || "")
      |> String.split(",", trim: true)
      |> Enum.map(&String.trim/1)

    (List.wrap(extra) ++ env_list)
    |> Enum.map(fn h ->
      {name, _} = Request.parse_host_port(to_string(h), 80)
      String.downcase(name)
    end)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp cross_origin_error(req) do
    origin = Request.header(req, "origin")
    host = Request.header(req, "host")

    if is_binary(origin) and origin != "" and String.downcase(origin) != "null" do
      if Request.same_origin?(origin, host), do: nil, else: "Cross-origin access to dev tools is forbidden"
    else
      nil
    end
  end

  defp require_studio_call(req) do
    sfs = String.downcase(Request.header(req, "sec-fetch-site", ""))

    cond do
      Request.header(req, @header) != "1" -> Response.json(%{"error" => "Missing X-Lyn-Studio header"}, 403)
      sfs != "" and not (sfs in ["same-origin", "none"]) -> Response.json(%{"error" => "Cross-site Studio call blocked"}, 403)
      err = cross_origin_error(req) -> Response.json(%{"error" => err}, 403)
      true -> nil
    end
  end

  defp require_mutation(req) do
    cond do
      req.method != "POST" -> Response.json(%{"error" => "Method not allowed"}, 405, %{"Allow" => "POST"})
      err = require_studio_call(req) -> err
      true -> nil
    end
  end

  defp dispatch(_studio, _req, "") do
    html = load_studio_html()

    Response.html(html, 200, %{
      "Cache-Control" => "no-store",
      "X-Content-Type-Options" => "nosniff",
      "X-Frame-Options" => "DENY",
      "Referrer-Policy" => "no-referrer"
    })
  end

  defp dispatch(studio, req, "api/" <> action) do
    with nil <- require_studio_call(req) do
      handle_api(studio, req, action)
    end
  end
  defp dispatch(_studio, _req, _), do: Response.json(%{"error" => "Studio route not found"}, 404)

  defp handle_api(studio, _req, "overview") do
    t0 = System.monotonic_time(:microsecond)
    res = Project.refresh(studio.project)
    refresh_ms = Float.round((System.monotonic_time(:microsecond) - t0) / 1000.0, 2)
    if res.compiled > 0, do: Profiler.record_compile(studio.profiler, refresh_ms, res.compiled, res.total)

    rt = res.route_table
    comps = ComponentRegistry.all()
    interactive = Enum.count(comps, & &1.interactive)
    db_conn? = Db.has_connection?()
    tables = if db_conn?, do: (try do Schema.tables() rescue _ -> [] end), else: []
    prof_entries = Profiler.entries(studio.profiler)
    err_cnt = Enum.count(prof_entries, &((&1["status"] || 200) >= 400))

    Response.json(%{
      "phpVersion" => "Elixir #{System.version()} (OTP #{:erlang.system_info(:otp_release)})",
      "runtimeVersion" => "Elixir #{System.version()}",
      "root" => studio.project.root,
      "navigation" => studio.project.navigation,
      "files" => res.total,
      "components" => length(comps),
      "interactiveComponents" => interactive,
      "staticComponents" => length(comps) - interactive,
      "pages" => length(rt.pages),
      "endpoints" => length(rt.endpoints),
      "serverFunctions" => length(ServerRegistry.all()),
      "db" => %{"connected" => db_conn?, "driver" => if(db_conn?, do: Db.driver(), else: nil), "tables" => length(tables)},
      "requests" => length(prof_entries),
      "errors" => err_cnt,
      "lastCompile" => Profiler.last_compile(studio.profiler),
      "refreshMs" => refresh_ms,
      "env" => Env.partly_masked()
    })
  end

  defp handle_api(studio, _req, "routes") do
    rt = Project.route_table(studio.project)

    pages =
      Enum.map(rt.pages, fn r ->
        %{
          "method" => "GET",
          "path" => r.path,
          "component" => r.component.fqn,
          "layouts" => Enum.map(r.layouts, & &1.fqn),
          "attributes" => Attributes.describe(r.component)
        }
      end)

    endpoints =
      Enum.map(rt.endpoints, fn r ->
        %{
          "method" => r.method,
          "path" => r.path,
          "function" => r.function.fqn,
          "params" => Enum.map(r.function.params, &%{"name" => &1.name, "type" => to_string(&1.type || "any"), "optional" => &1.optional}),
          "attributes" => Attributes.describe(r.function)
        }
      end)

    rpcs =
      ServerRegistry.all()
      |> Enum.map(fn f ->
        %{
          "function" => f.fqn,
          "path" => f.file,
          "line" => f.line,
          "callers" => ServerRegistry.callers(f),
          "params" => Enum.map(f.params || [], &%{"name" => &1.name, "type" => to_string(&1.type || "any"), "optional" => &1.optional}),
          "attributes" => Attributes.describe(f)
        }
      end)

    Response.json(%{"pages" => pages, "endpoints" => endpoints, "serverFunctions" => rpcs})
  end

  # Components, props, what renders what, and the contexts each component reads or writes
  defp handle_api(studio, _req, "graph") do
    Response.json(Project.graph(studio.project))
  rescue
    e -> Response.json(%{"error" => "The component graph could not be built: " <> Exception.message(e)}, 500)
  end

  defp handle_api(_studio, _req, "services") do
    Response.json(%{"self" => Mesh.self_name(), "services" => Mesh.services()})
  end

  defp handle_api(studio, _req, "middlewares") do
    rt = Project.route_table(studio.project)

    matrix =
      Enum.map(rt.pages, fn r ->
        attrs = Attributes.describe(r.component)
        %{"kind" => "page", "method" => "GET", "path" => r.path, "target" => r.component.fqn, "attributes" => attrs, "protected" => r.component.auth != nil or r.component.permissions != []}
      end) ++
        Enum.map(rt.endpoints, fn r ->
          attrs = Attributes.describe(r.function)
          %{"kind" => "endpoint", "method" => r.method, "path" => r.path, "target" => r.function.fqn, "attributes" => attrs, "protected" => guarded?(r.function)}
        end) ++
        Enum.map(Enum.filter(ServerRegistry.all(), &ServerRegistry.callable?/1), fn f ->
          attrs = Attributes.describe(f)
          %{"kind" => "rpc", "method" => "POST", "path" => "/_lyn/rpc", "target" => f.fqn, "attributes" => attrs, "protected" => guarded?(f)}
        end)

    Response.json(%{
      "global" => studio.app_middlewares_fn.(),
      "builtin" => [
        %{"name" => "Lyn.Http.SecurityHeaders", "description" => "Default security headers (CSP, COOP, XFO, nosniff, Referrer-Policy, HSTS)"},
        %{"name" => "Lyn.Http.Cors", "description" => "Configurable Cross-Origin Resource Sharing middleware"},
        %{"name" => "@auth", "description" => "Require authenticated user or ability on pages, endpoints, and RPCs"},
        %{"name" => "@permission", "description" => "Granular RBAC Permission Object guard"},
        %{"name" => "@rate_limit", "description" => "Fixed-window rate limiting by client IP or argument"},
        %{"name" => "@middleware", "description" => "Per-handler middleware pipeline"}
      ],
      "matrix" => matrix
    })
  end

  defp handle_api(_studio, _req, "impersonation") do
    Response.json(%{
      "currentUser" => Auth.user(),
      "isImpersonating" => Auth.impersonating?(),
      "impersonatorId" => Auth.impersonator_id(),
      "accounts" => Auth.impersonatable_accounts(50)
    })
  end

  defp handle_api(_studio, req, "impersonation/start") do
    with nil <- require_mutation(req) do
      body = Request.json(req) || %{}
      accounts = Auth.impersonatable_accounts(100)

      target =
        cond do
          body["id"] != nil ->
            Enum.find(accounts, &(to_string(&1["id"]) == to_string(body["id"]))) || %{"id" => body["id"]}

          is_binary(body["email"]) ->
            Enum.find(accounts, &(String.downcase(to_string(&1["email"] || "")) == String.downcase(body["email"])))

          true ->
            nil
        end

      if target do
        Auth.impersonate(target)
        Response.json(%{"ok" => true, "user" => Auth.user(), "isImpersonating" => true})
      else
        Response.json(%{"error" => "Account not found"}, 404)
      end
    end
  end

  defp handle_api(_studio, req, "impersonation/stop") do
    with nil <- require_mutation(req) do
      Auth.stop_impersonating()
      Response.json(%{"ok" => true, "user" => Auth.user(), "isImpersonating" => false})
    end
  end

  defp handle_api(_studio, _req, "db/tables") do
    if not Db.has_connection?() do
      Response.json(%{"connected" => false, "driver" => nil, "tables" => []})
    else
      tables =
        Schema.tables()
        |> Enum.map(fn t ->
          cnt = try do Db.table(t) |> Query.count() rescue _ -> 0 end
          cols = try do Schema.columns(t) rescue _ -> [] end
          %{"name" => t, "rows" => cnt, "columns" => cols}
        end)

      Response.json(%{"connected" => true, "driver" => Db.driver(), "tables" => tables})
    end
  end

  defp handle_api(_studio, req, "db/rows") do
    table = Map.get(req.query, "table", "")
    page = parse_int(Map.get(req.query, "page"), 1) |> max(1)
    per_page = parse_int(Map.get(req.query, "perPage"), 25) |> min(100) |> max(1)

    if not Db.has_connection?() or table == "" do
      Response.json(%{"error" => "Table not specified or database disconnected"}, 400)
    else
      try do
        paged = Db.table(table) |> Query.paginate(per_page, page)
        cols = Schema.columns(table)
        Response.json(Map.put(paged, "columns", cols))
      rescue
        e -> Response.json(%{"error" => Exception.message(e)}, 400)
      end
    end
  end

  # A secret's full value: a POST from Studio's own page only, so no other site can read it
  defp handle_api(_studio, req, "env/reveal") do
    with nil <- require_mutation(req) do
      body = Request.json(req)
      key = if is_map(body) and is_binary(body["key"]), do: body["key"], else: ""
      value = if key == "", do: nil, else: Env.loaded(key)

      if is_nil(value) do
        Response.json(%{"error" => "Unknown .env variable"}, 404)
      else
        Response.json(%{"key" => key, "value" => value})
      end
    end
  end

  defp handle_api(_studio, req, "db/query") do
    with nil <- require_mutation(req) do
      body = Request.json(req) || %{}
      sql = String.trim(to_string(body["sql"] || ""))
      allow_write = body["allowWrite"] === true

      cond do
        not Db.has_connection?() ->
          Response.json(%{"error" => "Database is not connected"}, 400)

        sql == "" ->
          Response.json(%{"error" => "SQL query is empty"}, 400)

        not allow_write and not read_only_sql?(sql) ->
          Response.json(%{"error" => "Write or multi-statement SQL requires allowWrite: true"}, 403)

        true ->
          t0 = System.monotonic_time(:microsecond)

          try do
            if read_only_sql?(sql) do
              rows = Db.select(sql) |> Enum.take(200)
              dur = Float.round((System.monotonic_time(:microsecond) - t0) / 1000.0, 2)
              Response.json(%{"type" => "select", "rows" => rows, "count" => length(rows), "durationMs" => dur})
            else
              affected = Db.statement(sql)
              dur = Float.round((System.monotonic_time(:microsecond) - t0) / 1000.0, 2)
              Response.json(%{"type" => "statement", "affected" => affected, "durationMs" => dur})
            end
          rescue
            e -> Response.json(%{"error" => Exception.message(e)}, 400)
          end
      end
    end
  end

  defp handle_api(studio, _req, "migrations") do
    if not Db.has_connection?() do
      Response.json(%{"directory" => studio.migrations_dir, "migrations" => []})
    else
      m = Migrator.new(studio.migrations_dir)
      Response.json(%{"directory" => studio.migrations_dir, "migrations" => Migrator.status(m)})
    end
  end

  defp handle_api(studio, req, "migrations/run") do
    with nil <- require_mutation(req) do
      m = Migrator.new(studio.migrations_dir)
      ran = Migrator.migrate(m)
      Response.json(%{"ok" => true, "ran" => ran})
    end
  end

  defp handle_api(studio, req, "migrations/rollback") do
    with nil <- require_mutation(req) do
      m = Migrator.new(studio.migrations_dir)
      rolled = Migrator.rollback(m, 1)
      Response.json(%{"ok" => true, "rolledBack" => rolled})
    end
  end

  defp handle_api(_studio, _req, "queue") do
    conn? = Db.has_connection?()
    init? = Queue.initialized?()

    Response.json(%{
      "connected" => conn?,
      "initialized" => init?,
      "stats" => Queue.stats(),
      "jobs" => Queue.list(nil, 50) |> Enum.map(&Map.from_struct/1),
      "failed" => Queue.failed(50),
      "progress" => Queue.recent_progress(25)
    })
  end

  defp handle_api(_studio, req, "queue/work") do
    with nil <- require_mutation(req) do
      body = Request.json(req) || %{}
      q = body["queue"] || "default"
      max_j = min(100, max(1, parse_int(body["maxJobs"], 25)))
      processed = Queue.work(q, stop_when_empty: true, max_jobs: max_j)
      Response.json(%{"ok" => true, "processed" => processed})
    end
  end

  defp handle_api(_studio, req, "queue/retry") do
    with nil <- require_mutation(req) do
      body = Request.json(req) || %{}

      if body["all"] === true do
        ids = Queue.retry_all()
        Response.json(%{"ok" => true, "retried" => length(ids)})
      else
        id = Queue.retry(parse_int(body["id"], 0))
        Response.json(%{"ok" => true, "jobId" => id})
      end
    end
  end

  defp handle_api(_studio, req, "queue/forget") do
    with nil <- require_mutation(req) do
      body = Request.json(req) || %{}

      if body["all"] === true do
        cnt = Queue.flush_failed()
        Response.json(%{"ok" => true, "removed" => cnt})
      else
        ok? = Queue.forget(parse_int(body["id"], 0))
        Response.json(%{"ok" => ok?})
      end
    end
  end

  defp handle_api(studio, _req, "profiler") do
    Response.json(%{"entries" => Profiler.entries(studio.profiler)})
  end

  defp handle_api(studio, req, "profiler/clear") do
    with nil <- require_mutation(req) do
      Profiler.clear(studio.profiler)
      Response.json(%{"ok" => true})
    end
  end

  defp handle_api(studio, _req, "ui/catalog") do
    {src_rel, src_ns} = studio.project.sources |> Enum.at(0) || {"ui", "App.Ui"}
    comp_dir = Path.join([studio.project.root, src_rel, "components"])

    tables =
      if Db.has_connection?() do
        Schema.tables() |> Enum.reject(&String.starts_with?(&1, ["_lyn_", "lyn_"]))
      else
        []
      end

    files = Project.source_files(studio.project) |> Enum.map(&Path.relative_to(&1, studio.project.root))

    catalog =
      UiKit.catalog()
      |> Enum.map(fn item ->
        installed? = File.regular?(Path.join(comp_dir, "#{item["name"]}.lynx")) or File.regular?(Path.join(comp_dir, "#{Macro.underscore(item["name"])}.lynx"))
        Map.put(item, "installed", installed?)
      end)

    Response.json(%{
      "catalog" => catalog,
      "componentsDir" => comp_dir,
      "componentsNamespace" => "#{src_ns}.Components",
      "tables" => tables,
      "files" => files
    })
  end

  defp handle_api(studio, req, "ui/remote") do
    with nil <- require_studio_call(req) do
      repo = Map.get(req.query, "repo", RemoteRegistry.default_repo())
      branch = Map.get(req.query, "branch", RemoteRegistry.default_branch())
      items = RemoteRegistry.list(repo: repo, branch: branch, cache_dir: studio.project.cache_dir)
      Response.json(%{"repo" => repo, "branch" => branch, "components" => items})
    end
  end

  defp handle_api(studio, req, "ui/remote/preview") do
    with nil <- require_studio_call(req) do
      file = Map.get(req.query, "file", "")
      repo = Map.get(req.query, "repo", RemoteRegistry.default_repo())
      branch = Map.get(req.query, "branch", RemoteRegistry.default_branch())
      data = RemoteRegistry.preview(file, repo: repo, branch: branch, cache_dir: studio.project.cache_dir)
      Response.json(data)
    end
  end

  defp handle_api(_studio, req, "ui/remote/demo") do
    # Strictly requires Sec-Fetch-Site: same-origin
    if String.downcase(Request.header(req, "sec-fetch-site", "")) != "same-origin" do
      Response.json(%{"error" => "Remote demo iframe requires same-origin"}, 403)
    else
      html = "<!doctype html><html><body style='font-family:sans-serif;padding:20px'><h3>Component Demo Sandbox</h3><p>Loaded safely in same-origin sandbox.</p></body></html>"
      Response.html(html, 200, %{"X-Frame-Options" => "SAMEORIGIN"})
    end
  end

  defp handle_api(studio, req, "ui/remote/install") do
    with nil <- require_mutation(req) do
      body = Request.json(req) || %{}
      {src_rel, src_ns} = studio.project.sources |> Enum.at(0) || {"ui", "App.Ui"}
      dest_dir = Path.join([studio.project.root, src_rel, "components"])

      res =
        RemoteRegistry.install_pinned(body["file"] || "", dest_dir,
          repo: body["repo"] || RemoteRegistry.default_repo(),
          branch: body["branch"] || RemoteRegistry.default_branch(),
          commit: body["commit"],
          namespace: "#{src_ns}.Components",
          project_root: studio.project.root,
          force: body["force"] === true
        )

      Project.refresh(studio.project)
      Response.json(Map.put(res, "ok", true))
    end
  end

  defp handle_api(studio, req, "ui/add") do
    with nil <- require_mutation(req) do
      body = Request.json(req) || %{}
      {src_rel, src_ns} = studio.project.sources |> Enum.at(0) || {"ui", "App.Ui"}
      dest = Path.join([studio.project.root, src_rel, "components"])
      path = UiKit.add(body["name"] || "", dest, namespace: "#{src_ns}.Components", overwrite: body["force"] === true)
      Project.refresh(studio.project)
      Response.json(%{"ok" => true, "path" => path})
    end
  end

  defp handle_api(studio, req, "ui/crud") do
    with nil <- require_mutation(req) do
      body = Request.json(req) || %{}
      res =
        Lyn.Cli.UiScaffold.generate_crud(body["model"] || "Item", studio.project,
          fields: body["fields"],
          virtual: body["virtual"] === true,
          auth: body["auth"] === true,
          force: body["force"] === true
        )

      Project.refresh(studio.project)
      Response.json(Map.put(res, "ok", true))
    end
  end

  defp handle_api(studio, req, "ui/export") do
    with nil <- require_mutation(req) do
      body = Request.json(req) || %{}
      rel = to_string(body["file"] || "")
      full = Path.expand(rel, studio.project.root)

      if not String.starts_with?(full, studio.project.root <> "/") or not String.ends_with?(full, ".lynx") or not File.regular?(full) do
        Response.json(%{"error" => "File must be a valid .lynx file inside the project"}, 400)
      else
        bundle = UiKit.export(full, nil, body)
        Response.json(%{"ok" => true, "bundle" => bundle})
      end
    end
  end

  defp handle_api(studio, req, "ui/install") do
    with nil <- require_mutation(req) do
      body = Request.json(req) || %{}
      {src_rel, src_ns} = studio.project.sources |> Enum.at(0) || {"ui", "App.Ui"}
      dest = Path.join([studio.project.root, src_rel, "components"])
      path = UiKit.install(body["bundle"] || "", dest, namespace: "#{src_ns}.Components", overwrite: body["force"] === true)
      Project.refresh(studio.project)
      Response.json(%{"ok" => true, "path" => path})
    end
  end

  defp handle_api(studio, _req, "diagnostics") do
    res = Project.check(studio.project)

    probs =
      Enum.map(res.problems, fn p ->
        %{"file" => p.file, "line" => p.line, "column" => p.column, "message" => p.message}
      end)

    Response.json(%{"files" => res.files, "problems" => probs})
  end

  defp handle_api(_studio, _req, action) do
    Response.json(%{"error" => "Unknown Studio API action: #{action}"}, 404)
  end

  defp read_only_sql?(sql) do
    stripped = sql |> String.trim() |> String.trim_trailing(";")
    no_strings = Regex.replace(~r/'(?:''|[^'])*'/, stripped, "''")
    not String.contains?(no_strings, ";") and
      Regex.match?(~r/^\s*(?:SELECT|EXPLAIN|SHOW|DESCRIBE|PRAGMA\s+[A-Za-z_][A-Za-z0-9_]*\s*(?:\([^)]*\))?\s*\z)/i, stripped)
  end

  # By a guard of its own, or because only the admin console may call it
  defp guarded?(function) do
    function.auth != nil or function.permissions != [] or Lyn.Admin.AdminPanel.admin_only?(function)
  end

  defp parse_int(nil, def_val), do: def_val
  defp parse_int(i, _def_val) when is_integer(i), do: i

  defp parse_int(s, def_val) when is_binary(s) do
    case Integer.parse(String.trim(s)) do
      {i, ""} -> i
      _ -> def_val
    end
  end

  defp parse_int(_, def_val), do: def_val

  defp load_studio_html do
    html = File.read!(find_priv_file!("studio.html"))
    # The component graph view is one file shared by every Lyn port
    graph = File.read!(find_priv_file!("studio-graph.js"))
    String.replace(html, "</body>", "<script>\n" <> graph <> "</script>\n</body>")
  end

  def find_priv_file!(name) do
    candidates = [
      Path.join([System.get_env("LYN_PACKAGE_ROOT") || "", "priv", name]),
      Path.join([:code.priv_dir(:lyn) |> to_string(), name]),
      Path.expand("../../../priv/#{name}", __DIR__),
      Path.expand("../../priv/#{name}", __DIR__),
      Path.join([File.cwd!(), "priv", name])
    ]

    Enum.find(candidates, fn p -> p != "" and File.regular?(p) end) ||
      raise RuntimeError, "Missing priv/#{name}"
  end
end
