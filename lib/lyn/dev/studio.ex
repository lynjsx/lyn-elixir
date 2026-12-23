defmodule Lyn.Dev.Studio do
  @moduledoc """
  Lyn Studio (`/_lyn/studio`), in development only: its page, which is the same file in every Lyn port
  (`priv/ui/studio.html`), and the API behind it. lyn-php's docs/studio-api.md describes both.

  Studio runs SQL, shows secrets and signs in as anybody, so who may use it comes first (H-01): never in production, only
  under a `Host` that DNS rebinding can't use, never for another site's page, and only for a visitor on this computer
  (`Lyn.Http.LocalVisitor`) or one that the app's own `guard:` answers `true` for. What changes something, or fetches
  code, also needs a header that only Studio's page sends. It all happens before the app's middleware and CORS.
  """

  alias Lyn.{Auth, Cache, Db, Live, Project, Queue, Schedule}
  alias Lyn.Cli.UiScaffold
  alias Lyn.Compiler.SourceFile
  alias Lyn.Config.Env
  alias Lyn.Db.{Migrator, Schema}
  alias Lyn.Dev.{Activity, Gate, Mask, PortInfo, Profiler, RunNow, SharedPages, SqlGuard, Tables}
  alias Lyn.Http.{Attributes, JsonBody, LocalVisitor, Request, Response, SafeJson}
  alias Lyn.Runtime.{ComponentRegistry, RpcError, ServerRegistry}
  alias Lyn.Service.{Mesh, ServiceAuth}
  alias Lyn.Ui.{RemoteDemo, RemoteRegistry, UiKit}

  @prefix "/_lyn/studio"
  @header "x-lyn-studio"
  @hosts_env "LYN_STUDIO_HOSTS"

  # What each action asks for besides being let in: `:read` nothing, `:call` a call by Studio's page, `:mutation` such a
  # call with POST, `:frame` Studio's page loading it into a frame
  @actions %{
    "overview" => :read,
    "routes" => :read,
    "graph" => :read,
    "services" => :read,
    "middlewares" => :read,
    "impersonation" => :read,
    "impersonation/start" => :mutation,
    "impersonation/stop" => :mutation,
    "env/reveal" => :mutation,
    "db/connections" => :read,
    "db/tables" => :read,
    "db/rows" => :read,
    "db/query" => :mutation,
    "migrations" => :read,
    "migrations/run" => :mutation,
    "migrations/rollback" => :mutation,
    "queue" => :read,
    "queue/work" => :mutation,
    "queue/retry" => :mutation,
    "queue/forget" => :mutation,
    # (what the app sent to people: Studio's page has to ask)
    "live" => :call,
    "live/send" => :mutation,
    "schedules" => :read,
    "schedules/run" => :mutation,
    "mail" => :call,
    "mail/message" => :call,
    "mail/clear" => :mutation,
    "cache" => :read,
    "cache/forget" => :mutation,
    "cache/flush" => :mutation,
    "profiler" => :read,
    "profiler/clear" => :mutation,
    "ui/catalog" => :read,
    "ui/remote" => :call,
    "ui/remote/preview" => :call,
    "ui/remote/demo" => :frame,
    "ui/remote/install" => :mutation,
    "ui/add" => :mutation,
    "ui/crud" => :mutation,
    "ui/export" => :mutation,
    "ui/install" => :mutation,
    "diagnostics" => :read
  }

  # Those with a `connection`: a query parameter of the reads, a field of the mutations
  @with_connection ~w(db/tables db/rows db/query migrations migrations/run migrations/rollback)
  @default "default"
  @max_payload 65_536

  defstruct [:project, :profiler, :guard, :migrations_dir, middlewares: nil, allowed_hosts: []]

  def prefix, do: @prefix

  @doc "The actions of the API, and what each asks of a call."
  def actions, do: @actions

  @doc """
  `guard:` a function of the request that answers `true` for who may use Studio, instead of the visitors on this computer;
  `allowed_hosts:` names it answers to besides localhost and IP addresses (`LYN_STUDIO_HOSTS` in .env does the same);
  `migrations_dir:` when it isn't the project's.
  """
  def new(%Project{} = project, %Profiler{} = profiler, opts \\ []) do
    %__MODULE__{
      project: project,
      profiler: profiler,
      guard: Keyword.get(opts, :guard),
      migrations_dir: Keyword.get(opts, :migrations_dir) || project.migrations_dir,
      allowed_hosts: Keyword.get(opts, :allowed_hosts, [])
    }
  end

  def handles?(%__MODULE__{}, path) when is_binary(path), do: path == @prefix or String.starts_with?(path, @prefix <> "/")

  # --- Who gets in ------------------------------------------------------------------------------------------------------

  @doc "Why a request to Studio or hot reloading isn't answered, as a response, or nil: its `Host`, or another site sent it."
  def refuse_request(%__MODULE__{} = studio, %Request{} = req) do
    cond do
      name = refused_host(studio, req) ->
        refuse(
          "Lyn Studio doesn't answer to the host name '#{name}': only to localhost, *.localhost, IP addresses and the names you allow," <>
            " so that a page on another site can't reach it through DNS rebinding. To open Studio at this name, add" <>
            " #{@hosts_env}=#{name} to .env (or give allowed_hosts to App.studio/2)."
        )

      Gate.from_other_site?(req) ->
        refuse("Lyn dev tools do not answer requests from other sites. Open the URL directly.")

      true ->
        refuse_other_origin(req)
    end
  end

  # Behind a guard, Studio may have a real domain: then Host is only checked when names are allowed
  defp refused_host(studio, req) do
    allowed = Gate.allowed_names(studio.allowed_hosts, @hosts_env)
    if studio.guard == nil or allowed != [], do: Gate.refused_host(req, allowed, numbers: studio.guard == nil)
  end

  @doc """
  Whether this visitor's pages come with source maps, which hold the whole source file: the developer's do, at a name that
  a website can't point at this machine. A guard has no say, and without Studio the names are the same.
  """
  def shows_source?(studio, %Request{} = req) do
    allowed = Gate.allowed_names((studio || %__MODULE__{}).allowed_hosts, @hosts_env)
    LocalVisitor.local?(req.raw_peer, req.headers) and Gate.refused_host(req, allowed, numbers: true) == nil
  end

  defp refuse_other_origin(req) do
    if Gate.other_origin?(req), do: refuse("Cross-origin requests to Lyn Studio are not allowed")
  end

  # (a message can repeat what was sent, or what a driver was given)
  defp refuse(message, status \\ 403, headers \\ %{}), do: json(%{"error" => Mask.message(message)}, status, headers)

  # Only `true` lets a request in: a guard that gives nil or a user must not open Studio to guests
  defp refuse_visitor(%{guard: nil}, req) do
    if not LocalVisitor.local?(req.raw_peer, req.headers) do
      refuse("Lyn Studio is restricted to localhost unless an explicit guard is configured#{LocalVisitor.reason(req.headers)}")
    end
  end

  defp refuse_visitor(%{guard: guard}, req), do: if(guard.(req) !== true, do: refuse("Forbidden"))

  defp refuse_call(:read, _req), do: nil

  # Another site can't add this header without a CORS preflight that Studio never answers
  defp refuse_call(:call, req) do
    cond do
      Request.header(req, @header) != "1" -> refuse("Missing X-Lyn-Studio header")
      not Gate.from_own_page?(req) -> refuse("Cross-site requests to Lyn Studio are not allowed")
      true -> refuse_other_origin(req)
    end
  end

  defp refuse_call(:mutation, req) do
    if req.method == "POST", do: refuse_call(:call, req), else: refuse("Method Not Allowed", 405, %{"Allow" => "POST"})
  end

  # A frame can't send a header, so the browser has to say where the request is from. One that doesn't isn't trusted: this
  # page runs code
  defp refuse_call(:frame, req) do
    if Gate.same_origin_frame?(req) do
      refuse_other_origin(req)
    else
      Response.text("Lyn Studio only shows this page inside Studio itself (it needs a browser that sends Sec-Fetch-Site: same-origin).", 403)
    end
  end

  # --- Requests ---------------------------------------------------------------------------------------------------------

  def handle(%__MODULE__{} = studio, %Request{} = req) do
    if Env.is_production?() do
      refuse("Lyn Studio is disabled in production")
    else
      refuse_request(studio, req) || refuse_visitor(studio, req) || answer(studio, req, String.replace_prefix(req.path, @prefix, ""))
    end
  end

  defp answer(studio, _req, path) when path in ["", "/"] do
    Activity.renew(studio.project)
    page = SharedPages.page("studio.html", %{"__STUDIO_GRAPH_JS__" => SharedPages.file("studio-graph.js")})

    Response.html(page, 200, %{
      "Cache-Control" => "no-store",
      "X-Content-Type-Options" => "nosniff",
      "X-Frame-Options" => "DENY",
      "Referrer-Policy" => "no-referrer"
    })
  end

  defp answer(studio, req, "/api/" <> action) do
    case @actions[action] do
      nil -> refuse("Unknown studio endpoint", 404)
      asks -> refuse_call(asks, req) || run(studio, req, action)
    end
  end

  defp answer(_studio, _req, _path), do: Response.text("Not Found", 404)

  defp run(studio, req, action) do
    Activity.renew(studio.project)
    # (also where no field of the body is read)
    if @actions[action] == :mutation, do: JsonBody.of(req)

    case if(action in @with_connection, do: on_connection(action, studio, req), else: api(action, studio, req)) do
      %Response{} = response -> response
      data -> json(data)
    end
  rescue
    e in JsonBody.Error -> refuse(e.message, e.status)
    e in RpcError -> refuse(Exception.message(e), e.status)
    e -> refuse(Exception.message(e), 500)
  catch
    # (a process that the action asked is gone)
    kind, reason -> refuse(Mask.reason(kind, reason), 500)
  end

  # The connection that is asked for comes before everything else that may be wrong
  defp on_connection(action, studio, req) do
    asked =
      if @actions[action] == :mutation,
        do: req |> JsonBody.of() |> JsonBody.only_text("connection"),
        else: req.query["connection"] || ""

    cond do
      asked in ["", @default] -> api(action, studio, req, @default)
      List.keymember?(Db.connections(), asked, 0) -> api(action, studio, req, asked)
      true -> refuse("No connection is called \"#{asked |> String.replace_invalid() |> String.slice(0, 100)}\"", 404)
    end
  end

  # (valid JSON whatever is in it: a table's old bytes, a file's name)
  defp json(data, status \\ 200, headers \\ %{}) do
    Response.make(SafeJson.encode(data), "application/json; charset=utf-8", status, Map.merge(%{"Cache-Control" => "no-store", "X-Content-Type-Options" => "nosniff"}, headers))
  end

  # --- Overview ---------------------------------------------------------------------------------------------------------

  defp api("overview", studio, _req) do
    {microseconds, result} = :timer.tc(fn -> Project.refresh(studio.project) end)
    refresh_ms = Float.round(microseconds / 1000, 2)

    if result.compiled > 0 or Profiler.last_compile(studio.profiler) == nil do
      Profiler.record_compile(studio.profiler, refresh_ms, result.compiled, result.total)
    end

    components = ComponentRegistry.all()
    interactive = Enum.count(components, & &1.interactive)
    entries = Profiler.entries(studio.profiler)
    tables = tables_or_none()

    %{
      "root" => studio.project.root,
      "navigation" => studio.project.navigation,
      "filesCount" => result.total,
      "componentsCount" => length(components),
      "interactiveComponentsCount" => interactive,
      "staticComponentsCount" => length(components) - interactive,
      "pagesCount" => length(result.route_table.pages),
      "endpointsCount" => length(result.route_table.endpoints),
      "serverFunctionsCount" => length(server_functions()),
      # (the overview is there while the database can't be opened: its own tab says why)
      "dbConnected" => tables != nil,
      "dbDriver" => if(Db.has_connection?(), do: Db.driver()),
      "tablesCount" => length(tables || []),
      "recentRequests" => length(entries),
      "recentErrors" => Enum.count(entries, &((&1["status"] || 200) >= 500 or &1["error"] not in [nil, ""])),
      "lastCompile" => Profiler.last_compile(studio.profiler),
      "refreshMs" => refresh_ms,
      "env" => Env.partly_masked(),
      "framework" => PortInfo.framework(studio.project),
      "features" => PortInfo.studio_features(),
      "text" => PortInfo.studio_text()
    }
  end

  defp api("env/reveal", _studio, req) do
    key = req |> JsonBody.of() |> JsonBody.text("key")

    case if(key != "", do: Env.loaded(key)) do
      nil -> refuse("Unknown .env variable", 404)
      value -> %{"key" => key, "value" => value}
    end
  end

  # --- Routes -----------------------------------------------------------------------------------------------------------

  defp api("routes", studio, _req) do
    routes = Project.boot(studio.project).route_table

    %{
      "pages" =>
        for page <- routes.pages do
          %{
            "method" => "GET",
            "path" => page.path,
            "component" => page.component.fqn,
            "layouts" => Enum.map(page.layouts, & &1.fqn),
            "attributes" => Attributes.describe(page.component)
          }
        end,
      "endpoints" =>
        for endpoint <- routes.endpoints do
          %{
            "method" => endpoint.method,
            "path" => endpoint.path,
            "function" => endpoint.function.fqn,
            "params" => params(endpoint.function),
            "attributes" => Attributes.describe(endpoint.function)
          }
        end,
      "serverFunctions" =>
        for function <- server_functions() do
          %{
            "function" => function.fqn,
            "path" => Project.display(studio.project, function.file),
            "line" => function.line,
            "callers" => callers(function, studio.project),
            "signature" => signature(function),
            "params" => function |> params() |> Enum.map(&Map.delete(&1, "nullable")),
            "attributes" => Attributes.describe(function)
          }
        end
    }
  end

  defp api("graph", studio, _req) do
    Project.refresh(studio.project)
    Project.graph(studio.project)
  end

  defp api("services", _studio, _req) do
    Mesh.boot_from_env()

    %{
      "self" => Mesh.self_name() || "",
      "services" =>
        for {name, urls} <- Enum.sort(Mesh.services()) do
          %{
            "name" => name,
            "url" => List.first(urls) || "",
            "urls" => urls,
            "replicas" => length(urls),
            "prefixes" => [],
            "timeoutSeconds" => Mesh.timeout(),
            # (each other address gets one try when one doesn't answer)
            "retries" => max(0, length(urls) - 1),
            "signed" => ServiceAuth.signs?()
          }
        end
    }
  end

  defp api("middlewares", studio, _req) do
    routes = Project.boot(studio.project).route_table
    row = fn kind, method, target, target_of -> route_row(kind, method, target, target_of) end

    %{
      "global" => if(studio.middlewares, do: studio.middlewares.(), else: []),
      "builtin" => middleware_samples(),
      "routes" =>
        Enum.map(routes.pages, &row.("page", "GET", &1.path, &1.component)) ++
          Enum.map(routes.endpoints, &row.("endpoint", &1.method, &1.path, &1.function)) ++
          Enum.map(server_functions(), &row.("rpc", "RPC", "#{&1.fqn}()", &1))
    }
  end

  # --- Signing in as somebody -------------------------------------------------------------------------------------------

  defp api("impersonation", studio, _req) do
    Project.boot(studio.project)
    Map.put(signed_in(), "accounts", Auth.impersonatable_accounts(50))
  end

  defp api("impersonation/start", studio, req) do
    Project.boot(studio.project)
    body = JsonBody.of(req)
    id = JsonBody.id(body)
    email = body |> JsonBody.text("email") |> String.trim()

    # Nothing about the session changes before there is an account to change to
    account = if id != nil or email != "", do: Auth.find_account(id, email)

    cond do
      id == nil and email == "" ->
        refuse("Specify an account id or email to impersonate", 400)

      account == nil ->
        refuse("No account with #{if id != nil, do: "the id '#{id}'", else: "the email '#{email}'"}", 404)

      not Auth.can_impersonate?() ->
        refuse(
          "The app decides itself who is signed in (current_user_resolver, or a stateless token), so Studio can't switch the account." <>
            " Give impersonate_handler and stop_impersonating_handler to Lyn.Auth.configure/1 to say how.",
          409
        )

      true ->
        Auth.impersonate(account)
        Map.put(signed_in(), "ok", true)
    end
  end

  defp api("impersonation/stop", studio, _req) do
    Project.boot(studio.project)
    Auth.stop_impersonating()
    Map.put(signed_in(), "ok", true)
  end

  # --- Database ---------------------------------------------------------------------------------------------------------

  defp api("db/connections", _studio, _req) do
    connections = Db.connections()

    %{
      "default" => if(List.keymember?(connections, @default, 0), do: @default),
      "connections" => for({name, driver} <- connections, do: %{"name" => name, "driver" => driver})
    }
  end

  # --- Queue ------------------------------------------------------------------------------------------------------------

  defp api("queue", _studio, _req) do
    if Db.has_connection?(Queue.connection()) do
      %{
        "connected" => true,
        "initialized" => Queue.initialized?(),
        "stats" => Queue.stats(),
        "jobs" => Enum.map(Queue.list(nil, 50), &job/1),
        "failed" => Enum.map(Queue.failed(50), &failed_job/1),
        "progress" => Enum.map(Queue.recent_progress(25), &Map.merge(&1, %{"message" => Mask.secrets(&1["message"] || ""), "error" => masked(&1["error"])}))
      }
    else
      %{"connected" => false, "initialized" => false, "stats" => nil, "jobs" => [], "failed" => [], "progress" => []}
    end
  end

  defp api("queue/work", studio, req) do
    queue_connected(fn ->
      Project.boot(studio.project)
      body = JsonBody.of(req)
      wanted = body |> JsonBody.text("queue") |> String.trim()
      active = Map.keys(Queue.stats()["queues"])

      queues =
        cond do
          wanted != "" -> wanted
          active != [] -> active
          true -> "default"
        end

      processed = Queue.work(queues, sleep_ms: 10, max_jobs: JsonBody.number(body, "maxJobs", 25, 1, 100), stop_when_empty: true)
      %{"ok" => true, "processed" => processed, "stats" => Queue.stats()}
    end)
  end

  defp api("queue/retry", _studio, req) do
    for_failed_jobs(req, fn -> %{"retried" => length(Queue.retry_all())} end, fn id ->
      with new when new != nil <- Queue.retry_failed(id), do: %{"retried" => 1, "jobId" => new}
    end)
  end

  defp api("queue/forget", _studio, req) do
    for_failed_jobs(req, fn -> %{"removed" => Queue.flush_failed()} end, fn id -> if Queue.forget(id), do: %{"removed" => 1} end)
  end

  # --- Activity ---------------------------------------------------------------------------------------------------------

  defp api("live", studio, _req) do
    Project.boot(studio.project)
    live = Live.overview()
    Map.merge(live, %{"history" => "all", "payloads" => true, "error" => live["error"] && Mask.message(live["error"])})
  end

  defp api("live/send", studio, req) do
    Project.boot(studio.project)
    body = JsonBody.of(req)
    channel = body |> JsonBody.text("channel") |> String.trim()
    text = body |> JsonBody.only_text("payload") |> String.trim()

    cond do
      channel == "" -> refuse("A channel is required", 400)
      Live.pattern?(channel) -> refuse("\"#{channel}\" stands for many channels: write the name of one", 422)
      byte_size(text) > @max_payload -> refuse("\"payload\" is longer than 64 KiB", 422)
      true -> send_event(channel, text)
    end
  end

  defp api("schedules", studio, _req) do
    Project.boot(studio.project)
    known = Activity.runs(Activity.dir(studio.project))

    %{
      # (in files, which `lynx schedule:work` writes too)
      "scope" => "shared",
      "tasks" =>
        for {{key, task}, i} <- Enum.with_index(Schedule.keyed()) do
          problem = Schedule.problem(task)
          run = if known != :unknown, do: known[Activity.task_key(key)]

          %{
            "id" => Schedule.id(task, i),
            "name" => task.name,
            "description" => with("" <- task.description, do: nil),
            "expression" => to_string(task.expression),
            "timezone" => "UTC",
            "problem" => problem,
            "nextRun" => with(nil <- problem, %DateTime{} = at <- Schedule.Task.next_run_date(task), do: DateTime.to_unix(at), else: (_ -> nil)),
            "running" => if(known != :unknown, do: (run != nil and run.running) or RunNow.running?(studio.project, Schedule.id(task, i))),
            "lastRun" => run && run.last
          }
        end
    }
  end

  defp api("schedules/run", studio, req) do
    Project.boot(studio.project)

    case req |> JsonBody.of() |> JsonBody.id() do
      nil ->
        refuse("An id is required", 400)

      id ->
        if Schedule.find(to_string(id)) do
          run = RunNow.run(studio.project, to_string(id))
          %{"ok" => run.status in [:ran, :running], "status" => to_string(run.status), "durationMs" => run.ms, "error" => run.error}
        else
          refuse("No task has this id", 404)
        end
    end
  end

  defp api("mail", studio, _req) do
    %{
      "scope" => "shared",
      "messages" => for(mail <- mails(studio), do: Map.take(mail, ~w(id sentAt to recipients subject transport status error)))
    }
  end

  defp api("mail/message", studio, req) do
    case query(req, "id") do
      "" -> refuse("An id is required", 400)
      id -> Enum.find(mails(studio), &(&1["id"] == id)) || refuse("This mail is no longer kept", 404)
    end
  end

  defp api("mail/clear", studio, _req) do
    Activity.clear_mails(Activity.dir(studio.project))
    %{"ok" => true}
  end

  # --- Cache ------------------------------------------------------------------------------------------------------------

  # The keys, never the values: those may be what one visitor saw
  defp api("cache", _studio, _req) do
    listed = Cache.entries(200)

    %{
      "store" => Cache.store().__struct__ |> Module.split() |> List.last(),
      "listed" => listed != :unlisted,
      "entries" => with({:ok, entries} <- listed, do: Enum.map(entries, &%{"key" => &1.key, "bytes" => &1.bytes, "expiresAt" => &1.expires_at}), else: (_ -> [])),
      "now" => System.system_time(:second),
      "error" => with({:error, why} <- listed, do: Mask.reason(why), else: (_ -> nil))
    }
  end

  defp api("cache/forget", _studio, req) do
    case req |> JsonBody.of() |> JsonBody.text("key") do
      "" -> refuse("Missing key", 422)
      key -> %{"ok" => Cache.forget(key)}
    end
  end

  defp api("cache/flush", _studio, _req), do: %{"ok" => Cache.flush()}

  # --- Profiler and diagnostics -----------------------------------------------------------------------------------------

  defp api("profiler", studio, _req), do: %{"entries" => Profiler.entries(studio.profiler)}

  defp api("profiler/clear", studio, _req) do
    Profiler.clear(studio.profiler)
    %{"ok" => true}
  end

  defp api("diagnostics", studio, _req) do
    result = Project.check(studio.project)

    problems =
      for problem <- result.problems do
        %{
          "message" => Mask.message(problem.message),
          "file" => Project.display(studio.project, problem.file || ""),
          "line" => problem.line || 0,
          "column" => problem.column || 0,
          "severity" => "error"
        }
      end

    errors = Enum.frequencies_by(problems, & &1["file"])
    files = result.checked |> Enum.map(&Project.display(studio.project, &1)) |> Enum.concat(Map.keys(errors)) |> Enum.uniq()

    %{
      "files" => result.files,
      "checked" => files |> Enum.map(&%{"file" => &1, "errors" => Map.get(errors, &1, 0), "warnings" => 0}) |> Enum.sort_by(&{-&1["errors"], &1["file"]}),
      "problems" => problems
    }
  end

  # --- UI kit -----------------------------------------------------------------------------------------------------------

  defp api("ui/catalog", studio, _req) do
    {folder, _} = Project.components_target(studio.project)

    Map.merge(target(studio), %{
      "catalog" => Enum.map(UiKit.catalog(), &Map.put(&1, "installed", UiKit.installed?(&1["name"], folder))),
      "tables" => Enum.reject(tables_or_none() || [], &String.starts_with?(&1, ["_lyn_", "lyn_"])),
      "files" => studio.project |> Project.source_files() |> Enum.map(&Project.display(studio.project, &1)) |> Enum.sort()
    })
  end

  defp api("ui/remote", studio, req) do
    {folder, _} = Project.components_target(studio.project)
    listing = RemoteRegistry.list(remote(req) ++ [cache_dir: studio.project.cache_dir, refresh: query(req, "refresh") == "1"])

    listing
    |> Map.update!("items", fn items -> Enum.map(items, &Map.put(&1, "installed", UiKit.installed?(&1["name"], folder))) end)
    |> Map.merge(target(studio))
  end

  defp api("ui/remote/preview", _studio, req) do
    case query(req, "file") do
      "" -> refuse("File parameter is required", 400)
      file -> RemoteRegistry.preview(file, remote(req))
    end
  end

  # For the sandboxed frame in Studio's page: the code runs in a process of its own, see RemoteDemo
  defp api("ui/remote/demo", _studio, req) do
    file = query(req, "file")
    demo = query(req, "demo")

    if file == "" or demo == "" do
      Response.text("Both file and demo parameters are required", 400, RemoteDemo.headers())
    else
      try do
        component = RemoteRegistry.preview(file, remote(req))
        # (of the same commit)
        usage = RemoteRegistry.preview(demo, Keyword.put(remote(req), :branch, component["commit"]))
        name = file |> Path.basename() |> String.replace_suffix(".lyn-ui.json", "") |> SourceFile.without_extension()
        Response.html(RemoteDemo.render(component["source"], usage["source"], name <> " Demo"), 200, RemoteDemo.headers())
      rescue
        e -> Response.text(Mask.secrets(Exception.message(e)), 500, RemoteDemo.headers())
      end
    end
  end

  defp api("ui/remote/install", studio, req) do
    body = JsonBody.of(req)
    file = body |> JsonBody.text("file") |> String.trim()
    commit = JsonBody.text(body, "commit")
    named = fn key -> with "" <- body |> JsonBody.text(key) |> String.trim(), do: nil end
    options = [repo: named.("repo"), branch: named.("branch"), force: JsonBody.flag(body, "force"), project: studio.project]

    cond do
      file == "" ->
        refuse("Component file is required", 400)

      # Installs the commit that was looked at, not what the branch points to by now
      commit != "" and not Regex.match?(~r/\A(?:[0-9a-f]{40}|[0-9a-f]{64})\z/, commit) ->
        refuse("\"commit\" must be a full commit id (40 or 64 hexadecimal digits)", 422)

      true ->
        {folder, _} = Project.components_target(studio.project)
        done = RemoteRegistry.install_pinned(file, folder, if(commit == "", do: options, else: Keyword.put(options, :commit, commit)))
        studio |> installed(done["path"]) |> Map.merge(Map.take(done, ["commit", "sha256"]))
    end
  end

  defp api("ui/add", studio, req) do
    body = JsonBody.of(req)
    name = body |> JsonBody.text("name") |> String.trim()
    force = JsonBody.flag(body, "force")
    {folder, _} = Project.components_target(studio.project)
    if name == "", do: refuse("Component name is required", 400), else: installed(studio, UiKit.add(name, folder, overwrite: force, project: studio.project))
  end

  defp api("ui/install", studio, req) do
    body = JsonBody.of(req)
    bundle = body |> JsonBody.text("bundle") |> String.trim()
    force = JsonBody.flag(body, "force")
    {folder, _} = Project.components_target(studio.project)

    if bundle == "" do
      refuse("Paste a .lyn-ui.json bundle to install", 400)
    else
      # (its text, never the path of a file on this computer)
      case JSON.decode(bundle) do
        {:ok, %{} = bundle} -> installed(studio, UiKit.install(bundle, folder, overwrite: force, project: studio.project))
        _ -> refuse("Invalid .lyn-ui.json bundle: it isn't a JSON object", 400)
      end
    end
  end

  defp api("ui/export", studio, req) do
    body = JsonBody.of(req)
    file = body |> JsonBody.text("file") |> String.trim() |> String.trim_leading("/")
    meta = Map.new(["name", "version", "author", "description"], &{&1, JsonBody.text(body, &1)})

    if file == "" or String.contains?(file, ["..", <<0>>]) do
      refuse("A .lynx or .lex file of the project is required", 400)
    else
      path = Path.expand(file, studio.project.root)

      # (a link in the project to a file elsewhere isn't one of its files)
      if path in Project.source_files(studio.project) and Project.inside?(studio.project, path) do
        %{"ok" => true, "bundle" => UiKit.export(path, nil, meta, project: studio.project)}
      else
        refuse("Only .lynx and .lex files inside configured project sources can be exported", 404)
      end
    end
  end

  defp api("ui/crud", studio, req) do
    body = JsonBody.of(req)
    model = body |> JsonBody.text("model") |> String.trim()
    fields = body |> JsonBody.text("fields") |> String.trim()
    virtual = JsonBody.flag(body, "virtual")
    options = [fields: fields, virtual: virtual, auth: JsonBody.flag(body, "auth"), force: JsonBody.flag(body, "force")]

    if model == "" do
      refuse("Model or table name is required", 400)
    else
      made = UiScaffold.generate_crud(model, studio.project, options)

      %{
        "ok" => true,
        "path" => Project.display(studio.project, made["path"]),
        "component" => made["component"],
        "table" => made["table"],
        "route" => made["route"],
        "mode" => if(virtual, do: "VirtualList", else: "Paginated DataTable")
      }
    end
  end

  # --- The database, on the connection that was asked for ---------------------------------------------------------------

  defp api("db/tables", _studio, _req, connection) do
    if Db.has_connection?(connection),
      do: %{"connected" => true, "driver" => Db.driver(connection), "tables" => Tables.list(connection)},
      else: %{"connected" => false, "tables" => []}
  end

  defp api("db/rows", _studio, req, connection) do
    # (its name as it is: a table may be called " x")
    table = with name when not is_binary(name) <- req.query["table"], do: ""

    connected(connection, fn ->
      if table != "" and table in Schema.tables(connection),
        do: Tables.page(table, number(query(req, "page"), 1, 1_000_000_000), number(query(req, "perPage"), 25, 100), connection),
        else: refuse("Unknown table", 404)
    end)
  end

  defp api("db/query", _studio, req, connection) do
    body = JsonBody.of(req)
    sql = body |> JsonBody.text("sql") |> String.trim()
    allow_write = JsonBody.exact_flag(body, "allowWrite")

    connected(connection, fn ->
      problem = SqlGuard.problem(sql)

      cond do
        sql == "" ->
          refuse("SQL query is required", 400)

        problem == nil ->
          {microseconds, read} = :timer.tc(fn -> Db.read(sql, keep: 200, connection: connection) end)
          %{"type" => "select", "rows" => Tables.objects(read), "count" => read.count, "durationMs" => Float.round(microseconds / 1000, 2)}

        allow_write ->
          typed(sql, connection)

        true ->
          refuse("Not run, because #{problem}. To run it anyway, enable \"Allow write queries\"")
      end
    end)
  end

  defp api("migrations", studio, _req, connection) do
    migrator = migrator(studio, connection)

    if Db.has_connection?(connection) do
      %{
        "connected" => true,
        "directory" => Project.display(studio.project, studio.migrations_dir),
        "runnable" => Migrator.runnable?(migrator),
        "migrations" => Migrator.status(migrator)
      }
    else
      %{"connected" => false, "migrations" => []}
    end
  end

  defp api("migrations/run", studio, _req, connection), do: migrated(studio, connection, "applied", &Migrator.migrate/1)
  defp api("migrations/rollback", studio, _req, connection), do: migrated(studio, connection, "rolledBack", &Migrator.rollback(&1, 1))

  defp migrated(studio, connection, name, fun) do
    connected(connection, fn ->
      migrator = migrator(studio, connection)

      if Migrator.runnable?(migrator),
        do: %{"ok" => true, name => fun.(migrator), "migrations" => Migrator.status(migrator)},
        else: refuse("This app's migrations run on the default connection only", 422)
    end)
  end

  # --- Shared by several actions ----------------------------------------------------------------------------------------

  defp installed(studio, path) do
    Project.refresh(studio.project)
    {_, namespace} = Project.components_target(studio.project)
    %{"ok" => true, "path" => Project.display(studio.project, path), "namespace" => namespace}
  end

  defp target(studio) do
    {folder, namespace} = Project.components_target(studio.project)
    %{"componentsDir" => Project.display(studio.project, folder), "componentsNamespace" => namespace}
  end

  # Which repository and branch a call is about; those that aren't given are left to RemoteRegistry
  defp remote(req), do: for(key <- [:repo, :branch], value = query(req, to_string(key)), value != "", do: {key, value})

  defp signed_in do
    Auth.clear_cache()
    user = Auth.user()
    %{"currentUser" => user && (Auth.account(user) || user), "isImpersonating" => Auth.impersonating?(), "impersonatorId" => Auth.impersonator_id()}
  end

  # Those that the code of some page or component calls: the browser can run no others
  defp server_functions, do: ServerRegistry.all() |> Enum.filter(&ServerRegistry.callable?/1) |> Enum.sort_by(&{&1.file, &1.line, &1.fqn})

  defp params(function) do
    for param <- function.params || [] do
      %{"name" => param.name, "type" => type(param), "optional" => param.optional == true, "nullable" => param.nullable == true}
    end
  end

  defp type(param), do: to_string(param.type || "any")

  # As "ui/pages/index.lynx:12"
  defp callers(function, project) do
    for {file, line} <- ServerRegistry.callers(function) |> Enum.sort() do
      if line, do: "#{Project.display(project, file)}:#{line}", else: Project.display(project, file)
    end
  end

  defp signature(function) do
    params = for param <- function.params || [], do: param.name <> if(param.type, do: " :: #{param.type}", else: "") <> if(param.optional, do: " \\\\ #{inspect(param.default)}", else: "")
    "#{function.fqn}(#{Enum.join(params, ", ")})"
  end

  # Protected: by a guard of its own, or because only the admin console may call it
  defp route_row(kind, method, target, meta) do
    %{
      "kind" => kind,
      "method" => method,
      "target" => target,
      "symbol" => meta.fqn,
      "middlewares" => Attributes.describe(meta),
      "protected" => meta.auth != nil or meta.permissions != [] or Lyn.Admin.AdminPanel.admin_only?(meta)
    }
  end

  @doc "The framework's own middlewares and attributes, with the code that adds each."
  def middleware_samples do
    for {name, usage, description} <- [
          {"Lyn.Http.SecurityHeaders", ~s|App.use_middleware(app, Lyn.Http.SecurityHeaders.new(%{"Content-Security-Policy" => "default-src 'self'"}))|,
           "Adds X-Content-Type-Options, X-Frame-Options, Referrer-Policy, Permissions-Policy, a baseline CSP, and HSTS over HTTPS. On by default; add it yourself to change what it sends"},
          {"Lyn.Http.Cors", ~s|App.use_middleware(app, Lyn.Http.Cors.new(allowed_origins: ["https://app.example.com"]))|, "Configurable CORS headers and OPTIONS preflight"},
          {"@auth", ~s|@auth or @auth "admin"|, "Requires a signed-in user and, with a name, an ability (302 on pages, 401 or 403 for endpoints and server functions)"},
          {"@permission", ~s|@permission "orders.refund"|, "Requires a permission of the user's roles and groups"},
          {"@rate_limit", "@rate_limit max: 60, decay: 60", "Limits how often one address may call, with HTTP 429 and Retry-After"},
          {"@middleware", "@middleware MyApp.RequestLog", "Runs middleware of your own around a page, an endpoint or a server function"}
        ],
        do: %{"name" => name, "usage" => usage, "description" => description}
  end

  # nil when there is no database, or it can't be opened
  defp tables_or_none do
    if Db.has_connection?(), do: Schema.tables()
  rescue
    _ -> nil
  end

  defp migrator(studio, connection), do: Migrator.new(studio.migrations_dir, connection)

  defp typed(sql, connection) do
    {microseconds, affected} = :timer.tc(fn -> Db.typed(sql, connection: connection) end)
    %{"type" => "statement", "affected" => affected, "durationMs" => Float.round(microseconds / 1000, 2)}
  rescue
    e in Db.Error -> if e.code == Db.left_open(), do: refuse(e.message, 422), else: reraise(e, __STACKTRACE__)
  end

  defp connected(connection, fun), do: if(Db.has_connection?(connection), do: fun.(), else: refuse("Database is not connected", 400))
  defp queue_connected(fun), do: connected(Queue.connection(), fun)

  # In production no mail is kept, and none that was kept before is shown
  defp mails(studio), do: Activity.mails(Activity.dir(studio.project))

  # Through the app's own publish, so that open pages get it like any event
  defp send_event(channel, text) do
    # (a name that no event can have, for example with a NUL in it)
    if String.contains?(channel, <<0>>), do: raise(JsonBody.Error, message: "A channel's name can't have a NUL in it")

    case if(text == "", do: {:ok, nil}, else: decoded(text)) do
      :error ->
        refuse("\"payload\" isn't valid JSON", 422)

      {:ok, payload} ->
        Live.publish(channel, payload)
        %{"ok" => true, "registered" => Live.registered?(channel)}
    end
  end

  # (what can be read but not sent on, like too many levels, isn't valid either)
  defp decoded(text) do
    with true <- String.valid?(text) and ServerRegistry.json_depth(text) <= 64, {:ok, payload} <- JSON.decode(text) do
      _ = JSON.encode!(payload)
      {:ok, payload}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp masked(text), do: if(is_binary(text), do: Mask.secrets(text), else: text)

  # Retrying or removing a failed job, or all of them
  defp for_failed_jobs(req, all, one) do
    queue_connected(fn ->
      body = JsonBody.of(req)
      all? = JsonBody.flag(body, "all")
      id = if not all?, do: JsonBody.id(body)

      result =
        cond do
          all? -> all.()
          id == nil -> refuse("Specify a failed job id or all=true", 400)
          true -> one.(id) || refuse("There is no failed job #{id}: it was retried or removed already", 404)
        end

      if is_struct(result), do: result, else: Map.merge(result, %{"ok" => true, "stats" => Queue.stats()})
    end)
  end

  defp job(job) do
    %{
      "id" => job.id,
      "queue" => job.queue,
      "name" => job.name,
      "payload" => job.payload,
      "attempts" => job.attempts,
      "maxAttempts" => job.max_attempts,
      "priority" => job.priority,
      "availableAt" => job.available_at,
      "reservedAt" => job.reserved_at,
      "reservedBy" => job.reserved_by,
      "uniqueKey" => job.unique_key,
      "lastError" => masked(job.last_error),
      "createdAt" => job.created_at
    }
  end

  defp failed_job(row), do: Map.take(row, ["id", "queue", "name", "payload", "attempts", "exception_class", "error_message", "trace", "failed_at"]) |> Map.merge(%{"error_message" => Mask.secrets(row["error_message"] || ""), "trace" => masked(row["trace"])})

  # A query parameter as text: "" when it is missing, or a list
  defp query(req, name) do
    case req.query[name] do
      value when is_binary(value) -> String.trim(value)
      _ -> ""
    end
  end

  defp number(text, default, most) do
    case Integer.parse(text) do
      {number, ""} -> number |> max(1) |> min(most)
      _ -> default
    end
  end
end
