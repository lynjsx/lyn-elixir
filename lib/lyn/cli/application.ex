defmodule Lyn.Cli.Application do
  @moduledoc """
  What each command of `lynx` does. `Lyn.Cli.Commands` has their names and options.
  """

  alias Lyn.{Auth, Project, Queue, Schedule}
  alias Lyn.Cli.{AppScaffold, Commands, Reports, Scaffold, UiScaffold}
  alias Lyn.Compiler.{FileCompiler, SourceFile}
  alias Lyn.Config.Env
  alias Lyn.Db.Migrator
  alias Lyn.Dev.Activity
  alias Lyn.Http.{App, Server}
  alias Lyn.Lsp.Server, as: LspServer
  alias Lyn.Runtime.{BrowserRuntime, ComponentRegistry, PageRenderer, ServerRegistry}
  alias Lyn.Service.{Mesh, ServiceAuth, Split}
  alias Lyn.Ui.UiKit

  def main(argv) do
    code = run(argv)
    if code != 0, do: System.halt(code)
    code
  end

  def run(argv) when is_list(argv) do
    [word | rest] = if argv == [], do: ["help"], else: argv
    command = Commands.find(word) || throw({:cli_error, Commands.unknown(word)})
    {words, flags} = parse!(command, rest)

    if flags["help"] do
      IO.puts(Commands.usage(command))
      0
    else
      # (an app's bootstrap file asks, and migrates only for a server)
      Project.serving(command in ["serve", "start"], fn -> dispatch(command, words, flags) end)
    end
  catch
    {:cli_error, message} ->
      IO.puts(:stderr, message)
      1
  end

  defp parse!(command, args) do
    Commands.parse!(command, args)
  rescue
    e in ArgumentError -> throw({:cli_error, Exception.message(e)})
  end

  defp dispatch("help", _pos, _flags) do
    IO.puts(help_text())
    0
  end

  defp dispatch("version", _pos, _flags) do
    IO.puts("lyn-elixir #{Lyn.version()} (Elixir #{System.version()}, OTP #{System.otp_release()})")
    0
  end

  defp dispatch("new", [dir | _], flags) do
    presets = Enum.uniq(for(name <- ~w(minimal api saas), flags[name], do: name) ++ List.wrap(flags["preset"]))
    if length(presets) > 1, do: throw({:cli_error, "lynx new makes one kind of app: #{Enum.join(presets, " or ")}"})
    if String.trim(dir) == "", do: throw({:cli_error, Commands.usage("new")})
    preset = List.first(presets) || "default"
    path = resolve_cwd_path(dir)
    files = rescue_message(fn -> AppScaffold.create_app(path, preset, Map.get(flags, "ext", "lynx")) end)
    here = if path == Path.expand(caller_cwd()), do: "", else: "  cd #{Commands.quoted(dir)}\n"

    IO.puts("""
    Created Lyn Elixir (#{preset}) app in #{dir} (#{length(files)} files).

    Next:
    #{here}  #{Commands.program()} serve

    App:    http://127.0.0.1:8080#{if preset == "api", do: "/api/health", else: "/"}
    Studio: http://127.0.0.1:8080/_lyn/studio\
    """)

    if not Lyn.Db.SqlitePort.available?(), do: IO.puts("\n" <> Lyn.Db.SqlitePort.missing())
    0
  end

  defp dispatch("compile", [file | _], flags) do
    path = resolve_cwd_path(file)
    compiled = FileCompiler.compile_source(File.read!(path), file: path)
    if out_ex = flags["out-ex"], do: File.write!(resolve_cwd_path(out_ex), compiled.elixir_code)
    if out_js = flags["out-js"], do: File.write!(resolve_cwd_path(out_js), compiled.js_code)

    IO.puts("Compiled #{path}")
    IO.puts("  Components: #{Enum.map_join(compiled.components, ", ", & &1.fqn)}")
    IO.puts("  Server functions: #{Enum.map_join(compiled.server_functions, ", ", & &1.fqn)}")
    IO.puts("  JS bytes: #{byte_size(compiled.js_code)}")
    0
  end

  defp dispatch("build", pos, flags) do
    target = resolve_target(List.first(pos))
    out_dir = resolve_cwd_path(Map.get(flags, "out", "dist"))
    root_comp = Map.get(flags, "root")

    if File.regular?(target) and SourceFile.source?(target) do
      title = Map.get(flags, "title", "Lyn App")
      File.mkdir_p!(out_dir)
      compiled = FileCompiler.compile_and_load!(File.read!(target), file: target)
      comp = root_comp || (List.last(compiled.components) && List.last(compiled.components).fqn)
      html = PageRenderer.render_document(comp, %{}, title: title, runtime_url: "./lyn.js")
      File.write!(Path.join(out_dir, "index.html"), html)
      File.write!(Path.join(out_dir, "lyn.js"), BrowserRuntime.script("lyn"))
      IO.puts("Built static output to #{out_dir}/index.html")
      0
    else
      res = rescue_message(fn -> Lyn.Build.make(load_project(target), out_dir, boot: Map.has_key?(flags, "boot")) end)
      IO.puts("Built #{res.files} file(s) to #{out_dir}. Start it there with ./start")
      if res.left_out != [], do: IO.puts("Left out: #{Enum.join(res.left_out, ", ")}")
      0
    end
  end

  defp dispatch("serve", pos, flags) do
    target = resolve_target(List.first(pos))
    host = Map.get(flags, "host", "127.0.0.1")
    hot? = not Map.has_key?(flags, "no-hot")
    split? = Map.has_key?(flags, "split")
    replicas = min(8, max(1, whole!(flags, "replicas", 1)))
    given = if flags["port"], do: port!(flags["port"])

    if not Lyn.Http.Request.valid_ip?(host) and host != "localhost" do
      existing = Env.raw("LYN_STUDIO_HOSTS") || ""
      Env.set("LYN_STUDIO_HOSTS", if(existing == "", do: host, else: "#{existing},#{host}"))
    end

    if svc = flags["service"] do
      Env.set("LYN_SERVICE", svc)
      Mesh.boot_from_env()
    end

    Split.stop_with_parent()
    ComponentRegistry.set_debug(true)
    ServerRegistry.configure(debug: true)
    Lyn.Dev.ErrorPage.log_to_terminal()

    in_production = fn ->
      cond do
        not Env.is_production?() -> :ok
        hot? -> throw({:cli_error, "lynx serve is for development, and this is production (LYN_ENV or APP_ENV): lynx start runs the app there"})
        Env.raw("APP_KEY") in [nil, ""] -> IO.puts(:stderr, "WARNING: APP_KEY isn't set, and in production tokens and signed links need it. Set it to what this writes: openssl rand -hex 32")
        true -> :ok
      end
    end

    {app, port} =
      if File.regular?(target) and SourceFile.source?(target) do
        proj = Project.from_file(target, root: flags["root"])
        port = given || 8080
        Project.boot(proj)
        in_production.()
        IO.puts("Serving single file #{target} at http://#{host}:#{port}")
        {App.new(proj) |> then(&if(hot?, do: App.hot(&1), else: &1)), port}
      else
        proj = load_project(target)
        port = given || proj.port || 8080
        Project.boot(proj)

        in_production.()
        if split?, do: start_services(proj, target, port, replicas)

        app = rescue_message(fn -> App.new(proj) |> Lyn.Production.middleware() end)
        {if(hot?, do: App.hot(app), else: app), port}
      end

    Activity.keep_in(app.project)

    case if(answered?(host, port), do: {:error, :eaddrinuse}, else: Server.start(app, host: host, port: port)) do
      {:ok, _srv} ->
        IO.puts("Lyn Elixir dev server listening on http://#{host}:#{port}")
        # (0.0.0.0 is every address of this computer, and the quick sign-in works at localhost)
        local = if host in ["0.0.0.0", "::"], do: "localhost", else: host
        if hot?, do: IO.puts("  Studio: http://#{local}:#{port}/_lyn/studio\n  Admin:  http://#{local}:#{port}/_lyn/admin")
        Process.sleep(:infinity)
        0

      {:error, :eaddrinuse} ->
        throw({:cli_error, "Port #{port} is in use. Choose another one with --port"})

      {:error, reason} ->
        throw({:cli_error, "Can't listen on #{host}:#{port}: #{:inet.format_error(reason)}"})
    end
  end

  defp dispatch("start", pos, flags) do
    proj = load_project(resolve_target(List.first(pos)))
    port = if flags["port"], do: port!(flags["port"])

    case rescue_message(fn -> Lyn.Production.start(proj, host: flags["host"], port: port) end) do
      {:ok, server, notes} ->
        Enum.each(notes, &IO.puts(:stderr, "Note: #{&1}"))
        IO.puts("Listening on http://#{server.host}:#{server.port}")
        Process.sleep(:infinity)
        0

      {:error, :eaddrinuse} ->
        throw({:cli_error, "The port is in use. Choose another one with --port"})

      {:error, reason} ->
        throw({:cli_error, "Can't listen there: #{:inet.format_error(reason)}"})
    end
  end

  defp dispatch("check", pos, flags) do
    target = resolve_target(List.first(pos))
    format = Map.get(flags, "format", "text")
    if format not in ~w(text json github), do: throw({:cli_error, "--format is text, github or json, not #{inspect(format)}"})

    res =
      if File.regular?(target) and SourceFile.source?(target) do
        target |> Project.from_file() |> Project.check(names: true)
      else
        target |> load_project() |> Project.check(names: true)
      end

    {stdout, stderr, code} = Reports.check(res, format)
    if stdout != "", do: IO.puts(stdout)
    if stderr != "", do: IO.puts(:stderr, stderr)
    code
  end

  defp dispatch("list", pos, flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.boot(proj)
    IO.puts(Reports.list(proj, Map.has_key?(flags, "json")))
    0
  end

  defp dispatch("cache", pos, _flags) do
    proj = load_project(resolve_target(List.first(pos)))
    res = rescue_message(fn -> Project.freeze(proj) end)
    IO.puts("Cached #{res.compiled}/#{res.total} file(s) in #{proj.cache_dir}")
    for e <- res.errors, do: IO.puts(:stderr, "#{e.file}:#{e.line}: #{e.message}")
    # (what is wrong in lyn.json was said when it was read)
    if res.errors == [] and proj.problems == [], do: 0, else: 1
  end

  defp dispatch("clear", pos, _flags) do
    proj = load_project(resolve_target(List.first(pos)))
    rescue_message(fn -> Project.clear(proj) end)
    others? = match?({:ok, %{type: :directory}}, File.lstat(proj.cache_dir))
    IO.puts("Cleared cache at #{proj.cache_dir}#{if others?, do: " (files that aren't Lyn's stay)"}")
    0
  end

  defp dispatch("make:component", [name | rest], flags) do
    proj = load_project(resolve_target(List.first(rest)))
    {folder, _namespace} = Project.components_target(proj)
    file = rescue_message(fn -> Scaffold.component(name, folder, island: Map.has_key?(flags, "island"), extension: proj.extension) end)
    IO.puts("Created #{Project.display(proj, file)}")
    0
  end

  defp dispatch("make:page", [name | rest], _flags) do
    proj = load_project(resolve_target(List.first(rest)))
    if proj.config_path != nil and proj.pages_dir == nil, do: throw({:cli_error, "\"pages\" is false in lyn.json: this app has no pages folder"})
    {folder, _namespace} = Project.pages_target(proj)
    file = rescue_message(fn -> Scaffold.page(name, folder, proj.extension) end)
    IO.puts("Created #{Project.display(proj, file)}")
    0
  end

  defp dispatch("make:model", [name | rest], flags) do
    proj = load_project(resolve_target(List.first(rest)))
    dir = Path.expand(Map.get(flags, "dir", "app/models"), proj.root)
    file = rescue_message(fn -> AppScaffold.create_model(name, dir) end)
    IO.puts("Created model #{Project.display(proj, file)}")

    if flags["migration"] || flags["m"] do
      mig = rescue_message(fn -> AppScaffold.create_migration("create_#{Lyn.Db.Model.pluralize_snake(name)}_table", proj.migrations_dir) end)
      IO.puts("Created migration #{Project.display(proj, mig)}")
    end

    0
  end

  defp dispatch("make:migration", [name | rest], flags) do
    proj = load_project(resolve_target(List.first(rest)))
    file = rescue_message(fn -> AppScaffold.create_migration(name, migrations_dir(proj, flags)) end)
    IO.puts("Created migration #{Project.display(proj, file)}")
    0
  end

  defp dispatch("make:crud", [model | rest], flags) do
    proj = load_project(resolve_target(List.first(rest)))
    Project.run_bootstrap(proj)

    if flags["public"] && flags["auth"], do: throw({:cli_error, "--public opens the page to everybody and --auth to people who are signed in: choose one"})
    options = [fields: flags["fields"], virtual: Map.has_key?(flags, "virtual"), auth: true, public: Map.has_key?(flags, "public"), force: Map.has_key?(flags, "force")]
    res = rescue_message(fn -> UiScaffold.generate_crud(model, proj, options) end)

    IO.puts("Generated CRUD page #{Project.display(proj, res["path"])} -> #{res["route"]} (#{res["mode"]})")
    if res["migration"], do: IO.puts("Created migration #{Project.display(proj, res["migration"])}: run `lynx migrate` to make the table #{res["table"]}")
    folder = if rest == [], do: "", else: " " <> Commands.quoted(hd(rest))

    IO.puts("""

    Next:
    #{if res["there"], do: "", else: "  #{Commands.program()} migrate#{folder}\n"}  #{Commands.program()} serve#{folder}
    Then open http://127.0.0.1:#{proj.port || 8080}#{res["route"]}
    #{way_in(proj, res)}\
    """)

    0
  end

  defp dispatch("ui:list", _pos, _flags) do
    Enum.each(UiKit.catalog(), fn item ->
      IO.puts("  #{String.pad_trailing(item["name"], 16)} v#{item["version"]}  #{item["description"]}")
    end)

    0
  end

  defp dispatch("ui:add", pos, %{"all" => _} = flags) when length(pos) < 2 do
    proj = load_project(resolve_target(List.first(pos)))
    {folder, _namespace} = Project.components_target(proj)

    for %{"name" => name} <- UiKit.catalog() do
      if UiKit.installed?(name, folder) and not Map.has_key?(flags, "force") do
        IO.puts("#{name} is there already (--force writes it again)")
      else
        path = rescue_message(fn -> UiKit.add(name, folder, overwrite: Map.has_key?(flags, "force"), project: proj) end)
        IO.puts("Installed #{name} -> #{Project.display(proj, path)}")
      end
    end

    0
  end

  defp dispatch("ui:add", [name | rest], flags) when not is_map_key(flags, "all") do
    proj = load_project(resolve_target(List.first(rest)))
    {folder, _namespace} = Project.components_target(proj)
    path = rescue_message(fn -> UiKit.add(name, folder, overwrite: Map.has_key?(flags, "force"), project: proj) end)
    IO.puts("Installed #{name} -> #{Project.display(proj, path)}")
    0
  end

  defp dispatch("ui:export", [file | _], flags) do
    path = resolve_cwd_path(file)
    out = resolve_cwd_path(Map.get(flags, "out", "dist/ui/#{SourceFile.name(path)}.lyn-ui.json"))
    bundle = UiKit.export(path, out, flags)
    IO.puts("Exported #{bundle["name"]} v#{bundle["version"]} -> #{out}")
    0
  end

  defp dispatch("ui:install", [bundle | rest], flags) do
    proj = load_project(resolve_target(List.first(rest)))
    {folder, _namespace} = Project.components_target(proj)
    dest = rescue_message(fn -> UiKit.install(resolve_cwd_path(bundle), folder, overwrite: Map.has_key?(flags, "force"), project: proj) end)
    IO.puts("Installed UI bundle -> #{Project.display(proj, dest)}")
    0
  end

  defp dispatch("migrate", pos, flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.run_bootstrap(proj)
    ran = rescue_message(fn -> proj |> migrations_dir(flags) |> Migrator.new() |> Migrator.migrate() end)
    IO.puts(if ran == [], do: "Nothing to migrate.", else: "Ran #{length(ran)} migration(s): #{Enum.join(ran, ", ")}")
    0
  end

  defp dispatch("migrate:rollback", pos, flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.run_bootstrap(proj)
    steps = whole!(flags, "steps", 1)
    rolled = rescue_message(fn -> proj |> migrations_dir(flags) |> Migrator.new() |> Migrator.rollback(steps) end)
    IO.puts(if rolled == [], do: "Nothing to roll back.", else: "Rolled back #{length(rolled)} migration(s): #{Enum.join(rolled, ", ")}")
    0
  end

  defp dispatch("migrate:status", pos, flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.run_bootstrap(proj)
    rows = rescue_message(fn -> proj |> migrations_dir(flags) |> Migrator.new() |> Migrator.status() end)

    if rows == [], do: IO.puts("No migrations")

    Enum.each(rows, fn row ->
      IO.puts("  #{String.pad_trailing(row["status"], 10)} batch=#{inspect(row["batch"])}  #{row["migration"]}")
    end)

    0
  end

  defp dispatch("queue:work", pos, flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.boot(proj)
    Activity.keep_in(proj)
    q = Map.get(flags, "queue", "default")
    sleep = whole!(flags, "sleep", 250)
    lease = whole!(flags, "lease", 60)
    max_jobs = if Map.has_key?(flags, "once"), do: 1, else: whole!(flags, "max-jobs", 0)
    stop_empty = Map.has_key?(flags, "stop-when-empty") or Map.has_key?(flags, "once")
    processed = Queue.work(q, sleep_ms: sleep, lease_seconds: lease, max_jobs: max_jobs, stop_when_empty: stop_empty)
    IO.puts("Processed #{processed} job(s).")
    0
  end

  defp dispatch("queue:status", pos, _flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.run_bootstrap(proj)
    s = Queue.stats()
    IO.puts("pending=#{s["pending"]} delayed=#{s["delayed"]} reserved=#{s["reserved"]} failed=#{s["failed"]}")
    0
  end

  defp dispatch("queue:failed", pos, _flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.run_bootstrap(proj)

    failed = Queue.failed(50)
    if failed == [], do: IO.puts("No failed jobs")

    Enum.each(failed, fn f ->
      IO.puts("  ##{f["id"]} [#{f["queue"]}] #{f["name"]} — #{f["error_message"]}")
    end)

    0
  end

  defp dispatch("queue:retry", [id_or_all | rest], _flags) do
    proj = load_project(resolve_target(List.first(rest)))
    Project.run_bootstrap(proj)

    if id_or_all == "all" do
      ids = Queue.retry_all()
      IO.puts("Retried #{length(ids)} failed job(s).")
    else
      case Queue.retry_failed(id_or_all) do
        nil -> throw({:cli_error, "There is no failed job #{id_or_all}"})
        new_id -> IO.puts("Retried failed job ##{id_or_all} -> new job ##{new_id}")
      end
    end

    0
  end

  defp dispatch("schedule:list", pos, _flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.run_bootstrap(proj)

    if Schedule.all() == [], do: IO.puts("No scheduled tasks")

    Enum.each(Schedule.all(), fn t ->
      next =
        case Schedule.problem(t) do
          nil -> with(%DateTime{} = at <- Lyn.Schedule.Task.next_run_date(t), do: DateTime.to_iso8601(at), else: (_ -> "never"))
          why -> "never (#{why})"
        end

      ov = if t.prevent_overlap, do: " [no-overlap]", else: ""
      IO.puts("  #{String.pad_trailing(t.expression, 16)} #{t.name}#{ov}  next=#{next}  #{t.description}")
    end)

    0
  end

  defp dispatch("schedule:run", pos, _flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.run_bootstrap(proj)
    Activity.keep_in(proj)
    results = Schedule.run_due()
    if results == [], do: IO.puts(if(Schedule.all() == [], do: "No scheduled tasks", else: "No task is due now"))

    Enum.each(results, fn r ->
      tag = case r["status"] do "ran" -> "[OK]"; "skipped_lock" -> "[SKIP]"; _ -> "[FAIL]" end
      IO.puts("  #{tag} #{r["name"]} (#{r["durationMs"]}ms) #{r["error"] || ""}")
    end)

    if Enum.any?(results, &(&1["status"] == "failed")), do: 1, else: 0
  end

  defp dispatch("schedule:work", pos, flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.run_bootstrap(proj)
    Activity.keep_in(proj)
    for task <- Schedule.all(), why = Schedule.problem(task), do: IO.puts(:stderr, "[lyn-schedule] #{task.name} never runs: #{why}")

    if Map.has_key?(flags, "once") do
      say_failures(Schedule.run_due())
      0
    else
      schedule_loop(nil)
    end
  end

  defp dispatch("split:plan", pos, flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.boot(proj)
    host = Map.get(flags, "host", "127.0.0.1")
    base_port = if flags["port"], do: port!(flags["port"]), else: proj.port || 8080
    replicas = min(16, max(1, whole!(flags, "replicas", 1)))
    svcs = Mesh.discover_services(proj)

    plan_map =
      for {name, ports} <- Split.plan(Map.keys(svcs), base_port, replicas), into: %{}, do: {name, Enum.map(ports, &"http://#{host}:#{&1}")}

    IO.puts("LYN_SPLIT_SERVICES=#{JSON.encode!(plan_map)}")
    0
  end

  defp dispatch("service:keygen", pos, _flags) do
    name = List.first(pos) || "gateway"
    kp = ServiceAuth.generate_keypair()
    IO.puts("LYN_SERVICE_SIGNING_KEY=#{kp.private_key}")
    IO.puts("LYN_SERVICE_PUBLIC_KEYS=#{name}:#{kp.public_key}")
    0
  end

  defp dispatch("lsp", _pos, _flags) do
    LspServer.run_stdio()
  end

  defp dispatch("hmr", _pos, _flags) do
    IO.puts("Lyn Elixir uses native BEAM SSE HMR push (no external lyn-hmr binary required).")
    0
  end

  # (their other clauses have a name)
  defp dispatch(command, _pos, _flags), do: throw({:cli_error, Commands.usage(command)})

  # Who may open a page of make:crud, and how to become one of them
  defp way_in(_proj, %{"ability" => nil}), do: "Everybody can open it. Careful: with --public everybody who reaches the app can read, change and delete these rows."

  defp way_in(proj, %{"ability" => ability, "table" => table} = res) do
    site = "http://127.0.0.1:#{proj.port || 8080}"
    routes = Project.route_table(proj)

    case Auth.login_page(routes) do
      nil ->
        "Visitors have to be signed in, and this app has no page /login: write one (docs/auth-and-middleware.md), or make the page\nfor everybody with --public --force."

      login ->
        login = if String.starts_with?(login, "/"), do: site <> login, else: login
        join? = Enum.any?(routes.pages, &(&1.path == "/register"))
        account = if join?, do: "make an account at #{site}/register", else: "sign in at #{login}"

        cond do
          ability == "" ->
            "People who are signed in can open it: #{account}#{if join?, do: ", or sign in at #{login}"}."

          Auth.gate?("admin") and res["there"] and Enum.any?(Lyn.Dev.Tables.columns(table), &(&1["name"] == "role")) ->
            "Admins can open it: #{account}, then make it an admin: in Studio's SQL runner (#{site}/_lyn/studio)\n" <>
              "allow writes and run   UPDATE #{table} SET role = 'admin' WHERE email = 'you@example.com'"

          Auth.gate?("admin") ->
            "Those who pass the app's gate admin can open it (Auth.define_gate, in the bootstrap file): #{account}."

          true ->
            "People with the permission admin can open it: #{account}, then say in the bootstrap file who is one:\n" <>
              ~s|Lyn.Auth.define_gate("admin", fn user -> user["email"] == "you@example.com" end)|
        end
    end
  end

  # macOS lets a server have 127.0.0.1 while another has the same port at 0.0.0.0, and then browsers reach the one or the other
  defp answered?(host, port) do
    with true <- port != 0 and host in ["127.0.0.1", "localhost"], {:ok, socket} <- :gen_tcp.connect({127, 0, 0, 1}, port, [], 300) do
      :gen_tcp.close(socket)
      true
    else
      _ -> false
    end
  end

  defp schedule_loop(last_min) do
    now = DateTime.utc_now()
    cur_min = {now.year, now.month, now.day, now.hour, now.minute}
    if cur_min != last_min, do: say_failures(Schedule.run_due(now))
    Process.sleep(1000)
    schedule_loop(cur_min)
  end

  defp say_failures(results) do
    for %{"status" => "failed"} = run <- results, do: IO.puts(:stderr, "[lyn-schedule] #{run["name"]} failed: #{run["error"]}")
    :ok
  end

  defp start_services(proj, target, port, replicas) do
    case Map.keys(Mesh.discover_services(proj)) do
      [] ->
        IO.puts("There are no services: no function has @service. Everything runs in this server")

      names ->
        IO.puts("Starting #{Enum.join(names, ", ")} (#{replicas} of each)")

        case Split.start(target, Split.plan(names, port, replicas)) do
          :ok -> :ok
          {:error, message} -> throw({:cli_error, message})
        end
    end
  end

  defp rescue_message(fun) do
    fun.()
  rescue
    e in [RuntimeError, ArgumentError, File.Error, Lyn.Compiler.CompileError] -> throw({:cli_error, Exception.message(e)})
  end

  # Of the option, or of lyn.json
  defp migrations_dir(proj, %{"dir" => dir}), do: Path.expand(dir, proj.root)
  defp migrations_dir(proj, _flags), do: proj.migrations_dir

  defp whole!(flags, name, default) do
    case Integer.parse(Map.get(flags, name, "#{default}")) do
      {n, ""} when n >= 0 -> n
      _ -> throw({:cli_error, "--#{name} is a whole number, not #{inspect(flags[name])}"})
    end
  end

  defp port!(text) do
    case Integer.parse(text) do
      {n, ""} when n in 0..65_535 -> n
      _ -> throw({:cli_error, "#{inspect(text)} isn't a port"})
    end
  end

  # What a command works on: the folder or file it names, or without one the current folder, or the first above it with a lyn.json
  defp resolve_target(nil) do
    here = caller_cwd()
    app? = &File.regular?(Path.join(&1, "lyn.json"))

    cond do
      app?.(here) or not Enum.any?(above(here), app?) and sources?(here) -> here
      found = Enum.find(above(here), app?) -> found
      true -> no_app(here, " or above")
    end
  end

  defp resolve_target(name) do
    path = resolve_cwd_path(name)

    cond do
      File.regular?(path) and (SourceFile.source?(path) or Path.basename(path) == "lyn.json") -> path
      SourceFile.source?(path) and not File.exists?(path) -> throw({:cli_error, "There is no file #{path}"})
      File.regular?(Path.join(path, "lyn.json")) or sources?(path) -> path
      true -> no_app(path, "")
    end
  end

  # (an app without lyn.json: a folder with source files in it. Not deeper, as the folder may be a whole disk)
  defp sources?(dir), do: File.dir?(dir) and Enum.any?(["", "*/", "*/*/"], &(Path.wildcard(Path.join(dir, &1 <> "*.{#{Enum.join(SourceFile.extensions(), ",")}}")) != []))

  defp above("/"), do: []
  defp above(dir), do: dir |> Stream.iterate(&Path.dirname/1) |> Stream.drop(1) |> Enum.take(length(Path.split(dir)) - 1)

  defp no_app(dir, where), do: throw({:cli_error, "There is no lyn.json in #{dir}#{where}: #{Commands.program()} new my-app makes an app"})

  defp resolve_cwd_path(path), do: Path.expand(path, caller_cwd())
  defp caller_cwd, do: System.get_env("LYN_CALLER_CWD") || File.cwd!()

  defp load_project(target) do
    rescue_message(fn -> if File.regular?(target), do: Project.from_config(target), else: Project.from_dir(target) end)
  end

  defp help_text do
    """
    Lyn Elixir (lynx v#{Lyn.version()}) — Full-stack Elixir + JSX (.lynx, .lex) framework

    Usage:
      lynx new <folder> [--minimal|--api|--saas] [--ext=lynx|lex]
                                 An app with accounts: sign-up, sign-in, a dashboard. Or one of --minimal (one page),
                                 --api (endpoints only), --saas (projects and settings too)
      lynx serve [folder|file]   Start the app for development, with hot reloading, Studio and Admin
                                 [--host=127.0.0.1] [--port=N] [--split] [--replicas=N] [--service=name] [--no-hot]
      lynx check [folder|file] [--format=text|github|json]
      lynx build [folder] [--out=dist] [--boot]  Make the folder to put on a server, with Erlang and Elixir in it
      lynx build <file.lynx> [--out=dist] [--root=App] [--title="Hello"]
      lynx start [folder] [--host=127.0.0.1] [--port=N]  Run in production, by lyn.json
      lynx clear [folder]        Delete the compiled files
      lynx migrate | migrate:rollback [--steps=1] | migrate:status
      lynx make:page <path>      about, blog/index, users/[id]
      lynx make:component <Folder/Component> [--island]
      lynx make:model <Name> [--migration]
      lynx make:migration <name>
      lynx make:crud <Model> [--fields=title:string,price:float] [--virtual] [--auth|--public] [--force]
                                 A page over a table, and the table's migration, for people who are signed in
                                 (--public: for everybody)
      lynx ui:list | ui:add <Name> | ui:add --all | ui:export <file.lynx> | ui:install <bundle.lyn-ui.json>
      lynx schedule:list | schedule:run | schedule:work [--once]
      lynx queue:work | queue:status | queue:failed | queue:retry <id|all>
      lynx list [folder] [--json]  Pages, endpoints, components and server functions
      lynx compile <file.lynx> [--out-ex=...] [--out-js=...]
      lynx cache [folder]        Compile everything
      lynx split:plan [--replicas=2] | service:keygen [name]
      lynx lsp | hmr | version | help

    Without a folder, a command works on the app you are in.
    """
  end
end
