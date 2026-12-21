defmodule Lyn.Dev.Graph do
  @moduledoc """
  The component graph Lyn Studio draws: every component with its props, the components it renders (and the props it
  passes them), the pages and layouts, and the contexts each component reads or writes: shared browser state
  (`x = context("key", default)`) and request values on the server (`Context.get("key")`, `Context.define("key", ...)`).

  It is built from the compiler's own parse (`FileCompiler.outline/2`) and the router's rules (`RouteTable.build/2`),
  without compiling or loading anything, so it is there while a file doesn't compile. The answer has the shape every
  Lyn port gives `GET /_lyn/studio/api/graph`:

      %{"components" => [%{"id", "name", "file", "line", "kind", "route", "layouts", "props", "renders", "contexts"}],
        "contexts" => [%{"id", "key", "kind", "default", "readers", "writers"}],
        "problems" => [%{"file", "line", "message"}]}
  """

  alias Lyn.Compiler.{CompileError, FileCompiler}
  alias Lyn.Compiler.JsxAst.{Attribute, Element, Expr}
  alias Lyn.Project
  alias Lyn.Routing.RouteTable

  @reads [:get, :has?, :use_context]
  @writes [:set, :define, :forget]

  def build(%Project{} = proj) do
    display = &display(proj, &1)

    {outlines, problems} =
      Enum.reduce(Project.source_files(proj), {[], []}, fn file, {ok, bad} ->
        case outline(proj, file) do
          {:ok, o} -> {[{file, o} | ok], bad}
          {:error, line, message} -> {ok, [%{"file" => display.(file), "line" => line, "message" => message} | bad]}
        end
      end)

    outlines = Enum.reverse(outlines)
    decls = for {file, o} <- outlines, d <- o.declarations, do: {file, o, d}
    comps = for {_, _, %{kind: :component} = d} <- decls, do: d
    {pages, layouts_of, layouts} = routes(proj, comps)
    resolve = resolver(comps)

    {components, uses} =
      Enum.map_reduce(decls, [], fn {file, o, d}, uses ->
        code = reach(d.body, o.jsx_nodes)
        server = server_uses(code.asts, o.aliases)
        uses = uses ++ for({key, access} <- server, do: {"server", key, d.fqn, access, nil})

        if d.kind == :component do
          client =
            for {var, key, default} <- context_vars(d.body) do
              {var, key, default, if(writes?(code.asts, var), do: "write", else: "read")}
            end

          uses =
            uses ++
              Enum.flat_map(client, fn {_, key, default, access} ->
                [{"client", key, d.fqn, "read", default}] ++ if(access == "write", do: [{"client", key, d.fqn, "write", nil}], else: [])
              end)

          contexts =
            Enum.map(client, fn {var, key, _, access} -> %{"id" => "client:" <> key, "key" => key, "kind" => "client", "access" => access, "variable" => var} end) ++
              Enum.map(server, fn {key, access} -> %{"id" => "server:" <> key, "key" => key, "kind" => "server", "access" => access} end)

          component = %{
            "id" => d.fqn,
            "name" => d.name,
            "file" => display.(file),
            "line" => d.line,
            "kind" => cond do
              Map.has_key?(pages, d.fqn) -> "page"
              MapSet.member?(layouts, d.fqn) -> "layout"
              true -> "component"
            end,
            "route" => Map.get(pages, d.fqn),
            "layouts" => Map.get(layouts_of, d.fqn, []),
            "props" => props(d.head_ast),
            "renders" => code.tags |> Enum.sort_by(& &1.offset) |> Enum.map(&render(&1, file_names(o), resolve)),
            "contexts" => contexts
          }

          {[component], uses}
        else
          {[], uses}
        end
      end)

    # What the bootstrap file sets or defines for every request
    uses = uses ++ bootstrap_uses(proj)
    contexts = collect(uses)

    %{
      "components" => components |> List.flatten() |> Enum.sort_by(&{&1["file"], &1["line"]}),
      "contexts" => contexts,
      "problems" => Enum.reverse(problems)
    }
  end

  defp outline(proj, file) do
    {:ok, FileCompiler.outline(File.read!(file), file: file, namespace: Project.namespace_for_file(proj, file))}
  rescue
    e in CompileError -> {:error, e.line || 0, e.message}
    e -> {:error, 0, Exception.message(e)}
  end

  defp display(%Project{root: root}, file), do: Path.relative_to(Path.expand(file), root)

  # Pages, their layouts and the layouts, by the router's own rules
  defp routes(proj, comps) do
    metas =
      Enum.map(comps, fn d ->
        %{fqn: d.fqn, name: d.name, file: d.file, route: d.attrs.route, params: Enum.map(d.params, &Map.drop(&1, [:default_ast]))}
      end)

    rt =
      try do
        RouteTable.build(proj, [%{components: metas, server_functions: []}])
      rescue
        # (a page with a route the router can't read still leaves the components to draw)
        _ -> %RouteTable{}
      end

    fqns = &Enum.map(&1, fn l -> l.fqn end)
    pages = Map.new(rt.pages, &{&1.component.fqn, &1.path})
    layouts_of = Map.new(rt.pages, &{&1.component.fqn, fqns.(&1.layouts)})

    {pages, layouts_of} =
      case rt.not_found do
        %{component: c, layouts: ls} -> {Map.put_new(pages, c.fqn, nil), Map.put_new(layouts_of, c.fqn, fqns.(ls))}
        nil -> {pages, layouts_of}
      end

    {pages, layouts_of, rt.layouts |> Map.values() |> fqns.() |> MapSet.new()}
  end

  # A tag is found as the runtime finds it: a component of the same file, the full name, or a name only one component has
  defp resolver(comps) do
    by_fqn = Map.new(comps, &{String.downcase(&1.fqn), &1.fqn})
    by_name = Enum.group_by(comps, &String.downcase(&1.name), & &1.fqn)

    fn tag, own ->
      low = String.downcase(tag)

      Map.get(own, tag) || Map.get(by_fqn, low) ||
        case Enum.uniq(Map.get(by_name, low, [])) do
          [only] -> only
          _ -> nil
        end
    end
  end

  defp file_names(o), do: for(%{kind: :component} = d <- o.declarations, into: %{}, do: {d.name, d.fqn})

  defp render(%Element{} = el, own, resolve) do
    names = for %Attribute{name: n} <- el.attributes, n not in ["key", "permission"], do: n
    names = if el.children != [], do: names ++ ["children"], else: names
    %{"component" => resolve.(el.tag, own), "tag" => el.tag, "props" => Enum.uniq(names), "line" => el.line}
  end

  # The parameters as written: `title :: string`, `tone \\ "gray"`
  defp props({:when, _, [inner, _]}), do: props(inner)

  defp props({_, _, args}) when is_list(args) do
    Enum.map(args, fn arg ->
      {pattern, default} =
        case arg do
          {:\\, _, [p, d]} -> {p, Macro.to_string(d)}
          p -> {p, nil}
        end

      {name, type} =
        case pattern do
          {:"::", _, [{n, _, ctx}, t]} when is_atom(n) and is_atom(ctx) -> {Atom.to_string(n), Macro.to_string(t)}
          {n, _, ctx} when is_atom(n) and is_atom(ctx) -> {Atom.to_string(n), ""}
          other -> {Macro.to_string(other), ""}
        end

      # (a missing prop is nil; children come from what is between the tags)
      %{"name" => name, "type" => type, "required" => default == nil and name != "children", "default" => default}
    end)
  end

  defp props(_), do: []

  # The code of a declaration and of the markup it holds, and the component tags in that markup, nested ones included
  defp reach(ast, nodes), do: walk_ast(ast, nodes, %{asts: [ast], tags: []})

  defp walk_ast(ast, nodes, acc) do
    {_, acc} =
      Macro.prewalk(ast, acc, fn
        {name, _, ctx} = node, acc when is_atom(name) and is_atom(ctx) ->
          case placeholder(name) do
            nil -> {node, acc}
            id -> {node, walk_element(Map.get(nodes, id), nodes, acc)}
          end

        node, acc ->
          {node, acc}
      end)

    acc
  end

  defp placeholder(name) do
    case Regex.run(~r/\A__LYN_JSX_(\d+)__\z/, Atom.to_string(name)) do
      [_, id] -> String.to_integer(id)
      nil -> nil
    end
  end

  defp walk_element(%Element{} = el, nodes, acc) do
    acc = if el.is_component, do: %{acc | tags: [el | acc.tags]}, else: acc

    acc =
      Enum.reduce(el.attributes, acc, fn
        %Attribute{kind: :expr, value: %Expr{} = e}, acc -> walk_expr(e, nodes, acc)
        _, acc -> acc
      end)

    Enum.reduce(el.children, acc, fn
      %Element{} = c, acc -> walk_element(c, nodes, acc)
      %Expr{} = e, acc -> walk_expr(e, nodes, acc)
      _, acc -> acc
    end)
  end

  defp walk_element(_, _, acc), do: acc

  defp walk_expr(%Expr{ast: nil}, _nodes, acc), do: acc
  defp walk_expr(%Expr{ast: ast}, nodes, acc), do: walk_ast(ast, nodes, %{acc | asts: [ast | acc.asts]})

  # `cart = context("cart", [])` among the component's statements: [{variable, key, default as written}]
  defp context_vars(body) do
    for {:=, _, [{var, _, ctx}, {:context, _, [key, default]}]} <- statements(body), is_atom(var) and is_atom(ctx) and is_binary(key) do
      {Atom.to_string(var), key, Macro.to_string(default)}
    end
  end

  defp statements({:__block__, _, list}) when is_list(list), do: list
  defp statements(nil), do: []
  defp statements(single), do: [single]

  # Whether code binds the variable again: `fn -> cart = cart ++ [sku] end` in a handler
  defp writes?(asts, var) do
    name = String.to_existing_atom(var)

    Enum.any?(asts, fn ast ->
      {_, found} =
        Macro.prewalk(ast, false, fn
          {:=, _, [lhs, rhs]} = node, found -> {node, found or (not match?({:context, _, _}, rhs) and binds?(lhs, name))}
          node, found -> {node, found}
        end)

      found
    end)
  end

  defp binds?(pattern, name) do
    {_, found} =
      Macro.prewalk(pattern, false, fn
        # (a pinned variable is read, not bound)
        {:^, _, _}, found -> {nil, found}
        {^name, _, ctx} = node, _ when is_atom(ctx) -> {node, true}
        node, found -> {node, found}
      end)

    found
  end

  # `Context.get("key")` and the like, with a literal key: [{key, "read" | "write"}]
  defp server_uses(asts, aliases) do
    context? = fn
      [:Lyn, :Context] -> true
      # (.lynx files and the guides' scripts alias Lyn.Context)
      [:Context] -> Map.get(aliases, "Context", "Lyn.Context") == "Lyn.Context"
      _ -> false
    end

    asts
    |> Enum.flat_map(fn ast ->
      {_, found} =
        Macro.prewalk(ast, [], fn
          {{:., _, [{:__aliases__, _, parts}, fun]}, _, [key | _]} = node, found when is_binary(key) and (fun in @reads or fun in @writes) ->
            if context?.(parts), do: {node, [{key, if(fun in @reads, do: "read", else: "write")} | found]}, else: {node, found}

          node, found ->
            {node, found}
        end)

      Enum.reverse(found)
    end)
    |> Enum.uniq()
  end

  defp bootstrap_uses(%Project{bootstrap: boot} = proj) when is_binary(boot) do
    with true <- File.regular?(boot),
         {:ok, ast} <- boot |> File.read!() |> Code.string_to_quoted() do
      for {key, access} <- server_uses([ast], %{}), do: {"server", key, display(proj, boot), access, nil}
    else
      _ -> []
    end
  end

  defp bootstrap_uses(_), do: []

  # One entry for each context, with who reads and who writes it
  defp collect(uses) do
    contexts =
      Enum.reduce(uses, %{}, fn {kind, key, who, access, default}, acc ->
        id = kind <> ":" <> key
        entry = Map.get(acc, id, %{"id" => id, "key" => key, "kind" => kind, "default" => nil, "readers" => [], "writers" => []})
        entry = if entry["default"] == nil and default != nil, do: %{entry | "default" => default}, else: entry
        list = if access == "write", do: "writers", else: "readers"
        entry = if who in entry[list], do: entry, else: Map.update!(entry, list, &(&1 ++ [who]))
        Map.put(acc, id, entry)
      end)

    # What the server sets or defines is also the first value of a context() with that key
    contexts =
      Enum.reduce(contexts, contexts, fn
        {"server:" <> key, server}, acc when is_map_key(acc, "client:" <> key) ->
          Map.update!(acc, "client:" <> key, fn client -> %{client | "writers" => Enum.uniq(client["writers"] ++ server["writers"])} end)

        _, acc ->
          acc
      end)

    contexts |> Map.values() |> Enum.sort_by(& &1["id"])
  end
end
