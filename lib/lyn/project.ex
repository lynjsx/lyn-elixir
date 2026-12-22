defmodule Lyn.Project do
  @moduledoc """
  Project manager reading `lyn.json` (`sources`, `cache`, `pages`, `navigation`, `bootstrap`, `server`, `middleware`, `admin`),
  discovering `.lynx` files, running incremental compilation + BEAM loading, `check/1`,
  `refresh/1`, `freeze/1`, `clear/1`, and mapping compiled files back to `.lynx` sources.
  """

  alias Lyn.Compiler.{CompileError, FileCompiler}
  alias Lyn.Routing.RouteTable
  alias Lyn.Runtime.{ComponentRegistry, ServerRegistry}
  alias Lyn.State

  defstruct root: nil,
            config_path: nil,
            sources: %{},
            cache_dir: nil,
            pages_dir: nil,
            navigation: "spa",
            bootstrap: nil,
            server: %{},
            middleware: [],
            admin: nil,
            booted_bootstrap: false,
            single_file: nil,
            single_root: nil

  def from_config(lyn_json_path) when is_binary(lyn_json_path) do
    abs_cfg = Path.expand(lyn_json_path)
    root = Path.dirname(abs_cfg)
    raw = File.read!(abs_cfg)
    cfg = JSON.decode!(raw)

    sources = Map.get(cfg, "sources", %{"ui" => "App.Ui"})
    cache_rel = Map.get(cfg, "cache", ".lyn-cache")
    cache_dir = Path.expand(cache_rel, root)

    pages_dir =
      case Map.get(cfg, "pages", :default) do
        false ->
          nil

        :default ->
          first_src = sources |> Map.keys() |> List.first() || "ui"
          cand_lower = Path.join([root, first_src, "pages"])
          cand_upper = Path.join([root, first_src, "Pages"])

          cond do
            File.dir?(cand_lower) -> cand_lower
            File.dir?(cand_upper) -> cand_upper
            true -> cand_lower
          end

        rel when is_binary(rel) ->
          Path.expand(rel, root)
      end

    navigation = Map.get(cfg, "navigation", "spa")

    bootstrap =
      case Map.get(cfg, "bootstrap") do
        b when is_binary(b) and b != "" -> Path.expand(b, root)
        _ -> nil
      end

    %__MODULE__{
      root: root,
      config_path: abs_cfg,
      sources: sources,
      cache_dir: cache_dir,
      pages_dir: pages_dir,
      navigation: navigation,
      bootstrap: bootstrap,
      server: if(is_map(cfg["server"]), do: cfg["server"], else: %{}),
      middleware: List.wrap(cfg["middleware"]),
      admin: cfg["admin"]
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
        cache_dir: Path.join(abs, ".lyn-cache"),
        pages_dir: if(File.dir?(Path.join(abs, "pages")), do: Path.join(abs, "pages"), else: nil),
        navigation: "spa",
        bootstrap: nil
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
      cache_dir: Path.join(dir, ".lyn-cache"),
      pages_dir: nil,
      navigation: "spa",
      bootstrap: nil,
      single_file: abs,
      single_root: Keyword.get(opts, :root)
    }
  end

  def run_bootstrap(%__MODULE__{} = proj) do
    # Relative paths in the app's settings are meant from its folder, wherever the command was started
    State.put_global(:project, :root, proj.root)
    eval_bootstrap(proj)
  end

  @doc "The path as the app means it: from the folder of the project that was started last, or from the current one."
  def expand_path(path) when is_binary(path), do: Path.expand(path, State.get_global(:project, :root) || File.cwd!())

  defp eval_bootstrap(%__MODULE__{bootstrap: nil} = proj), do: proj

  defp eval_bootstrap(%__MODULE__{bootstrap: boot} = proj) do
    key = {:bootstrapped, boot}

    if not State.get_global(:project, key, false) and File.regular?(boot) do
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
        Path.wildcard(Path.join([dir, "**", "*.lynx"]))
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

    {tier, if(String.ends_with?(low, "team.lynx") or String.ends_with?(low, "catalog.lynx"), do: 0, else: 1), file}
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

  def refresh(%__MODULE__{} = proj) do
    compile_project(proj, force: false)
  end

  def freeze(%__MODULE__{} = proj) do
    res = compile_project(proj, force: true)
    File.mkdir_p!(proj.cache_dir)
    File.write!(Path.join(proj.cache_dir, "frozen"), "1")
    res
  end

  def clear(%__MODULE__{cache_dir: cache_dir}) do
    if File.dir?(cache_dir), do: File.rm_rf!(cache_dir)
    State.clear_global(:project_compiled)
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

    problems = List.flatten(problems)
    names = if problems == [] and Keyword.get(opts, :names, false), do: check_names(proj, units), else: []
    %{files: length(files), problems: problems ++ names}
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
    for {file, %{unit: %{} = unit}} <- prev_cache, file not in files, do: forget_file(unit)

    State.put_global(:project_compiled, proj.root, new_cache)
    State.put_global(:project_errors, proj.root, errors)

    route_table = RouteTable.build(proj, all_units)
    State.put_global(:project_routes, proj.root, route_table)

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
      load!(unit)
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
  defp load!(unit) do
    {result, diagnostics} =
      Code.with_diagnostics([log: true], fn ->
        try do
          {:ok, FileCompiler.load_compiled!(unit)}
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

  defp forget_file(unit) do
    forget_names(unit, %{components: [], server_functions: []})
    module = Module.concat([unit.module_name])
    :code.purge(module)
    :code.delete(module)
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
