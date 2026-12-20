defmodule Lyn.Cli.Application do
  @moduledoc """
  Full `lynx` CLI implementing all 30 Lyn commands:
  `new`, `compile`, `build`, `serve` (with `--split`, `--replicas`, `--service`, `--no-hot`),
  `check`, `list`, `cache`, `clear`, `make`, `make:model`, `make:crud`, `make:migration`,
  `ui:list`, `ui:add`, `ui:export`, `ui:install`, `migrate`, `migrate:rollback`, `migrate:status`,
  `queue:work`, `queue:status`, `queue:failed`, `queue:retry`, `schedule:list`, `schedule:run`,
  `schedule:work`, `split:plan`, `service:keygen`, `lsp`, `hmr`, and `help`.
  """

  alias Lyn.{Project, Queue, Schedule}
  alias Lyn.Cli.{AppScaffold, Reports, Scaffold, UiScaffold}
  alias Lyn.Compiler.FileCompiler
  alias Lyn.Config.Env
  alias Lyn.Db.Migrator
  alias Lyn.Dev.Hmr
  alias Lyn.Http.{App, Server}
  alias Lyn.Lsp.Server, as: LspServer
  alias Lyn.Runtime.{BrowserRuntime, ComponentRegistry, PageRenderer, ServerRegistry}
  alias Lyn.Service.{Mesh, ServiceAuth, Split}
  alias Lyn.Ui.UiKit

  @value_flags MapSet.new(~w(
    arch author description dir fields format host lease max-jobs name os
    out out-ex out-js port preset queue release replicas root service sleep
    steps tags title to version
  ))

  def main(argv) do
    code = run(argv)
    if code != 0, do: System.halt(code)
    code
  end

  def run(argv) when is_list(argv) do
    {cmd, pos, flags} = parse_argv(argv)
    dispatch(cmd, pos, flags)
  catch
    {:cli_error, message} ->
      IO.puts(:stderr, message)
      1
  end

  def parse_argv([]), do: {"help", [], %{}}

  def parse_argv([cmd | rest]) do
    {pos, flags} = parse_args(rest, [], %{})
    {cmd, Enum.reverse(pos), flags}
  end

  defp parse_args([], pos, flags), do: {pos, flags}

  defp parse_args(["--" <> raw | rest], pos, flags) do
    case String.split(raw, "=", parts: 2) do
      [k, v] ->
        parse_args(rest, pos, Map.put(flags, k, v))

      [k] ->
        if MapSet.member?(@value_flags, k) and rest != [] and not String.starts_with?(hd(rest), "--") do
          [v | tail] = rest
          parse_args(tail, pos, Map.put(flags, k, v))
        else
          parse_args(rest, pos, Map.put(flags, k, "1"))
        end
    end
  end

  defp parse_args(["-h" | rest], pos, flags), do: parse_args(rest, pos, Map.put(flags, "help", "1"))
  defp parse_args([arg | rest], pos, flags), do: parse_args(rest, [arg | pos], flags)

  defp dispatch(cmd, _pos, _flags) when cmd in ["help", "--help", "-h"] do
    IO.puts(help_text())
    0
  end

  defp dispatch("new", [dir | _], flags) do
    preset =
      cond do
        flags["minimal"] -> "minimal"
        flags["api"] -> "api"
        flags["saas"] -> "saas"
        true -> Map.get(flags, "preset", "default")
      end

    files = AppScaffold.create_app(resolve_cwd_path(dir), preset)
    IO.puts("Created Lyn Elixir (#{preset}) app in #{dir} (#{length(files)} files).")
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
    title = Map.get(flags, "title", "Lyn App")

    if File.regular?(target) and String.ends_with?(target, ".lynx") do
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
    port = String.to_integer(Map.get(flags, "port", "8080"))

    if not Lyn.Http.Request.valid_ip?(host) and host != "localhost" do
      existing = Env.raw("LYN_STUDIO_HOSTS") || ""
      Env.set("LYN_STUDIO_HOSTS", if(existing == "", do: host, else: "#{existing},#{host}"))
    end

    if svc = flags["service"] do
      Env.set("LYN_SERVICE", svc)
      Mesh.boot_from_env()
    end

    Split.stop_with_parent()
    ComponentRegistry.set_debug(not Map.has_key?(flags, "no-hot"))
    ServerRegistry.configure(debug: true)

    single? = File.regular?(target) and String.ends_with?(target, ".lynx")
    proj = if single?, do: Project.from_file(target, root: flags["root"]), else: load_project(target)

    # The port first: a second server must not say that it runs, nor start the app's services
    case Server.listen(host, port) do
      {:ok, socket} ->
        serve(proj, target, socket, host, port, flags)

      {:error, :eaddrinuse} ->
        if Map.has_key?(flags, "reuse") and Hmr.serves?(proj, host, port) do
          IO.puts("Lyn Elixir dev server already running at http://#{host}:#{port}")
          0
        else
          throw({:cli_error, "Port #{port} is in use by another server. Stop it, or choose another port with --port"})
        end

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

    res =
      if File.regular?(target) and String.ends_with?(target, ".lynx") do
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
    res = Project.freeze(proj)
    IO.puts("Cached #{res.compiled}/#{res.total} file(s) in #{proj.cache_dir}")
    if res.errors == [], do: 0, else: 1
  end

  defp dispatch("clear", pos, _flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.clear(proj)
    IO.puts("Cleared cache at #{proj.cache_dir}")
    0
  end

  defp dispatch("make", [name | rest], flags) do
    proj = load_project(resolve_target(List.first(rest)))
    {src_rel, _} = proj.sources |> Enum.at(0) || {"ui", "App.Ui"}
    file = Scaffold.component(name, Path.join(proj.root, src_rel), island: Map.has_key?(flags, "island"))
    IO.puts("Created #{file}")
    0
  end

  defp dispatch("make:model", [name | rest], flags) do
    proj = load_project(resolve_target(List.first(rest)))
    dir = Path.expand(Map.get(flags, "dir", "app/models"), proj.root)
    file = AppScaffold.create_model(name, dir)
    IO.puts("Created model #{file}")

    if flags["migration"] || flags["m"] do
      mig = AppScaffold.create_migration("create_#{Lyn.Db.Model.pluralize_snake(name)}_table", Path.join(proj.root, "database/migrations"))
      IO.puts("Created migration #{mig}")
    end

    0
  end

  defp dispatch("make:migration", [name | rest], flags) do
    proj = load_project(resolve_target(List.first(rest)))
    dir = Path.expand(Map.get(flags, "dir", "database/migrations"), proj.root)
    file = AppScaffold.create_migration(name, dir)
    IO.puts("Created migration #{file}")
    0
  end

  defp dispatch("make:crud", [model | rest], flags) do
    proj = load_project(resolve_target(List.first(rest)))
    Project.run_bootstrap(proj)

    res =
      UiScaffold.generate_crud(model, proj,
        fields: flags["fields"],
        virtual: Map.has_key?(flags, "virtual"),
        auth: Map.has_key?(flags, "auth"),
        force: Map.has_key?(flags, "force")
      )

    IO.puts("Generated CRUD page #{res["path"]} -> #{res["route"]} (#{res["mode"]})")
    0
  end

  defp dispatch("ui:list", _pos, _flags) do
    Enum.each(UiKit.catalog(), fn item ->
      IO.puts("  #{String.pad_trailing(item["name"], 16)} v#{item["version"]}  #{item["description"]}")
    end)

    0
  end

  defp dispatch("ui:add", [name | rest], flags) do
    proj = load_project(resolve_target(List.first(rest)))
    {src_rel, _} = proj.sources |> Enum.at(0) || {"ui", "App.Ui"}
    path = UiKit.add(name, Path.join([proj.root, src_rel, "components"]), overwrite: Map.has_key?(flags, "force"))
    IO.puts("Installed #{name} -> #{path}")
    0
  end

  defp dispatch("ui:export", [file | _], flags) do
    path = resolve_cwd_path(file)
    out = resolve_cwd_path(Map.get(flags, "out", "dist/ui/#{Path.basename(path, ".lynx")}.lyn-ui.json"))
    bundle = UiKit.export(path, out, flags)
    IO.puts("Exported #{bundle["name"]} v#{bundle["version"]} -> #{out}")
    0
  end

  defp dispatch("ui:install", [bundle | rest], flags) do
    proj = load_project(resolve_target(List.first(rest)))
    {src_rel, _} = proj.sources |> Enum.at(0) || {"ui", "App.Ui"}
    dest = UiKit.install(resolve_cwd_path(bundle), Path.join([proj.root, src_rel, "components"]), overwrite: Map.has_key?(flags, "force"))
    IO.puts("Installed UI bundle -> #{dest}")
    0
  end

  defp dispatch("migrate", pos, flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.run_bootstrap(proj)
    dir = Path.expand(Map.get(flags, "dir", "database/migrations"), proj.root)
    ran = Migrator.new(dir) |> Migrator.migrate()
    IO.puts("Ran #{length(ran)} migration(s): #{Enum.join(ran, ", ")}")
    0
  end

  defp dispatch("migrate:rollback", pos, flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.run_bootstrap(proj)
    dir = Path.expand(Map.get(flags, "dir", "database/migrations"), proj.root)
    steps = String.to_integer(Map.get(flags, "steps", "1"))
    rolled = Migrator.new(dir) |> Migrator.rollback(steps)
    IO.puts("Rolled back #{length(rolled)} migration(s): #{Enum.join(rolled, ", ")}")
    0
  end

  defp dispatch("migrate:status", pos, flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.run_bootstrap(proj)
    dir = Path.expand(Map.get(flags, "dir", "database/migrations"), proj.root)

    Migrator.new(dir)
    |> Migrator.status()
    |> Enum.each(fn row ->
      IO.puts("  #{String.pad_trailing(row["status"], 10)} batch=#{inspect(row["batch"])}  #{row["migration"]}")
    end)

    0
  end

  defp dispatch("queue:work", pos, flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.boot(proj)
    q = Map.get(flags, "queue", "default")
    sleep = String.to_integer(Map.get(flags, "sleep", "250"))
    lease = String.to_integer(Map.get(flags, "lease", "60"))
    max_jobs = if Map.has_key?(flags, "once"), do: 1, else: String.to_integer(Map.get(flags, "max-jobs", "0"))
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

    Enum.each(Queue.failed(50), fn f ->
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
      new_id = Queue.retry(String.to_integer(id_or_all))
      IO.puts("Retried failed job ##{id_or_all} -> new job ##{new_id}")
    end

    0
  end

  defp dispatch("schedule:list", pos, _flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.run_bootstrap(proj)

    Enum.each(Schedule.all(), fn t ->
      next = Lyn.Schedule.Task.next_run_date(t) |> DateTime.to_iso8601()
      ov = if t.prevent_overlap, do: " [no-overlap]", else: ""
      IO.puts("  #{String.pad_trailing(t.expression, 16)} #{t.name}#{ov}  next=#{next}  #{t.description}")
    end)

    0
  end

  defp dispatch("schedule:run", pos, _flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.run_bootstrap(proj)
    results = Schedule.run_due()

    Enum.each(results, fn r ->
      tag = case r["status"] do "ran" -> "[OK]"; "skipped_lock" -> "[SKIP]"; _ -> "[FAIL]" end
      IO.puts("  #{tag} #{r["name"]} (#{r["durationMs"]}ms) #{r["error"] || ""}")
    end)

    if Enum.any?(results, &(&1["status"] == "failed")), do: 1, else: 0
  end

  defp dispatch("schedule:work", pos, flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.run_bootstrap(proj)

    if Map.has_key?(flags, "once") do
      _ = Schedule.run_due()
      0
    else
      schedule_loop(nil)
    end
  end

  defp dispatch("split:plan", pos, flags) do
    proj = load_project(resolve_target(List.first(pos)))
    Project.boot(proj)
    host = Map.get(flags, "host", "127.0.0.1")
    base_port = String.to_integer(Map.get(flags, "port", "8080"))
    replicas = min(16, max(1, String.to_integer(Map.get(flags, "replicas", "1"))))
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

  defp dispatch(unknown, _pos, _flags) do
    IO.puts(:stderr, "Unknown command: #{unknown}\nRun `lynx help` for usage.")
    1
  end

  defp schedule_loop(last_min) do
    now = DateTime.utc_now()
    cur_min = {now.year, now.month, now.day, now.hour, now.minute}
    if cur_min != last_min, do: _ = Schedule.run_due(now)
    Process.sleep(1000)
    schedule_loop(cur_min)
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
    e in [RuntimeError, ArgumentError] -> throw({:cli_error, Exception.message(e)})
  end

  defp port!(text) do
    case Integer.parse(text) do
      {n, ""} when n in 0..65_535 -> n
      _ -> throw({:cli_error, "#{inspect(text)} isn't a port"})
    end
  end

  defp serve(proj, target, socket, host, port, flags) do
    hot? = not Map.has_key?(flags, "no-hot")
    replicas = min(8, max(1, String.to_integer(Map.get(flags, "replicas", "1"))))

    app =
      if proj.single_file do
        Project.boot(proj)
        IO.puts("Serving single file #{proj.single_file} at http://#{host}:#{port}")
        App.new(proj) |> then(&if(hot?, do: App.hot(&1), else: &1))
      else
        Project.boot(proj)

        if Map.has_key?(flags, "split"), do: start_services(proj, target, port, replicas)

        app = rescue_message(fn -> App.new(proj) |> Lyn.Production.middleware() end)
        if hot?, do: App.hot(app), else: app
      end

    {:ok, _srv} = Server.start(app, host: host, socket: socket)
    IO.puts("Lyn Elixir dev server listening on http://#{host}:#{port}")
    if hot?, do: IO.puts("  Studio: http://#{host}:#{port}/_lyn/studio\n  Admin:  http://#{host}:#{port}/_lyn/admin")
    Process.sleep(:infinity)
    0
  end

  defp resolve_target(nil), do: caller_cwd()
  defp resolve_target(path), do: resolve_cwd_path(path)

  defp resolve_cwd_path(path), do: Path.expand(path, caller_cwd())
  defp caller_cwd, do: System.get_env("LYN_CALLER_CWD") || File.cwd!()

  defp load_project(target) do
    cond do
      File.regular?(target) and Path.basename(target) == "lyn.json" -> Project.from_config(target)
      File.dir?(target) -> Project.from_dir(target)
      true -> throw({:cli_error, "There is no #{target}"})
    end
  end

  defp help_text do
    """
    Lyn Elixir (lynx v0.2.0) — Full-stack Elixir + JSX (.lynx) framework

    Usage:
      lynx new <dir> [--minimal|--api|--saas]    Scaffold a new Lyn Elixir project
      lynx serve [target] [--host=127.0.0.1] [--port=8080] [--reuse] [--split] [--replicas=N] [--service=name] [--no-hot]
      lynx check [target] [--format=text|github|json]
      lynx list [target] [--json]
      lynx compile <file.lynx> [--out-ex=...] [--out-js=...]
      lynx build [target] [--out=dist] [--boot]  Make the folder to put on a server, with Erlang and Elixir in it
      lynx build <file.lynx> [--out=dist] [--root=App] [--title="Lyn App"]
      lynx start [target] [--host=127.0.0.1] [--port=8080]  Run in production, by lyn.json
      lynx cache [target] / lynx clear [target]
      lynx make <Folder/Component> [--island]
      lynx make:model <Name> [--migration]
      lynx make:migration <name>
      lynx make:crud <Model> [--fields=...] [--virtual] [--auth] [--force]
      lynx ui:list | ui:add <Name> | ui:export <file.lynx> | ui:install <bundle.lyn-ui.json>
      lynx migrate | migrate:rollback [--steps=1] | migrate:status
      lynx queue:work | queue:status | queue:failed | queue:retry <id|all>
      lynx schedule:list | schedule:run | schedule:work
      lynx split:plan [--replicas=2] | service:keygen [name]
      lynx lsp | hmr | help
    """
  end
end
