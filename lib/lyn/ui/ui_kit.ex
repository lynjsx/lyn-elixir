defmodule Lyn.Ui.UiKit do
  @moduledoc """
  The components to copy into a project (`DataTable`, `Pagination`, `VirtualList`, `CrudPanel`), and `.lyn-ui.json`
  bundles (`lyn-ui/v1`): one file that holds a component, to share it.
  """

  alias Lyn.Compiler.{CompileError, FileCompiler, SourceFile}
  alias Lyn.Dev.SharedPages
  alias Lyn.Project

  @schema "lyn-ui/v1"
  # A component to install is a few KB. Compiling takes a lot more memory than its text
  @max_source 200_000

  def schema, do: @schema

  def catalog do
    [
      %{
        "name" => "DataTable",
        "version" => "1.0.0",
        "category" => "Data",
        "description" => "Interactive searchable, sortable, selectable, paginated data table component.",
        "tags" => ["table", "list", "sort", "search", "pagination"]
      },
      %{
        "name" => "Pagination",
        "version" => "1.0.0",
        "category" => "Navigation",
        "description" => "Static pagination bar with a page window and ellipses, for spa and mpa navigation.",
        "tags" => ["pagination", "navigation", "mpa", "spa"]
      },
      %{
        "name" => "VirtualList",
        "version" => "1.0.0",
        "category" => "Data",
        "description" => "Viewport-windowed virtual scrolling list for large datasets.",
        "tags" => ["virtual", "list", "performance", "scroll"]
      },
      %{
        "name" => "CrudPanel",
        "version" => "1.0.0",
        "category" => "CRUD",
        "description" => "Client-side searchable Create/Read/Update/Delete table and inline form panel.",
        "tags" => ["crud", "table", "form", "admin"]
      }
    ]
  end

  @doc "Whether `folder` has a file for the component: `data_table` or `DataTable`, with either extension."
  def installed?(name, folder) when is_binary(name) do
    Regex.match?(~r/\A[A-Za-z][A-Za-z0-9_]*\z/, name) and Enum.any?([Macro.underscore(name), name], &File.regular?(SourceFile.target(folder, &1)))
  end

  @doc """
  The file a component goes to: `DataTable` is in `data_table.lynx`, or `data_table.lex` when the project's lyn.json says so,
  or in the one of the two that is there.
  """
  def file(component, folder, project \\ nil) do
    SourceFile.target(folder, Macro.underscore(component), if(project, do: project.extension, else: hd(SourceFile.extensions())))
  end

  @doc "Copies a component of the catalog into `dest_dir` and gives its path. `overwrite: true` replaces the file."
  def add(component_name, dest_dir, opts \\ []) when is_binary(component_name) do
    wanted = component_name |> String.trim() |> String.downcase()

    case Enum.find(catalog(), &(String.downcase(&1["name"]) == wanted)) do
      %{"name" => name} ->
        dest = file(name, dest_dir, Keyword.get(opts, :project))
        write_new(dest, File.read!(SharedPages.priv!("ui_components/#{name}.lynx")), Keyword.get(opts, :overwrite, false))
        dest

      nil ->
        raise ArgumentError, "Unknown UI component #{inspect(component_name)}. Available: #{Enum.map_join(catalog(), ", ", & &1["name"])}"
    end
  end

  @doc """
  The bundle of a source file, which has to compile. `meta` may have `name`, `version`, `description`, `author`, `license`
  and `tags`. A file of `project:` may use the project's other components: the bundle names them under `requires`, and can
  be installed where they are too.
  """
  def export(lynx_file, out_file \\ nil, meta \\ %{}, opts \\ []) when is_binary(lynx_file) do
    if not File.regular?(lynx_file), do: raise(ArgumentError, "Component file not found: #{lynx_file}")
    source = File.read!(lynx_file)
    meta = Map.new(meta, fn {key, value} -> {to_string(key), value} end)
    project = Keyword.get(opts, :project)
    namespace = if project, do: Project.namespace_for_file(project, lynx_file), else: "App.Ui"
    compiled = FileCompiler.compile_source(source, file: lynx_file, namespace: namespace)

    if compiled.components == [], do: raise(ArgumentError, "No Lyn components found in #{lynx_file}")
    if not String.valid?(source), do: raise(ArgumentError, "#{lynx_file} isn't UTF-8 text")

    name = component_name!(text(meta, "name") || hd(compiled.components).name)
    requires = if project, do: requires(project, lynx_file, compiled), else: []

    bundle = %{
      "schema" => @schema,
      "name" => name,
      "version" => text(meta, "version") || "1.0.0",
      "description" => text(meta, "description") || "Shareable Lyn UI component (#{name})",
      "author" => text(meta, "author") || "",
      "license" => text(meta, "license") || "MIT",
      "tags" => meta["tags"] |> List.wrap() |> Enum.filter(&is_binary/1) |> then(&if(&1 == [], do: ["lyn-ui"], else: &1)),
      "components" => Enum.map(compiled.components, & &1.name),
      "source" => source
    }

    bundle = if requires == [], do: bundle, else: Map.put(bundle, "requires", requires)

    if is_binary(out_file) and out_file != "" do
      File.mkdir_p!(Path.dirname(out_file))
      File.write!(out_file, JSON.encode!(bundle) <> "\n")
    end

    bundle
  end

  # The components of other files that this one renders, by their full names
  defp requires(project, file, compiled) do
    own = Enum.map(compiled.components, & &1.fqn)

    for(
      component <- Project.graph(project)["components"],
      Path.expand(component["file"], project.root) == Path.expand(file),
      %{"component" => used} when is_binary(used) <- component["renders"],
      used not in own,
      uniq: true,
      do: used
    )
    |> Enum.sort()
  end

  @doc """
  Installs a bundle: its path, its JSON text, or the map. The component has to compile first; `overwrite: true` replaces a
  file that is there. `project:` is where it goes: what the bundle `requires` has to be in it.
  """
  def install(path_or_json, dest_dir, opts \\ []) do
    bundle = bundle!(path_or_json)

    if not is_map(bundle) or bundle["schema"] != @schema do
      raise ArgumentError, "Unsupported UI bundle schema (expected #{@schema})"
    end

    for key <- ["name", "source"], bundle[key] != nil and not is_binary(bundle[key]), do: raise(ArgumentError, "The UI bundle's \"#{key}\" must be text")

    name = component_name!(bundle["name"] || "")
    source = bundle["source"] || ""
    if source == "", do: raise(ArgumentError, "UI bundle is missing component source")

    dest = file(name, dest_dir, Keyword.get(opts, :project))
    check!(source, name, dest, Keyword.get(opts, :project), bundle["requires"] |> List.wrap() |> Enum.filter(&is_binary/1))
    write_new(dest, source, Keyword.get(opts, :overwrite, false))
    dest
  end

  defp bundle!(bundle) when is_map(bundle), do: bundle

  defp bundle!(path_or_json) when is_binary(path_or_json) do
    json = if not String.contains?(path_or_json, <<0>>) and File.regular?(path_or_json), do: File.read!(path_or_json), else: path_or_json

    case JSON.decode(json) do
      {:ok, bundle} -> bundle
      {:error, _} -> raise ArgumentError, "Invalid .lyn-ui.json bundle: it isn't JSON"
    end
  end

  @doc false
  # Looks at a component that is about to be installed at `dest`: how large it is, whether it compiles, and what it needs
  def check!(source, name, dest, project, requires \\ []) do
    if byte_size(source) > @max_source do
      raise ArgumentError, "#{name} is larger than #{@max_source} bytes, the most a component to install may have"
    end

    if not String.valid?(source), do: raise(ArgumentError, "#{name} isn't UTF-8 text")

    if project do
      have = for c <- Project.graph(project)["components"], key <- [c["id"], c["name"]], into: MapSet.new(), do: String.downcase(key)
      missing = Enum.reject(requires, &(String.downcase(&1) in have or (&1 |> String.split(".") |> List.last() |> String.downcase()) in have))

      if missing != [] do
        raise ArgumentError, "#{name} needs #{Enum.join(missing, ", ")}, which this project doesn't have: install that first"
      end
    end

    namespace = if project, do: Project.namespace_for_file(project, dest), else: "App.Ui"
    compiled = FileCompiler.compile_source(source, file: Path.basename(dest), namespace: namespace)
    if compiled.components == [], do: raise(ArgumentError, "#{name} has no component in its source")

    # (the app's own .ex files may not be loaded: that isn't the component's mistake)
    elsewhere = if project, do: Project.modules_elsewhere(project), else: MapSet.new()

    case Enum.reject(FileCompiler.diagnose(compiled), &Project.about_module_elsewhere?(&1.message, elsewhere)) do
      [] -> :ok
      [%{line: line, message: message} | _] -> raise CompileError, message: message |> String.split("\n\n") |> hd(), file: Path.basename(dest), line: line, column: 1
    end
  end

  @doc false
  # Writes an installed file, never through a symbolic link: that would change a file outside the folder it goes to, even
  # when the link's file doesn't exist yet. Of two installs at once, one writes the file and the other says it exists.
  def write_new(path, contents, overwrite) do
    if match?({:ok, _}, File.read_link(path)), do: raise(ArgumentError, "#{path} is a symbolic link; not writing through it")

    with {:folder, :ok} <- {:folder, File.mkdir_p(Path.dirname(path))},
         :ok <- File.write(path, contents, if(overwrite, do: [], else: [:exclusive])) do
      :ok
    else
      {:folder, {:error, reason}} -> raise ArgumentError, "Cannot write #{path}: its folder can't be made (#{:file.format_error(reason)})"
      {:error, :eexist} -> raise ArgumentError, "#{path} already exists (pass force to overwrite)"
      {:error, reason} -> raise ArgumentError, "Cannot write #{path}: #{:file.format_error(reason)}"
    end
  end

  @doc false
  def component_name!(name) do
    clean = String.replace(name, ~r/[^A-Za-z0-9_]/, "")

    if String.contains?(name, ["/", "\\", ".."]) or not Regex.match?(~r/\A[A-Za-z]/, clean) do
      raise ArgumentError, "Invalid component name: #{inspect(name)}"
    end

    String.upcase(String.first(clean)) <> String.slice(clean, 1..-1//1)
  end

  defp text(meta, key) do
    value = meta[key] |> to_string() |> String.trim()
    if value != "", do: value
  end
end
