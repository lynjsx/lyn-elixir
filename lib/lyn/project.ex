defmodule Lyn.Project do
  @moduledoc """
  A project: its folder, and what its `lyn.json` says (see `Lyn.Project.Config`). Discovering its source files (`Lyn.Compiler.SourceFile`), running incremental compilation + BEAM loading, `check/1`,
  `refresh/1`, `freeze/1`, `clear/1`, and mapping compiled files back to `.lynx` sources.
  """

  alias Lyn.Compiler.{CompileError, FileCompiler, SourceFile}
  alias Lyn.Config.Env
  alias Lyn.Db
  alias Lyn.Project.{CacheFolder, Config}
  alias Lyn.Routing.RouteTable
  alias Lyn.Runtime.{ComponentRegistry, ServerRegistry}
  alias Lyn.State

  defstruct root: nil,
            config_path: nil,
            name: nil,
            sources: %{},
            first_source: nil,
            cache_dir: nil,
            cache_as_written: ".lyn-cache",
            pages_dir: nil,
            components_dir: nil,
            extension: "lynx",
            public_dir: nil,
            navigation: "spa",
            bootstrap: nil,
            database: nil,
            migrations_dir: nil,
            port: nil,
            server: %{},
            middleware: [],
            admin: nil,
            problems: [],
            booted_bootstrap: false,
            single_file: nil,
            single_root: nil

  def from_config(lyn_json_path) when is_binary(lyn_json_path) do
    path = Path.expand(lyn_json_path)
    config = Config.read!(path)
    Config.tell(path, config)

    %__MODULE__{
      root: Path.dirname(path),
      config_path: path,
      name: config.name,
      sources: config.sources,
      first_source: config.first_source,
      cache_dir: config.cache,
      cache_as_written: config.cache_as_written,
      pages_dir: config.pages,
      components_dir: config.components,
      extension: config.extension,
      public_dir: config.public,
      navigation: config.navigation,
      bootstrap: config.bootstrap,
      database: config.database,
      migrations_dir: config.migrations,
      port: config.port,
      server: config.server,
      middleware: config.middleware,
      admin: config.admin,
      problems: config.problems
    }
  end

  def from_dir(dir) when is_binary(dir) do
    abs = Path.expand(dir)
    cfg = Path.join(abs, "lyn.json")

    if File.regular?(cfg) do
      from_config(cfg)
    else
      %__MODULE__{
        root: abs,
        config_path: nil,
        sources: %{"." => "App.Ui"},
        first_source: ".",
        cache_dir: Path.join(abs, ".lyn-cache"),
        pages_dir: if(File.dir?(Path.join(abs, "pages")), do: Path.join(abs, "pages"), else: nil),
        components_dir: Config.folder(abs, "components"),
        public_dir: if(File.dir?(Path.join(abs, "public")), do: Path.join(abs, "public")),
        migrations_dir: Path.join(abs, "database/migrations")
      }
    end
  end

  def from_file(lynx_path, opts \\ []) when is_binary(lynx_path) do
    abs = Path.expand(lynx_path)
    dir = Path.dirname(abs)

    %__MODULE__{
      root: dir,
      config_path: nil,
      sources: %{"." => "App"},
      first_source: ".",
      cache_dir: Path.join(dir, ".lyn-cache"),
      components_dir: Path.join(dir, "components"),
      public_dir: if(File.dir?(Path.join(dir, "public")), do: Path.join(dir, "public")),
      migrations_dir: Path.join(dir, "database/migrations"),
      single_file: abs,
      single_root: Keyword.get(opts, :root)
    }
  end

  @doc """
  Whether the app is started to answer requests: by `lynx serve`, `lynx start`, a test or a server of your own, and not by another
  command. The bootstrap file asks before it migrates, so that `lynx migrate:rollback` isn't undone by the next command.
  """
  def serving?, do: State.get_global(:project, :serving, true)

  @doc false
  def serving(yes?, fun) do
    State.put_global(:project, :serving, yes?)
    fun.()
  after
    State.put_global(:project, :serving, true)
  end

  @doc "The app's name for people: of lyn.json, else `APP_NAME`, else its folder's (`my-shop` is My Shop)."
  def title(%__MODULE__{} = proj) do
    case proj.name || Env.raw("APP_NAME") do
      name when is_binary(name) and name != "" -> name
      _ -> title_of(proj.root)
    end
  end

  @doc "A name made of a folder's: `my-shop` is My Shop."
  def title_of(dir) do
    words = dir |> Path.basename() |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
    with "" <- Enum.map_join(words, " ", &(String.upcase(String.first(&1)) <> String.slice(&1, 1..-1//1))), do: "Lyn App"
  end

  def run_bootstrap(%__MODULE__{} = proj) do
    # Relative paths in the app's settings are meant from its folder, wherever the command was started
    State.put_global(:project, :root, proj.root)
    proj = eval_bootstrap(proj)
    # The file that lyn.json names, when the bootstrap connects no database. It is opened with the first query
    if proj.database != nil and not Db.has_connection?(), do: Db.register("sqlite:" <> proj.database, wal: true)
    proj
  end

  @doc "Where generators and Studio put a component, and the namespace it gets there: `{folder, namespace}`."
  def components_target(%__MODULE__{} = proj), do: target(proj, proj.components_dir, "components")

  @doc "Where generators put a page, and the namespace it gets there: `{folder, namespace}`."
  def pages_target(%__MODULE__{} = proj), do: target(proj, proj.pages_dir, "pages")

  defp target(proj, dir, name) do
    dir = dir || Path.expand(Path.join(proj.first_source || "ui", name), proj.root)
    {dir, namespace_for_file(proj, Path.join(dir, "x." <> proj.extension))}
  end

  @doc "A path as Studio and the command line show it: from the project's folder, when it is in there."
  def display(%__MODULE__{root: root}, path), do: Path.relative_to(path, root)

  @doc "Whether a file is in the project's folder, also when its links are followed."
  def inside?(%__MODULE__{root: root}, path), do: Lyn.Project.RealPath.inside?(path, root)

  @doc "The path as the app means it: from the folder of the project that was started last, or from the current one."
  def expand_path(path) when is_binary(path), do: Path.expand(path, State.get_global(:project, :root) || File.cwd!())

  defp eval_bootstrap(%__MODULE__{bootstrap: nil} = proj), do: proj

  defp eval_bootstrap(%__MODULE__{bootstrap: boot} = proj) do
    key = {:bootstrapped, boot}

    if not State.get_global(:project, key, false) do
      Code.eval_file(boot)
      State.put_global(:project, key, true)
    end

    %{proj | booted_bootstrap: true}
  end

  def source_files(%__MODULE__{single_file: sf}) when is_binary(sf) do
    if File.regular?(sf), do: [sf], else: []
  end

  def source_files(%__MODULE__{root: root, sources: sources}) do
    sources
    |> Map.keys()
    |> Enum.flat_map(fn rel ->
      dir = Path.expand(rel, root)

      if File.dir?(dir) do
        dir |> SourceFile.pattern(deep: true) |> Path.wildcard()
      else
        []
      end
    end)
    |> Enum.uniq()
    |> Enum.sort_by(&compile_order_key/1)
  end

  defp compile_order_key(file) do
    low = String.downcase(file)

    tier =
      cond do
        String.contains?(low, "/lib/") -> 1
        String.contains?(low, "/data/") -> 2
        String.contains?(low, "/actions/") -> 3
        String.contains?(low, "/api/") -> 4
        String.contains?(low, "/design/") -> 5
        String.contains?(low, "/components/") -> 6
        String.contains?(low, "/pages/") -> 8
        true -> 7
      end

    {tier, if(String.ends_with?(SourceFile.without_extension(low), ["team", "catalog"]), do: 0, else: 1), file}
  end

  def namespace_for_file(%__MODULE__{root: root, sources: sources}, file) do
    abs = Path.expand(file)

    Enum.find_value(sources, "App.Ui", fn {rel, base_ns} ->
      dir = Path.expand(rel, root)

      if String.starts_with?(abs, dir <> "/") do
        sub_dir = Path.dirname(Path.relative_to(abs, dir))

        if sub_dir in [".", ""] do
          base_ns
        else
          segs =
            sub_dir
            |> String.split("/")
            |> Enum.map(&Macro.camelize/1)
            |> Enum.join(".")

          "#{base_ns}.#{segs}"
        end
      end
    end)
  end

  @doc "Compiles & loads all `.lynx` files (incremental mtime+size check). Returns `%{compiled, total, errors, route_table}`."
  def boot(%__MODULE__{} = proj) do
    run_bootstrap(proj)
    compile_project(proj, force: false)
  end

  @doc """
  Before a request is answered: everything is compiled and loaded. In production the source files are read once, when the app
  starts or with the first request, and a change in them counts from the next start. While developing, and as long as a file
  has a mistake in it, they are looked at each time, as `boot/1` does.
  """
  def ready(%__MODULE__{} = proj) do
    if read_once?(proj), do: run_bootstrap(proj), else: boot(proj)
    :ok
  end

  @doc "Whether the source files were read, and won't be again (see `ready/1`)."
  def read_once?(%__MODULE__{root: root}), do: Env.is_production?() and State.get_global(:project_ready, root, false)

  def refresh(%__MODULE__{} = proj) do
    compile_project(proj, force: false)
  end

  def freeze(%__MODULE__{} = proj) do
    res = compile_project(proj, force: true)
    File.mkdir_p!(proj.cache_dir)
    File.write!(Path.join(proj.cache_dir, "frozen"), "1")
    res
  end

  @doc """
  What `lynx clear` does. Raises a RuntimeError, with nothing deleted, when the cache folder holds something of the app; also
  when something in it can't be deleted.
  """
  def clear(%__MODULE__{} = proj) do
    :ok = CacheFolder.clear(proj)
    State.clear_global(:project_compiled)
    State.clear_global(:project_ready)
    :ok
  end

  @doc """
  Looks for mistakes in every file: in its markup and syntax, and with `names: true` also for variables, functions and
  modules that don't exist. That runs the Elixir compiler, and with it the macros of the app.
  """
  def check(%__MODULE__{} = proj, opts \\ []) do
    files = source_files(proj)

    {units, problems} =
      files |> Enum.map(&check_file(proj, &1)) |> Enum.split_with(&is_struct/1)

    problems = List.flatten(problems) ++ RouteTable.twice(proj, units)
    names = if problems == [] and Keyword.get(opts, :names, false), do: check_names(proj, units), else: []
    %{files: length(files), checked: files, problems: config_problems(proj) ++ problems ++ names}
  end

  @doc "What is wrong in lyn.json, as problems of that file."
  def config_problems(%__MODULE__{} = proj) do
    for %{line: line, message: message} <- proj.problems, do: %{file: proj.config_path, line: line, column: 1, message: message}
  end

  defp check_names(proj, units) do
    elsewhere = modules_elsewhere(proj)

    # (what a file uses of one further down is only there the second time)
    for(unit <- units, FileCompiler.diagnose(unit) != [], do: unit)
    |> Enum.flat_map(fn unit ->
      for %{line: line, message: message} <- FileCompiler.diagnose(unit),
          # Modules in the app's own .ex files are loaded by its bootstrap file, which `check` doesn't run
          not about_module_elsewhere?(message, elsewhere),
          do: %{file: unit.file, line: line, column: 1, message: message |> String.split("\n\n") |> hd() |> String.trim()}
    end)
  end

  @doc """
  Whether the Elixir compiler's `message` is about a module of the app's own `.ex` files (`elsewhere`, from
  `modules_elsewhere/1`) that isn't loaded: their bootstrap file loads them, which `check` and the language server don't run.
  """
  def about_module_elsewhere?(message, elsewhere) do
    Enum.any?(mentioned(message), &(not Code.ensure_loaded?(Module.concat([&1])) and (elsewhere == :any or &1 in elsewhere)))
  end

  @doc "Whether the compiler's `message` only says that a command such as `lynx cache` doesn't run the bootstrap file, which loads the module."
  def loaded_later?(proj, message) do
    not serving?() and with(elsewhere when elsewhere != :any <- modules_elsewhere(proj), do: about_module_elsewhere?(message, elsewhere), else: (_ -> false))
  end

  defp mentioned(message) do
    ~r/(?:\A|\bmodule |\bstruct )([A-Z]\w*(?:\.[A-Z]\w*)*)/
    |> Regex.scan(message, capture: :all_but_first)
    |> List.flatten()
    |> Enum.map(&String.replace_prefix(&1, "Elixir.", ""))
  end

  @doc "The modules of the app's own `.ex` files, or `:any` in a Mix project (it has more modules than those in its folder)."
  def modules_elsewhere(proj) do
    if Enum.any?([proj.root, Path.dirname(proj.root)], &File.regular?(Path.join(&1, "mix.exs"))) do
      :any
    else
      for file <- Path.wildcard(Path.join(proj.root, "**/*.{ex,exs}")),
          [name] <- Regex.scan(~r/^\s*defmodule\s+([\w.]+)/m, File.read!(file), capture: :all_but_first),
          into: MapSet.new(),
          do: name
    end
  end

  defp check_file(proj, file) do
    FileCompiler.compile_source(File.read!(file), file: file, namespace: namespace_for_file(proj, file))
  rescue
    e in CompileError -> [%{file: e.file, line: e.line, column: e.column, message: e.message}]
    e -> [%{file: file, line: 1, column: 1, message: Exception.message(e)}]
  end

  def compile_project(%__MODULE__{} = proj, opts \\ []) do
    force = Keyword.get(opts, :force, false)
    files = source_files(proj)
    compiled_dir = Path.join(proj.cache_dir, "compiled")

    prev_cache = State.get_global(:project_compiled, proj.root, %{})

    # What `lynx build` made, if this runs from such a folder: only looked at when there is something to compile
    ready = if force or Enum.all?(files, &is_map_key(prev_cache, &1)), do: %{}, else: Lyn.Build.compiled(proj)

    signatures = Map.new(files, fn file -> {file, file |> File.stat!() |> then(&{&1.mtime, &1.size})} end)

    {new_cache, compiled_count, errors, all_units} =
      Enum.reduce(files, {%{}, 0, [], []}, fn file, {cache, count, errors, units} ->
        sig = Map.fetch!(signatures, file)
        cached = Map.get(prev_cache, file)

        entry =
          cond do
            cached == nil and is_map_key(ready, file) and ready[file].digest == Lyn.Build.digest(File.read!(file)) -> load_entry(ready[file], sig)
            force or cached == nil or cached.sig != sig -> compile_entry(proj, compiled_dir, file, sig, signatures, cached)
            not Map.has_key?(cached, :error) -> register_again(cached)
            # What a file lacks may have come with a change in another one; otherwise it is still the same mistake
            cached.others != signatures -> compile_entry(proj, compiled_dir, file, sig, signatures, cached)
            true -> cached
          end

        compiled = if entry != cached and not Map.has_key?(entry, :error), do: 1, else: 0
        {Map.put(cache, file, entry), count + compiled, errors ++ List.wrap(entry[:error]), units ++ List.wrap(entry.unit)}
      end)

    # Files that were there the last time: what they had isn't there any more either
    kept = MapSet.new(all_units, & &1.module_name)
    for {file, %{unit: %{} = unit}} <- prev_cache, file not in files, do: forget_file(unit, unit.module_name in kept)

    errors = errors ++ for(%{file: file, line: line, message: message} <- RouteTable.twice(proj, all_units), do: %CompileError{message: message, file: file, line: line, column: 1})
    State.put_global(:project_compiled, proj.root, new_cache)
    State.put_global(:project_errors, proj.root, errors)

    route_table = RouteTable.build(proj, all_units)
    State.put_global(:project_routes, proj.root, route_table)
    State.delete_global(:project_permissions, proj.root)
    State.put_global(:project_ready, proj.root, errors == [])

    %{
      compiled: compiled_count,
      total: length(files),
      errors: errors,
      route_table: route_table,
      units: all_units
    }
  end

  defp load_entry(entry, sig) do
    for {module, code} <- entry.modules, do: {:module, _} = :code.load_binary(module, ~c"lynx build", code)
    for {module, _} <- entry.modules, function_exported?(module, :__lyn_register__, 0), do: module.__lyn_register__()
    %{sig: sig, unit: entry.unit, compiled_path: ""}
  end

  # Symbols may be gone after a registry was reset
  defp register_again(entry) do
    mod = Module.concat([entry.unit.module_name])
    if Code.ensure_loaded?(mod) and function_exported?(mod, :__lyn_register__, 0), do: mod.__lyn_register__()
    entry
  end

  defp compile_entry(proj, compiled_dir, file, sig, signatures, cached) do
    old = cached && cached.unit

    try do
      unit = FileCompiler.compile_source(File.read!(file), file: file, namespace: namespace_for_file(proj, file))
      path = write_compiled_ex(compiled_dir, proj.root, file, unit.elixir_code)
      load!(proj, unit)
      if old, do: forget_names(old, unit)
      %{sig: sig, unit: unit, compiled_path: path}
    rescue
      e ->
        # The Elixir compiler throws the old version away before it finds the mistake in the new one
        if old && not Code.ensure_loaded?(Module.concat([old.module_name])), do: FileCompiler.load_compiled!(old)
        %{sig: sig, others: signatures, unit: old, error: compile_error(e, file), compiled_path: (cached && cached.compiled_path) || ""}
    end
  end

  # Loads a compiled file, and says what the Elixir compiler has against it, which it only logs otherwise
  defp load!(proj, unit) do
    {result, diagnostics} =
      Code.with_diagnostics([log: true], fn ->
        try do
          {:ok, FileCompiler.load_compiled!(unit, &loaded_later?(proj, &1))}
        rescue
          e -> {:error, e}
        end
      end)

    with {:error, e} <- result do
      case Enum.find(diagnostics, &(&1.severity == :error)) do
        %{message: message} -> raise CompileError, message: message, file: unit.file, line: 1, column: 1
        nil -> raise e
      end
    end
  end

  defp compile_error(%CompileError{} = e, _file), do: e
  defp compile_error(e, file), do: %CompileError{message: Exception.message(e), file: file, line: 1, column: 1}

  defp forget_names(old, new) do
    for c <- old.components, not Enum.any?(new.components, &(&1.fqn == c.fqn)), do: ComponentRegistry.unregister(c.fqn, old.file)
    for f <- old.server_functions, not Enum.any?(new.server_functions, &(&1.fqn == f.fqn)), do: ServerRegistry.unregister(f.fqn, old.file)
    :ok
  end

  # A renamed file may have the same module still, which is loaded from the new one by now
  defp forget_file(unit, renamed?) do
    forget_names(unit, %{components: [], server_functions: []})
    module = Module.concat([unit.module_name])

    if not renamed? do
      :code.purge(module)
      :code.delete(module)
    end

    :ok
  end

  @doc "The component graph Lyn Studio draws: components, their props, what renders what, pages, layouts and contexts. See `Lyn.Dev.Graph`."
  def graph(%__MODULE__{} = proj), do: Lyn.Dev.Graph.build(proj)

  def route_table(%__MODULE__{root: root} = proj) do
    case State.get_global(:project_routes, root) do
      nil -> boot(proj).route_table
      rt -> rt
    end
  end

  def broken_files(%__MODULE__{root: root}) do
    State.get_global(:project_errors, root, [])
  end

  def source_of_compiled(%__MODULE__{root: root}, compiled_path) when is_binary(compiled_path) do
    abs = Path.expand(compiled_path)
    cache = State.get_global(:project_compiled, root, %{})

    Enum.find_value(cache, fn {src_file, entry} ->
      if Path.expand(entry.compiled_path) == abs or Path.expand(src_file) == abs, do: src_file
    end)
  end

  def units(%__MODULE__{root: root}) do
    State.get_global(:project_compiled, root, %{})
    |> Map.values()
    |> Enum.map(& &1.unit)
    |> Enum.reject(&is_nil/1)
  end

  defp write_compiled_ex(compiled_dir, root, file, elixir_code) do
    rel = Path.relative_to(file, root) |> String.replace(~r/[^A-Za-z0-9]+/, "_")
    hash = :crypto.hash(:sha256, elixir_code) |> Base.encode16(case: :lower) |> binary_part(0, 10)
    out = Path.join(compiled_dir, "#{rel}.#{hash}.ex")
    File.mkdir_p!(compiled_dir)
    File.write!(out, elixir_code)
    out
  end
end
