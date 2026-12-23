defmodule Lyn.Routing.RouteTable do
  @moduledoc """
  File-based page route table, explicit `@route` page & JSON endpoint routes,
  hierarchical `layout` chains, `not_found` handler, literal-before-param
  matching, type casting, and reverse URL generation (`url_for/3`).
  """

  alias Lyn.Compiler.SourceFile
  alias Lyn.Http.Request

  defstruct pages: [],
            endpoints: [],
            not_found: nil,
            layouts: %{}

  def build(project, units) do
    pages_dir = project.pages_dir && Path.expand(project.pages_dir)

    all_comps = Enum.flat_map(units, & &1.components)
    all_fns = Enum.flat_map(units, & &1.server_functions)

    # 1. Discover hierarchical layouts (Layout component in pages_dir or subfolder)
    layouts =
      if pages_dir do
        all_comps
        |> Enum.filter(fn c ->
          c.name == "Layout" and in_dir?(c.file, pages_dir)
        end)
        |> Map.new(fn c ->
          rel_dir = Path.dirname(Path.relative_to(Path.expand(c.file), pages_dir))
          key = if rel_dir == ".", do: "", else: rel_dir
          {key, c}
        end)
      else
        %{}
      end

    # 2. Discover root NotFound page
    not_found =
      if pages_dir do
        Enum.find(all_comps, fn c ->
          c.name == "NotFound" and Path.dirname(Path.expand(c.file)) == pages_dir
        end)
      else
        nil
      end

    # 3. Discover Page routes (file-based in pages_dir OR explicit @route on component)
    page_routes =
      all_comps
      |> Enum.reject(&(&1.name in ["Layout", "NotFound"]))
      |> Enum.reduce([], fn c, acc ->
        in_pages? = pages_dir != nil and in_dir?(c.file, pages_dir)
        file_stem = c.file |> SourceFile.name() |> Macro.camelize()

        cond do
          is_binary(c.route) ->
            chain = layout_chain_for(c.file, pages_dir, layouts)
            [compile_page_route(c.route, c, chain) | acc]

          in_pages? and String.downcase(c.name) == String.downcase(file_stem) ->
            auto = auto_page_path(c.file, pages_dir, c)
            chain = layout_chain_for(c.file, pages_dir, layouts)
            [compile_page_route(auto, c, chain) | acc]

          true ->
            acc
        end
      end)
      |> Enum.sort_by(&{&1.sort_key, &1.path})

    # 3b. Single-file project fallback: mount requested root, App, or last component at "/"
    page_routes =
      if page_routes == [] and Map.get(project, :single_file) != nil and all_comps != [] do
        req_root = Map.get(project, :single_root)

        chosen =
          cond do
            is_binary(req_root) ->
              Enum.find(all_comps, fn c -> c.name == req_root or c.fqn == req_root end) || List.last(all_comps)

            true ->
              Enum.find(all_comps, &(&1.name == "App")) || List.last(all_comps)
          end

        [compile_page_route("/", chosen, [])]
      else
        page_routes
      end

    # 4. Discover Endpoint routes (explicit @route on lowercase server functions)
    endpoint_routes =
      all_fns
      |> Enum.filter(&is_binary(&1.route))
      |> Enum.map(&compile_endpoint_route/1)
      |> Enum.sort_by(&{&1.sort_key, &1.path, &1.method})

    %__MODULE__{
      pages: page_routes,
      endpoints: endpoint_routes,
      not_found: not_found && %{component: not_found, layouts: if(Map.has_key?(layouts, ""), do: [layouts[""]], else: [])},
      layouts: layouts
    }
  end

  @doc """
  Folders with two layouts, and two pages for what isn't found: only one of them would be used. Gives
  `[%{file, line, column, message}]`.
  """
  def twice(%{pages_dir: nil}, _units), do: []

  def twice(project, units) do
    pages = Path.expand(project.pages_dir)

    places =
      for %{components: components} <- units,
          %{name: name} = c when name in ["Layout", "NotFound"] <- components,
          folder = Path.dirname(Path.expand(c.file)),
          (name == "Layout" and in_dir?(c.file, pages)) or folder == pages,
          do: {{folder, name}, c}

    for {{_, name}, [first | more]} <- places |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Enum.sort(),
        c <- more do
      what = if name == "Layout", do: "layouts", else: "pages for what isn't found (NotFound)"
      message = "This folder has two #{what}: #{Path.basename(first.file)} and #{Path.basename(c.file)}. Only one of them would be used: remove one"
      %{file: c.file, line: Map.get(c, :line) || 1, column: 1, message: message}
    end
  end

  def match_page(%__MODULE__{pages: pages}, path) do
    Enum.find_value(pages, fn route ->
      case match_pattern(route, path) do
        {:ok, params} -> {route, params}
        :nomatch -> nil
      end
    end)
  end

  def match_endpoints(%__MODULE__{endpoints: endpoints}, path) do
    Enum.flat_map(endpoints, fn route ->
      case match_pattern(route, path) do
        {:ok, params} -> [{route, params}]
        :nomatch -> []
      end
    end)
  end

  def url_for(%__MODULE__{pages: pages}, component_name, props \\ %{}) do
    props_str = Map.new(props, fn {k, v} -> {to_string(k), v} end)
    clean = String.trim_leading(component_name, "\\")

    route =
      Enum.find(pages, fn r ->
        String.downcase(r.component.fqn) == String.downcase(clean) or
          String.downcase(r.component.name) == String.downcase(clean)
      end) || raise ArgumentError, "<#{component_name}> is not a registered page route"

    used = MapSet.new(route.param_names)

    path =
      Enum.reduce(route.param_names, route.path, fn pname, acc ->
        val = Map.get(props_str, pname)

        if is_nil(val) do
          raise ArgumentError, "Missing required path parameter '#{pname}' for page #{route.component.fqn}"
        end

        encoded =
          case val do
            true -> "1"
            false -> "0"
            v -> URI.encode_www_form(to_string(v)) |> String.replace("+", "%20")
          end

        acc
        |> String.replace("{#{pname}}", encoded)
        |> String.replace(":#{pname}", encoded)
      end)

    defaults = Map.new(route.component.params, &{&1.name, &1.default})

    query_pairs =
      props_str
      |> Enum.reject(fn {k, v} ->
        MapSet.member?(used, k) or is_nil(v) or (Map.has_key?(defaults, k) and defaults[k] === v)
      end)

    if query_pairs == [] do
      path
    else
      path <> "?" <> URI.encode_query(query_pairs)
    end
  end

  def cast(value, nil), do: {:ok, value}
  def cast(value, :any), do: {:ok, value}
  def cast(value, :mixed), do: {:ok, value}
  def cast(value, t) when t in [:string, :binary, "string", "binary"], do: {:ok, to_string(value)}

  def cast(value, t) when t in [:int, :integer, "int", "integer"] do
    cond do
      is_integer(value) -> {:ok, value}
      is_binary(value) and Regex.match?(~r/^-?(?:0|[1-9][0-9]{0,18})\z/, value) -> {:ok, String.to_integer(value)}
      true -> :error
    end
  end

  def cast(value, t) when t in [:float, :number, "float", "number"] do
    cond do
      is_float(value) -> {:ok, value}
      is_integer(value) -> {:ok, value * 1.0}
      is_binary(value) ->
        case Float.parse(value) do
          {f, ""} -> {:ok, f}
          _ -> :error
        end
      true -> :error
    end
  end

  def cast(value, t) when t in [:bool, :boolean, "bool", "boolean"] do
    cond do
      is_boolean(value) -> {:ok, value}
      is_binary(value) ->
        case String.downcase(String.trim(value)) do
          s when s in ["1", "true", "on", "yes"] -> {:ok, true}
          s when s in ["0", "false", "off", "no"] -> {:ok, false}
          _ -> :error
        end
      true -> :error
    end
  end

  def cast(value, _), do: {:ok, value}

  defp compile_page_route(raw_path, comp, layout_chain) do
    {path, regex, param_names, sort_key} = compile_path_pattern(raw_path)
    %{path: path, regex: regex, param_names: param_names, sort_key: sort_key, component: comp, layouts: layout_chain}
  end

  defp compile_endpoint_route(fn_meta) do
    {path, regex, param_names, sort_key} = compile_path_pattern(fn_meta.route)
    %{path: path, method: fn_meta.method, regex: regex, param_names: param_names, sort_key: sort_key, function: fn_meta}
  end

  defp compile_path_pattern(raw) do
    path = normalize_route_path(raw)
    segs = if path == "/", do: [], else: String.split(String.trim_leading(path, "/"), "/")

    {re_parts, params, bits} =
      Enum.reduce(segs, {[], [], []}, fn seg, {r_acc, p_acc, b_acc} ->
        cond do
          m = Regex.run(~r/^\{([A-Za-z_][A-Za-z0-9_]*)\}\z/, seg) ->
            [_, pname] = m
            {r_acc ++ ["([^/]+)"], p_acc ++ [pname], b_acc ++ ["1"]}

          m = Regex.run(~r/^:([A-Za-z_][A-Za-z0-9_]*)\z/, seg) ->
            [_, pname] = m
            {r_acc ++ ["([^/]+)"], p_acc ++ [pname], b_acc ++ ["1"]}

          true ->
            {r_acc ++ [Regex.escape(seg)], p_acc, b_acc ++ ["0"]}
        end
      end)

    regex =
      if re_parts == [] do
        ~r/^\/\z/
      else
        Regex.compile!("^/" <> Enum.join(re_parts, "/") <> "\\z")
      end

    {path, regex, params, Enum.join(bits, "")}
  end

  defp match_pattern(route, path) do
    case Regex.run(route.regex, path) do
      nil ->
        :nomatch

      [_full | captures] ->
        params_meta =
          case route do
            %{component: c} -> Map.new(c.params, &{&1.name, &1})
            %{function: f} -> Map.new(f.params, &{&1.name, &1})
          end

        Enum.zip(route.param_names, captures)
        |> Enum.reduce_while({:ok, %{}}, fn {pname, raw_val}, {:ok, acc} ->
          decoded = Request.decode_path(raw_val)
          type = case Map.get(params_meta, pname) do nil -> nil; pm -> pm.type end

          case cast(decoded, type) do
            {:ok, v} -> {:cont, {:ok, Map.put(acc, pname, v)}}
            :error -> {:halt, :nomatch}
          end
        end)
    end
  end

  defp auto_page_path(file, pages_dir, comp) do
    rel = file |> Path.expand() |> Path.relative_to(pages_dir) |> SourceFile.without_extension()
    segs = String.split(rel, "/") |> Enum.map(&kebab_case/1)

    base_segs =
      case List.last(segs) do
        "index" -> Enum.drop(segs, -1)
        _ -> segs
      end

    req_params =
      comp.params
      |> Enum.reject(&(Map.get(&1, :optional, false) or &1.name == "children"))
      |> Enum.map(&"{#{&1.name}}")

    all_segs = base_segs ++ req_params
    if all_segs == [], do: "/", else: "/" <> Enum.join(all_segs, "/")
  end

  defp layout_chain_for(file, pages_dir, layouts) do
    cond do
      is_nil(pages_dir) ->
        []

      not in_dir?(file, pages_dir) ->
        if Map.has_key?(layouts, ""), do: [layouts[""]], else: []

      true ->
        rel_dir = Path.dirname(Path.relative_to(Path.expand(file), pages_dir))
        parts = if rel_dir == ".", do: [], else: String.split(rel_dir, "/")

        prefixes =
          [""] ++
            Enum.map(1..max(1, length(parts)), fn n ->
              if parts == [], do: nil, else: parts |> Enum.take(n) |> Enum.join("/")
            end)
            |> Enum.reject(&is_nil/1)
            |> Enum.uniq()

        prefixes
        |> Enum.map(&Map.get(layouts, &1))
        |> Enum.reject(&is_nil/1)
    end
  end

  defp in_dir?(file, dir) do
    abs_f = Path.expand(file)
    abs_d = Path.expand(dir)
    String.starts_with?(abs_f, abs_d <> "/")
  end

  defp normalize_route_path(p) do
    p = "/" <> String.trim(to_string(p), "/")
    if p == "/", do: "/", else: p
  end

  defp kebab_case(seg) do
    seg
    |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1-\\2")
    |> String.replace("_", "-")
    |> String.downcase()
  end
end
