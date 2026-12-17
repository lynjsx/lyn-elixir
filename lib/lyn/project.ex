defmodule Lyn.Project do
  @moduledoc """
  Project manager reading `lyn.json` (`sources`, `cache`, `pages`, `navigation`, `bootstrap`),
  discovering `.lynx` files, running incremental compilation + BEAM loading, `check/1`,
  `refresh/1`, `freeze/1`, `clear/1`, and mapping compiled files back to `.lynx` sources.
  """

  alias Lyn.Compiler.{CompileError, FileCompiler}
  alias Lyn.Routing.RouteTable
  alias Lyn.State

  defstruct root: nil,
            config_path: nil,
            sources: %{},
            cache_dir: nil,
            pages_dir: nil,
            navigation: "spa",
            bootstrap: nil,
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
      bootstrap: bootstrap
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

  def check(%__MODULE__{} = proj) do
    files = source_files(proj)

    problems =
      Enum.flat_map(files, fn file ->
        ns = namespace_for_file(proj, file)

        try do
          source = File.read!(file)
          _ = FileCompiler.compile_source(source, file: file, namespace: ns)
          []
        rescue
          e in CompileError ->
            [%{file: e.file, line: e.line, column: e.column, message: e.message}]

          e ->
            [%{file: file, line: 1, column: 1, message: Exception.message(e)}]
        end
      end)

    %{files: length(files), problems: problems}
  end

  def compile_project(%__MODULE__{} = proj, opts \\ []) do
    force = Keyword.get(opts, :force, false)
    files = source_files(proj)
    compiled_dir = Path.join(proj.cache_dir, "compiled")
    File.mkdir_p!(compiled_dir)

    prev_cache = State.get_global(:project_compiled, proj.root, %{})

    {new_cache, compiled_count, errors, all_units} =
      Enum.reduce(files, {%{}, 0, [], []}, fn file, {c_acc, cnt, errs, units} ->
        stat = File.stat!(file)
        sig = {stat.mtime, stat.size}
        cached = Map.get(prev_cache, file)

        if not force and cached != nil and cached.sig == sig do
          # Re-ensure symbols are still registered (e.g. after registry reset)
          mod = Module.concat([cached.unit.module_name])

          if Code.ensure_loaded?(mod) and function_exported?(mod, :__lyn_register__, 0) do
            mod.__lyn_register__()
          end

          {Map.put(c_acc, file, cached), cnt, errs, units ++ [cached.unit]}
        else
          ns = namespace_for_file(proj, file)
          source = File.read!(file)

          try do
            unit = FileCompiler.compile_source(source, file: file, namespace: ns)
            out_ex = write_compiled_ex(compiled_dir, proj.root, file, unit.elixir_code)
            FileCompiler.load_compiled!(unit)
            entry = %{sig: sig, unit: unit, compiled_path: out_ex}
            {Map.put(c_acc, file, entry), cnt + 1, errs, units ++ [unit]}
          rescue
            e in CompileError ->
              {c_acc, cnt, errs ++ [e], units}

            e ->
              ce = %CompileError{message: Exception.message(e), file: file, line: 1, column: 1}
              {c_acc, cnt, errs ++ [ce], units}
          end
        end
      end)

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
  end

  defp write_compiled_ex(compiled_dir, root, file, elixir_code) do
    rel = Path.relative_to(file, root) |> String.replace(~r/[^A-Za-z0-9]+/, "_")
    hash = :crypto.hash(:sha256, elixir_code) |> Base.encode16(case: :lower) |> binary_part(0, 10)
    out = Path.join(compiled_dir, "#{rel}.#{hash}.ex")
    File.write!(out, elixir_code)
    out
  end
end
