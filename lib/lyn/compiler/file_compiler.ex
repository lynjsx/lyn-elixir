defmodule Lyn.Compiler.CompiledFile do
  @moduledoc "Compilation output for a single `.lynx` file."

  defstruct file: nil,
            module_name: nil,
            namespace: nil,
            elixir_code: "",
            js_code: "",
            components: [],
            server_functions: [],
            calls: [],
            endpoints: [],
            pages: [],
            permissions: [],
            errors: []
end

defmodule Lyn.Compiler.FileCompiler do
  @moduledoc """
  Compiles `.lynx` source files into:
  1. Valid BEAM Elixir module source (with SSR HTML rendering, reactivity hooks,
     server functions, endpoint routes, and metadata registration).
  2. Minimal browser JavaScript (`window.__lyn.register(...)`) with 0 bytes emitted
     for static components and inline V3 source maps for dev mode.
  """

  alias Lyn.Compiler.{ClientEmitter, CompiledFile, CompileError, Flow, JsxParser, SourceFile, SourceMap}
  alias Lyn.Compiler.JsxAst.{Attribute, Element, Expr, Text}

  # What may stand above a function
  @attributes [:route, :auth, :rate_limit, :middleware, :permission, :admin, :service, :component]

  @doc """
  Compiles `.lynx` source string and returns `%CompiledFile{}`. `inspect: fn ast, jsx_nodes -> ... end` gets the parsed code
  and markup before any of it is compiled (literals in attributes such as `@admin` are evaluated while it is), and raises
  for what it won't have.
  """
  def compile_source(source, opts \\ []) when is_binary(source) do
    file = Keyword.get(opts, :file, "<eval>.lynx")
    namespace = Keyword.get(opts, :namespace, "App.Ui")
    module_name = Keyword.get(opts, :module_name) || derive_module_name(namespace, file)

    # 1. Extract all JSX trees into __LYN_JSX_N__ placeholders (preserving line numbers!)
    {template, jsx_nodes} = JsxParser.extract(source, file)
    jsx_nodes = parse_jsx_code(jsx_nodes, source, file)

    # 2. Rewrite PascalCase component definitions (`def Name(...)` / `defcomponent Name(...)`)
    {rewritten, comp_names_set} = rewrite_component_defs(template)

    # 3. Parse Elixir AST via official `Code.string_to_quoted`
    ast =
      case Code.string_to_quoted(rewritten, file: file, columns: true) do
        {:ok, quoted} ->
          quoted

        {:error, {meta, err, token}} ->
          line = Keyword.get(meta, :line, 1)
          col = Keyword.get(meta, :column, 1)
          msg = format_syntax_error(err, token)
          raise CompileError, message: msg, file: file, line: line, column: col, offset: 0
      end

    if look = Keyword.get(opts, :inspect), do: look.(ast, jsx_nodes)

    # 4. Unwrap optional `defmodule Mod do ... end`
    {actual_mod, actual_ns, body_stmts} = unwrap_module(ast, module_name, namespace)

    # 5. Collect top-level declarations (components + server functions + imports/aliases) with attributes
    {decls, preamble_asts} = collect_declarations(body_stmts, comp_names_set, actual_ns, file)

    if actual_mod == module_name, do: refuse_same_module(file)
    refuse_same_names(decls, actual_ns, namespace, file)

    comp_map =
      decls
      |> Enum.filter(&(&1.kind == :component))
      |> Map.new(&{&1.name, &1.fqn})

    server_fn_map =
      decls
      |> Enum.filter(&(&1.kind == :function and &1.visibility == :def))
      |> Map.new(&{&1.name, &1.fqn})

    module_aliases = extract_module_aliases(preamble_asts)

    # What a component of this file needs to know about the others, and about the file's functions
    known = %{
      components: decls |> Enum.filter(&(&1.kind == :component)) |> Map.new(&{&1.name, describe_component(&1)}),
      functions: decls |> Enum.filter(&(&1.kind == :function)) |> Map.new(&{&1.name, if(&1.visibility == :def, do: :public, else: :private)})
    }

    # 6. Compile each declaration
    ClientEmitter.reset_server_calls()

    compiled_decls =
      Enum.map(decls, fn decl ->
        case decl.kind do
          :component -> compile_component(decl, jsx_nodes, comp_map, server_fn_map, module_aliases, known, source, file)
          :function -> compile_function(decl, jsx_nodes, comp_map, actual_mod)
        end
      end)

    components = Enum.filter(compiled_decls, &(&1.kind == :component))
    functions = Enum.filter(compiled_decls, &(&1.kind == :function))

    # 7. Emit runnable Elixir module source
    js_code =
      components
      |> Enum.map(& &1.js)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")

    calls = browser_calls(js_code, components)
    elixir_code = emit_elixir_module(actual_mod, actual_ns, file, preamble_asts, components, functions, calls)

    %CompiledFile{
      file: file,
      calls: calls,
      module_name: actual_mod,
      namespace: actual_ns,
      elixir_code: elixir_code,
      js_code: js_code,
      components: Enum.map(components, & &1.meta),
      server_functions: functions |> Enum.filter(&(&1.meta.visibility == :def)) |> Enum.uniq_by(&{&1.meta.name, length(&1.meta.params)}) |> Enum.map(& &1.meta),
      endpoints: functions |> Enum.filter(&(&1.meta.visibility == :def and &1.meta.route != nil)) |> Enum.map(& &1.meta),
      pages: Enum.filter(components, &(&1.meta.route != nil)) |> Enum.map(& &1.meta)
    }
  end

  @doc """
  The first steps of `compile_source/2` only: the file's markup, parsed, and its declarations, without compiling them.
  Returns `%{module, namespace, declarations, jsx_nodes, aliases}`; `declarations` are those of the compiler
  (`kind`, `name`, `fqn`, `params`, `head_ast`, `body`, `attrs`, `line`), `jsx_nodes` maps the `__LYN_JSX_n__`
  placeholders in their code to the parsed markup. Raises `CompileError` when the file can't be read.
  """
  def outline(source, opts \\ []) when is_binary(source) do
    file = Keyword.get(opts, :file, "<eval>.lynx")
    namespace = Keyword.get(opts, :namespace, "App.Ui")
    module_name = Keyword.get(opts, :module_name) || derive_module_name(namespace, file)

    {template, jsx_nodes} = JsxParser.extract(source, file)
    jsx_nodes = parse_jsx_code(jsx_nodes, source, file)
    {rewritten, comp_names_set} = rewrite_component_defs(template)

    ast =
      case Code.string_to_quoted(rewritten, file: file, columns: true) do
        {:ok, quoted} ->
          quoted

        {:error, {meta, err, token}} ->
          raise CompileError,
            message: format_syntax_error(err, token),
            file: file,
            line: Keyword.get(meta, :line, 1),
            column: Keyword.get(meta, :column, 1),
            offset: 0
      end

    {actual_mod, actual_ns, body_stmts} = unwrap_module(ast, module_name, namespace)
    {decls, preamble_asts} = collect_declarations(body_stmts, comp_names_set, actual_ns, file)

    %{module: actual_mod, namespace: actual_ns, declarations: decls, jsx_nodes: jsx_nodes, aliases: extract_module_aliases(preamble_asts)}
  end

  @doc "Compiles `.lynx` source and loads the generated module directly into the BEAM VM."
  def compile_and_load!(source, opts \\ []) do
    compiled = compile_source(source, opts)
    load_compiled!(compiled)
    compiled
  end

  @doc """
  What the Elixir compiler has against a compiled file, without starting to use it: mistakes, calls of functions that don't
  exist, and attributes that do nothing, as `[%{line, message}]`.
  """
  def diagnose(%CompiledFile{} = compiled), do: alone(compiled, fn -> diagnose_alone(compiled) end)

  defp diagnose_alone(%CompiledFile{elixir_code: code, file: file}) do
    Code.compiler_options(ignore_module_conflict: true)

    {result, diagnostics} =
      Code.with_diagnostics(fn ->
        try do
          Code.compile_string(code, file)
          :ok
        rescue
          e -> {:error, e}
        end
      end)

    found =
      for %{severity: severity, message: message, position: position} <- diagnostics,
          message = attribute_without_use(message) || message,
          severity == :error or message =~ ~r/\A\S+ is undefined|\A@/,
          do: %{line: if(is_tuple(position), do: elem(position, 0), else: position), message: message}

    case {result, found} do
      {{:error, e}, []} -> [%{line: Map.get(e, :line) || 1, message: Exception.message(e)}]
      _ -> Enum.uniq(found)
    end
  end

  # A misspelled `@auth` protects nothing, and Elixir takes it for an attribute of the app's own
  defp attribute_without_use(message) do
    with [_, name] <- Regex.run(~r/\A(?:undefined module attribute|module attribute) (@\w+[?!]?)(?:,| was set but never used)/, message) do
      "#{name} does nothing here: it isn't one of Lyn's attributes (#{Enum.map_join(@attributes, ", ", &"@#{&1}")}), and " <>
        if(message =~ ~r/\Aundefined/, do: "has no value", else: "nothing reads it")
    end
  end

  @doc """
  Compiles the Elixir code of a file and loads its modules. The compiler's warnings are printed, but for those that `expected?`
  answers true for (with their text): a module that the app's bootstrap file loads isn't missing where that file didn't run.
  """
  def load_compiled!(%CompiledFile{} = compiled, expected? \\ fn _ -> false end), do: alone(compiled, fn -> load_alone!(compiled, expected?) end)

  # Elixir refuses a module that another process is compiling: two requests after one change, or two installs, take turns
  defp alone(%CompiledFile{module_name: name}, fun), do: :global.trans({{__MODULE__, name}, self()}, fun, [node()])

  defp load_alone!(%CompiledFile{elixir_code: code, file: file}, expected?) do
    Code.compiler_options(ignore_module_conflict: true)

    # (Elixir says where an error is in what it reports, not in what it raises)
    {result, diagnostics} =
      Code.with_diagnostics(fn ->
        try do
          {:ok, Code.compile_string(code, file)}
        rescue
          e -> {:error, e, __STACKTRACE__}
        end
      end)

    for diagnostic <- diagnostics, diagnostic.severity == :error or not expected?.(diagnostic.message), do: Code.print_diagnostic(diagnostic)

    modules =
      case result do
        {:ok, modules} ->
          modules

        {:error, e, stack} ->
          case Enum.find(diagnostics, &(&1.severity == :error)) do
            nil ->
              reraise e, stack

            %{message: message, position: position} ->
              line = if is_tuple(position), do: elem(position, 0), else: position
              reraise %CompileError{message: message, file: file, line: line, column: 1, offset: 0}, stack
          end
      end

    Enum.each(modules, fn {mod, _bin} ->
      if function_exported?(mod, :__lyn_register__, 0) do
        mod.__lyn_register__()
      end
    end)

    modules
  end

  # Rewrites `def ComponentName(...)` / `defcomponent ComponentName(...)` to valid Elixir `def __lyn_comp_ComponentName(...)`
  defp rewrite_component_defs(src) do
    lines = String.split(src, "\n")

    {out_lines, comps} =
      Enum.map_reduce(lines, MapSet.new(), fn line, acc ->
        cond do
          m = Regex.run(~r/^(\s*)defcomponent\s+([A-Z][A-Za-z0-9_]*)\s*(\(.*)$/, line) ->
            [_, indent, name, rest] = m
            {"#{indent}def __lyn_comp_#{name}#{rest}", MapSet.put(acc, name)}

          m = Regex.run(~r/^(\s*)defcomponent\s+([A-Z][A-Za-z0-9_]*)\s+do\b(.*)$/, line) ->
            [_, indent, name, rest] = m
            {"#{indent}def __lyn_comp_#{name}() do#{rest}", MapSet.put(acc, name)}

          m = Regex.run(~r/^(\s*)def\s+([A-Z][A-Za-z0-9_]*)\s*(\(.*)$/, line) ->
            [_, indent, name, rest] = m
            {"#{indent}def __lyn_comp_#{name}#{rest}", MapSet.put(acc, name)}

          m = Regex.run(~r/^(\s*)def\s+([A-Z][A-Za-z0-9_]*)\s+do\b(.*)$/, line) ->
            [_, indent, name, rest] = m
            {"#{indent}def __lyn_comp_#{name}() do#{rest}", MapSet.put(acc, name)}

          true ->
            {line, acc}
        end
      end)

    {Enum.join(out_lines, "\n"), comps}
  end

  defp unwrap_module({:defmodule, _, [{:__aliases__, _, parts}, [do: body]]}, _default_mod, _default_ns) do
    mod = Enum.map_join(parts, ".", &Atom.to_string/1)
    ns = parts |> Enum.drop(-1) |> Enum.map_join(".", &Atom.to_string/1)
    ns = if ns == "", do: mod, else: ns
    {mod, ns, block_to_list(body)}
  end

  defp unwrap_module(ast, default_mod, default_ns) do
    {default_mod, default_ns, block_to_list(ast)}
  end

  defp block_to_list({:__block__, _, list}) when is_list(list), do: list
  defp block_to_list(nil), do: []
  defp block_to_list(single), do: [single]

  defp collect_declarations(stmts, comp_names_set, ns, file) do
    {decls, preambles, _pending_attrs} =
      Enum.reduce(stmts, {[], [], []}, fn stmt, {ds, pre, attrs} ->
        case stmt do
          {:@, _, [{attr_name, _, attr_args}]} when attr_name in @attributes ->
            {ds, pre, attrs ++ [{attr_name, attr_args || []}]}

          {def_kw, meta, [head, [do: body]]} when def_kw in [:def, :defp] ->
            {raw_name, params} = parse_def_head(head)
            raw_s = Atom.to_string(raw_name)
            line = Keyword.get(meta, :line, 1)

            {is_comp, clean_name} =
              cond do
                String.starts_with?(raw_s, "__lyn_comp_") ->
                  {true, String.replace_prefix(raw_s, "__lyn_comp_", "")}

                Enum.any?(attrs, fn {k, _} -> k == :component end) ->
                  {true, raw_s}

                MapSet.member?(comp_names_set, raw_s) ->
                  {true, raw_s}

                true ->
                  {false, raw_s}
              end

            parsed_attrs = parse_decl_attrs(attrs)
            fqn = if ns == "", do: clean_name, else: "#{ns}.#{clean_name}"

            decl = %{
              kind: if(is_comp, do: :component, else: :function),
              visibility: def_kw,
              name: clean_name,
              raw_name: raw_name,
              head_ast: head,
              fqn: fqn,
              params: params,
              body: body,
              attrs: parsed_attrs,
              line: line,
              file: file
            }

            {ds ++ [decl], pre, []}

          other ->
            {ds, pre ++ [other], attrs}
        end
      end)

    {decls, preambles}
  end

  defp parse_def_head({:when, _, [inner, _guard]}), do: parse_def_head(inner)

  defp parse_def_head({name, _, args}) when is_atom(name) do
    param_list =
      (args || [])
      |> Enum.map(&parse_param/1)

    {name, param_list}
  end

  defp parse_param({:\\, _, [inner, default_ast]}) do
    p = parse_param(inner)
    %{p | optional: true, default: eval_literal(default_ast), default_ast: default_ast}
  end

  defp parse_param({:"::", _, [{name, _, nil}, type_ast]}) when is_atom(name) do
    {type, nullable} = parse_type_ast(type_ast)
    %{name: Atom.to_string(name), type: type, nullable: nullable, optional: false, default: nil, default_ast: nil}
  end

  defp parse_param({name, _, nil}) when is_atom(name) do
    %{name: Atom.to_string(name), type: nil, nullable: true, optional: false, default: nil, default_ast: nil}
  end

  defp parse_param(_other) do
    %{name: "_arg", type: nil, nullable: true, optional: false, default: nil, default_ast: nil}
  end

  defp parse_type_ast({:|, _, [t, nil]}), do: {elem(parse_type_ast(t), 0), true}
  defp parse_type_ast({:|, _, [nil, t]}), do: {elem(parse_type_ast(t), 0), true}
  defp parse_type_ast({:__aliases__, _, parts}), do: {Enum.map_join(parts, ".", &Atom.to_string/1), false}
  defp parse_type_ast({t, _, nil}) when is_atom(t), do: {t, false}
  defp parse_type_ast(_), do: {:any, true}

  defp parse_decl_attrs(attrs) do
    Enum.reduce(
      attrs,
      %{route: nil, method: "GET", auth: nil, rate_limits: [], middlewares: [], permissions: [], admin: nil, service: nil},
      fn {k, args}, acc ->
        case k do
          :route ->
            case args do
              [path] when is_binary(path) ->
                %{acc | route: path, method: "GET"}

              [path, kw] when is_binary(path) and is_list(kw) ->
                m = Keyword.get(kw, :method, "GET") |> to_string() |> String.upcase()
                %{acc | route: path, method: m}

              _ ->
                acc
            end

          :auth ->
            auth_spec =
              case args do
                [] -> %{ability: nil, redirect: nil}
                [nil] -> %{ability: nil, redirect: nil}
                [ab] when is_binary(ab) -> %{ability: ab, redirect: nil}
                [kw] when is_list(kw) -> %{ability: Keyword.get(kw, :ability), redirect: Keyword.get(kw, :redirect)}
                _ -> %{ability: nil, redirect: nil}
              end

            %{acc | auth: auth_spec}

          :rate_limit ->
            rl =
              case args do
                [kw] when is_list(kw) ->
                  %{
                    max: Keyword.get(kw, :max, 60),
                    decay: Keyword.get(kw, :decay, Keyword.get(kw, :decay_seconds, 60)),
                    by: Keyword.get(kw, :by),
                    key: Keyword.get(kw, :key)
                  }

                [max_v, decay_v] ->
                  %{max: max_v, decay: decay_v, by: nil, key: nil}

                [max_v, decay_v, kw] when is_list(kw) ->
                  %{max: max_v, decay: decay_v, by: Keyword.get(kw, :by), key: Keyword.get(kw, :key)}

                _ ->
                  %{max: 60, decay: 60, by: nil, key: nil}
              end

            %{acc | rate_limits: acc.rate_limits ++ [rl]}

          :middleware ->
            mws =
              case args do
                [list] when is_list(list) -> Enum.map(list, &eval_module_or_val/1)
                [one] -> [eval_module_or_val(one)]
                _ -> []
              end

            %{acc | middlewares: acc.middlewares ++ mws}

          :permission ->
            perm =
              case args do
                [key] when is_binary(key) ->
                  %{key: key, label: "", group: "", description: "", fallback: "", enforce: true}

                [key, kw] when is_binary(key) and is_list(kw) ->
                  %{
                    key: key,
                    label: Keyword.get(kw, :label, ""),
                    group: Keyword.get(kw, :group, ""),
                    description: Keyword.get(kw, :description, ""),
                    fallback: Keyword.get(kw, :fallback, ""),
                    enforce: Keyword.get(kw, :enforce, true)
                  }

                _ ->
                  nil
              end

            if perm, do: %{acc | permissions: acc.permissions ++ [perm]}, else: acc

          :admin ->
            adm =
              case args do
                [] -> %{}
                [kw] when is_list(kw) -> Map.new(kw, fn {ak, av} -> {ak, eval_literal(av)} end)
                _ -> %{}
              end

            %{acc | admin: adm}

          :service ->
            case args do
              [svc] when is_binary(svc) -> %{acc | service: svc}
              _ -> acc
            end

          _ ->
            acc
        end
      end
    )
  end

  defp compile_function(decl, jsx_nodes, comp_map, mod_name) do
    body_code = emit_server_ast(decl.body, jsx_nodes, comp_map, nil)
    clean_head = strip_param_types(decl.head_ast) |> written()

    elixir_fn = """
      lyn_at_line(#{decl.line}, #{decl.visibility} #{clean_head} do
        #{body_code}
      end)
    """

    meta = %{
      fqn: decl.fqn,
      name: decl.name,
      visibility: decl.visibility,
      module: mod_name,
      params: Enum.map(decl.params, &Map.drop(&1, [:default_ast])),
      route: decl.attrs.route,
      method: decl.attrs.method,
      auth: decl.attrs.auth,
      rate_limits: decl.attrs.rate_limits,
      middlewares: decl.attrs.middlewares,
      permissions: decl.attrs.permissions,
      admin: decl.attrs.admin,
      service: decl.attrs.service,
      file: decl.file,
      line: decl.line
    }

    %{kind: :function, elixir_fn: elixir_fn, meta: meta}
  end

  defp strip_param_types({:when, meta, [inner, guard]}), do: {:when, meta, [strip_param_types(inner), guard]}

  defp strip_param_types({name, meta, args}) when is_atom(name) and is_list(args) do
    {name, meta, Enum.map(args, &strip_one_param_type/1)}
  end

  defp strip_param_types(other), do: other

  defp strip_one_param_type({:\\, meta, [inner, def_ast]}), do: {:\\, meta, [strip_one_param_type(inner), def_ast]}
  defp strip_one_param_type({:"::", _, [var, _type_ast]}), do: var
  defp strip_one_param_type(other), do: other

  # A component, or a function the browser can call, is known by its folder and its name: two of them would be one, the
  # one whose file was loaded last, for pages of both files
  defp refuse_same_names(decls, ns, folder_ns, file) do
    public = Enum.filter(decls, &(&1.kind == :component or &1.visibility == :def))
    components = Enum.filter(public, &(&1.kind == :component))

    for {name, [first, second | _]} <- Enum.group_by(components, & &1.name) do
      raise CompileError, message: "<#{name}> is already defined in this file, at line #{first.line}", file: file, line: second.line
    end

    if File.regular?(file) do
      others =
        for other <- file |> Path.dirname() |> SourceFile.pattern() |> Path.wildcard(),
            Path.expand(other) != Path.expand(file),
            {other_ns, names} = names_in(other),
            (other_ns || folder_ns) == ns,
            name <- names,
            into: %{},
            do: {name, other}

      for decl <- public, other = others[decl.name] do
        what = if decl.kind == :component, do: "<#{decl.name}>", else: "#{decl.name}()"
        hint = if decl.kind == :component, do: "Give one of them another name", else: "Give one of them another name, or make it private with defp"

        raise CompileError,
          message: "#{what} is also defined in #{Path.basename(other)}. Names are shared by the files of a folder, so one would replace the other. #{hint}",
          file: file,
          line: decl.line
      end
    end

    :ok
  end

  # `card.lynx` beside `card.lex`: both would be the module CardLynx
  defp refuse_same_module(file) do
    own = Path.basename(file)

    with true <- SourceFile.source?(file) and File.regular?(file),
         other when other != nil <-
           Enum.find(SourceFile.extensions(), &("#{SourceFile.name(file)}.#{&1}" != own and File.regular?("#{SourceFile.without_extension(file)}.#{&1}"))),
         other = "#{SourceFile.without_extension(file)}.#{other}",
         {nil, _names} <- names_in(other) do
      raise CompileError,
        message: "#{own} and #{Path.basename(other)} have the same name, so one would replace the other. Remove one, or give it another name",
        file: file,
        line: 1
    end

    :ok
  end

  # The namespace a file gives itself, if any, and the names it defines for others
  defp names_in(path) do
    case File.read(path) do
      {:ok, source} ->
        ns =
          case Regex.run(~r/^\s*defmodule\s+([A-Z][\w.]*)\s+do\b/m, source) do
            [_, mod] -> mod |> String.split(".") |> Enum.drop(-1) |> Enum.join(".") |> then(&if(&1 == "", do: mod, else: &1))
            nil -> nil
          end

        # (the definitions of the file itself: those inside a test's or a doc's string are further in)
        indent = if ns, do: "[ \\t]*", else: ""
        names = Regex.scan(Regex.compile!("^#{indent}(?:def|defcomponent)[ \\t]+([A-Za-z_]\\w*[?!]?)", "m"), source)
        {ns, names |> Enum.map(&List.last/1) |> Enum.uniq()}

      _ ->
        {nil, []}
    end
  end

  defp describe_component(decl) do
    {_, stateful} =
      Macro.prewalk(decl.body, false, fn
        {hook, _, args} = node, _ when hook in [:state, :use_state, :context, :live, :call] and is_list(args) -> {node, true}
        node, found -> {node, found}
      end)

    %{stateful: stateful, guarded: decl.attrs.permissions != [], params: decl.params, body: decl.body}
  end

  # The code in {...}, parsed once, at its own line
  defp parse_jsx_code(nodes, source, file) do
    Map.new(nodes, fn {id, el} -> {id, parse_element_code(el, source, file)} end)
  end

  defp parse_element_code(%Element{} = el, source, file) do
    parse = fn %Expr{code: code, offset: offset} = e ->
      {line, column} = CompileError.line_col(source, offset)
      %{e | ast: parse_code!(code, line, column, file)}
    end

    attributes =
      Enum.map(el.attributes, fn
        %Attribute{kind: :expr, value: %Expr{} = e} = a -> %{a | value: parse.(e)}
        a -> a
      end)

    children =
      Enum.map(el.children, fn
        %Element{} = c -> parse_element_code(c, source, file)
        %Expr{} = e -> parse.(e)
        c -> c
      end)

    %{el | attributes: attributes, children: children, line: source |> CompileError.line_col(el.offset) |> elem(0)}
  end

  defp parse_code!(code, line, column, file) do
    opts = [file: file, line: line, column: column, columns: true, emit_warnings: false]
    code = ClientEmitter.preprocess_js_arrows(code)

    with {:error, _} <- Code.string_to_quoted(code, opts),
         {:error, {meta, err, token}} <- code |> String.replace(~r/\/\*[\s\S]*?\*\//, " ") |> Code.string_to_quoted(opts) do
      raise CompileError,
        message: format_syntax_error(err, token),
        file: file,
        line: Keyword.get(meta, :line, line),
        column: Keyword.get(meta, :column, column)
    else
      {:ok, ast} -> ast
    end
  end

  defp compile_component(decl, jsx_nodes, comp_map, server_fn_map, module_aliases, known, raw_source, file) do
    compile_component!(decl, jsx_nodes, comp_map, server_fn_map, module_aliases, known, raw_source, file)
  rescue
    # (from where no line is known)
    e in CompileError ->
      known_line = if e.line in [nil, 1] and e.file in [nil, "<eval>"], do: decl.line, else: e.line
      reraise %{e | file: file, line: known_line}, __STACKTRACE__
  end

  defp compile_component!(decl, jsx_nodes, comp_map, server_fn_map, module_aliases, known, raw_source, file) do
    {body_stmts, return_ast} = decl.body |> block_to_list() |> split_return()
    param_names = Enum.map(decl.params, & &1.name)

    Flow.start(
      file: file,
      component: decl.name,
      line: decl.line,
      jsx_nodes: jsx_nodes,
      components: known.components,
      functions: known.functions,
      module_aliases: module_aliases,
      emit: &emit_server_ast(&1, jsx_nodes, comp_map, nil)
    )

    body = Flow.body(body_stmts, param_names)
    scope = body.scope

    lives =
      Enum.map(body.lives, fn %{var: var, args: args} ->
        init_ast = List.last(args)
        {rpc_fqn, rpc_args} = detect_live_rpc(init_ast, server_fn_map, module_aliases)
        channel = if length(args) == 2, do: hd(args)
        %{var: var, channel_ast: channel, init_ast: init_ast, rpc_fqn: rpc_fqn, rpc_args: rpc_args, line: line_of(init_ast)}
      end)

    analysis = %{lives: lives, calls: body.calls, scope: scope}

    interactive? =
      MapSet.size(body.states) > 0 or body.contexts != %{} or lives != [] or body.calls != [] or
        Flow.events?(return_ast, scope)

    ClientEmitter.reset_render_flags()

    ce_env = %{
      states: body.states,
      derived: %{},
      locals: MapSet.new(),
      local_handlers: MapSet.new(),
      calls: body.call_runs,
      server_fns: server_fn_map,
      module_aliases: module_aliases,
      pure_helpers: %{},
      components: comp_map,
      jsx_nodes: jsx_nodes,
      mode: :render,
      bound: MapSet.new(),
      inlining: MapSet.new()
    }

    # A function written in the component runs in the browser; the server keeps it when its own code calls it
    {fns, stmts} = body.items |> Enum.map(&elem(&1, 0)) |> Enum.split_with(&match?({:=, _, [{v, _, c}, {:fn, _, _}]} when is_atom(v) and is_atom(c), &1))
    server_fns = Flow.server_functions(fns, [return_ast | stmts])
    keep_fn? = &MapSet.member?(server_fns, &1)

    {server_body_lines, js_code, debug_js} =
      if interactive? do
        # Compile return JSX into a reactive island with element indices, events, texts, attrs, blocks!
        {server_ret_code, bindings} =
          compile_interactive_return(return_ast, jsx_nodes, comp_map, analysis, ce_env)

        # Page.title(), Page.head() and Page.redirect() that depend on state
        page_effects =
          Enum.map(Flow.page(body.page, "_title"), fn {kind, value} ->
            Flow.read(value)
            "{kind: #{JSON.encode!(kind)}, fn: (s, p) => (#{ClientEmitter.emit_ast(value, ce_env)})}"
          end)

        # Compile call() entries
        calls_js =
          Enum.map(body.calls, fn c ->
            vars_js = JSON.encode!(c.slots)
            lazy_js = if c.lazy, do: "true", else: "false"

            target_part =
              if c.is_fn do
                "fn: #{browser_handler(c.target_ast, scope, 1, ce_env, returns: true)}"
              else
                part = fn
                  _, nil -> ""
                  name, ast -> ", #{name}: (s, p) => (#{browser_value(ast, scope, 1, ce_env)})"
                end

                "url: (s, p) => (#{browser_value(c.target_ast, scope, 1, ce_env)})" <>
                  part.("method", c.method) <> part.("headers", c.headers_ast) <> part.("body", c.body_ast)
              end

            "{vars: #{vars_js}, lazy: #{lazy_js}, #{target_part}}"
          end)

        def_parts = []
        def_parts = if bindings.events != [], do: def_parts ++ ["events: [#{Enum.join(bindings.events, ", ")}]"], else: def_parts
        def_parts = if bindings.texts != [], do: def_parts ++ ["texts: {#{Enum.join(bindings.texts, ", ")}}"], else: def_parts
        def_parts = if bindings.attrs != [], do: def_parts ++ ["attrs: [#{Enum.join(bindings.attrs, ", ")}]"], else: def_parts
        def_parts = if bindings.blocks != [], do: def_parts ++ ["blocks: {#{Enum.join(bindings.blocks, ", ")}}"], else: def_parts
        def_parts = if bindings.handlers != [], do: def_parts ++ ["handlers: {#{Enum.join(bindings.handlers, ", ")}}"], else: def_parts
        def_parts = if body.contexts != %{}, do: def_parts ++ ["context: #{JSON.encode!(body.contexts)}"], else: def_parts
        def_parts = if lives != [], do: def_parts ++ ["live: true"], else: def_parts
        def_parts = if page_effects != [], do: def_parts ++ ["page: [#{Enum.join(page_effects, ", ")}]"], else: def_parts
        def_parts = if calls_js != [], do: def_parts ++ ["calls: [#{Enum.join(calls_js, ", ")}]"], else: def_parts
        def_parts = if ClientEmitter.take_nav_used?(), do: def_parts ++ ["nav: true"], else: def_parts

        # Hoist the component's own functions that handlers call (e.g. `execute_move.(tid, col_id, 0)`)
        hoisted_js =
          Enum.map(Flow.used_handlers(), fn {hname, fn_ast} ->
            {async?, params_js, body_js} = ClientEmitter.emit_hoisted_helper(fn_ast, ce_env)
            prefix = if async?, do: "async ", else: ""
            args_sig = if params_js == "", do: "s, p", else: "s, p, #{params_js}"
            "const __lh_#{hname} = #{prefix}(#{args_sig}) => { #{body_js} };"
          end)

        reg_js = "window.__lyn && window.__lyn.register(#{JSON.encode!(decl.fqn)}, {#{Enum.join(def_parts, ", ")}});"

        js =
          if hoisted_js != [] do
            "(() => { #{Enum.join(hoisted_js, " ")} #{reg_js} })();"
          else
            reg_js
          end

        dbg = SourceMap.debug_code(js, "#{Path.basename(file)}.#{decl.name}.js", raw_source, file)

        # What the browser gets besides the state: each value under the conditions it is read in
        sends = Flow.sends()

        send_line =
          "Lyn.Runtime.ComponentContext.send_reads(lyn_pe, #{sends.nodes}, #{sends.decisions}, #{sends.reads})"

        server_stmts = emit_component_server_stmts(body.items, analysis, jsx_nodes, comp_map, keep_fn?)

        # Silence unused-variable warnings for client-only state/call/param variables
        ignore_vars =
          (MapSet.to_list(body.states) ++
             Map.keys(body.call_runs) ++
             param_names ++
             for({{:=, _, [pat, rhs]}, _} <- body.items, not match?({:fn, _, _}, rhs), n <- Flow.pattern_vars(pat), do: n) ++
             for({_, copies} <- body.items, {_, key} <- copies, Flow.used?(key), do: Flow.server_name(key)) ++
             for(n <- param_names, Flow.used?(n), do: Flow.server_name(n)))
          |> Enum.uniq()
          |> Enum.reject(&(&1 in ["", "_"] or String.starts_with?(&1, "_")))

        ignore_line = if ignore_vars != [], do: "_ = {#{Enum.join(ignore_vars, ", ")}}", else: ""

        lines =
          [
            "Lyn.Runtime.ComponentContext.mark_interactive(lyn_pe)",
            if(Flow.used?("_title"), do: "#{Flow.server_name("_title")} = Lyn.Page.current_title()", else: ""),
            Enum.map_join(param_names, "\n    ", fn n -> if Flow.used?(n), do: "#{Flow.server_name(n)} = #{n}", else: "" end),
            server_stmts,
            ignore_line,
            send_line,
            server_ret_code
          ]
          |> Enum.reject(&(String.trim(&1) == ""))

        {lines, js, dbg}
      else
        server_stmts = emit_component_server_stmts(body.items, analysis, jsx_nodes, comp_map, keep_fn?)
        server_ret = emit_server_ast(return_ast, jsx_nodes, comp_map, nil)
        lines = [server_stmts, server_ret] |> Enum.reject(&(&1 == ""))
        {lines, "", ""}
      end

    # Unpack props map into parameter bindings
    param_bindings =
      Enum.map_join(decl.params, "\n    ", fn p ->
        cond do
          p.name == "children" ->
            "children = Map.get(lyn_props, \"children\", lyn_children)"

          p.optional ->
            "#{p.name} = Map.get(lyn_props, #{JSON.encode!(p.name)}, #{written(p.default_ast)})"

          true ->
            "#{p.name} = Map.get(lyn_props, #{JSON.encode!(p.name)})"
        end
      end)

    elixir_fn = """
      lyn_at_line(#{decl.line}, def __lyn_comp_#{decl.name}(lyn_props, lyn_children, lyn_pe) do
        _ = {lyn_props, lyn_children, lyn_pe}
        #{if lives != [], do: "Lyn.Live.page_cursor()"}
        #{param_bindings}
        #{Enum.join(server_body_lines, "\n    ")}
      end)
    """

    meta = %{
      fqn: decl.fqn,
      name: decl.name,
      interactive: interactive?,
      params: Enum.map(decl.params, &Map.drop(&1, [:default_ast])),
      route: decl.attrs.route,
      auth: decl.attrs.auth,
      rate_limits: decl.attrs.rate_limits,
      middlewares: decl.attrs.middlewares,
      permissions: decl.attrs.permissions,
      file: decl.file,
      line: decl.line
    }

    live_calls = for %{rpc_fqn: fqn, rpc_args: args} = live when is_binary(fqn) <- lives, do: {fqn, length(args), live.line}
    %{kind: :component, elixir_fn: elixir_fn, js: js_code, debug_js: debug_js, live_calls: live_calls, meta: meta}
  end

  # JavaScript for an expression the browser computes, read when `guard` holds
  defp browser_value(ast, scope, guard, ce_env) do
    v = Flow.value(ast, scope)
    Flow.read(v, guard)
    ClientEmitter.emit_ast(v, ce_env)
  end

  defp browser_handler(ast, scope, guard, ce_env, opts \\ []) do
    h = Flow.handler(ast, scope)
    Flow.read_handler(h, guard)
    ClientEmitter.emit_handler(h, ce_env, opts)
  end

  defp detect_live_rpc({fn_atom, _, args}, server_fn_map, _module_aliases) when is_atom(fn_atom) and is_list(args) do
    fname = Atom.to_string(fn_atom)

    case Map.get(server_fn_map, fname) do
      nil -> {nil, []}
      fqn -> {fqn, args}
    end
  end

  defp detect_live_rpc({{:., _, [{:__aliases__, _, mod_parts}, fn_atom]}, _, args}, _server_fn_map, module_aliases)
       when is_atom(fn_atom) and is_list(args) do
    mod_name = Enum.map_join(mod_parts, ".", &Atom.to_string/1)
    resolved = Map.get(module_aliases, mod_name, mod_name)
    {"#{resolved}.#{Atom.to_string(fn_atom)}", args}
  end

  defp detect_live_rpc(_, _, _), do: {nil, []}

  defp extract_module_aliases(preamble_asts) do
    Enum.reduce(preamble_asts, %{}, fn
      {:alias, _, [{:__aliases__, _, parts}]}, acc ->
        full = Enum.map_join(parts, ".", &Atom.to_string/1)
        short = parts |> List.last() |> Atom.to_string()
        Map.put(acc, short, full)

      {:alias, _, [{:__aliases__, _, parts}, opts]}, acc when is_list(opts) ->
        full = Enum.map_join(parts, ".", &Atom.to_string/1)

        short =
          case Keyword.get(opts, :as) do
            {:__aliases__, _, as_parts} -> Enum.map_join(as_parts, ".", &Atom.to_string/1)
            _ -> parts |> List.last() |> Atom.to_string()
          end

        Map.put(acc, short, full)

      _, acc ->
        acc
    end)
  end

  defp emit_component_server_stmts(items, analysis, jsx_nodes, comp_map, keep_fn?) do
    {lines, _call_i} =
      Enum.map_reduce(items, 0, fn {stmt, copies}, call_i ->
        case stmt do
          # `x = state(init)` -> `x = Lyn.Runtime.ComponentContext.state(lyn_pe, "x", init)`
          {:=, _, [{var, _, nil}, {hook, _, [init]}]} when is_atom(var) and hook in [:state, :use_state] ->
            vn = Atom.to_string(var)
            {"#{vn} = Lyn.Runtime.ComponentContext.state(lyn_pe, #{JSON.encode!(vn)}, #{emit_server_ast(init, jsx_nodes, comp_map, nil)})", call_i}

          # `x = context("key", def)`
          {:=, _, [{var, _, nil}, {:context, _, [key, def_ast]}]} when is_atom(var) and is_binary(key) ->
            vn = Atom.to_string(var)
            {"#{vn} = Lyn.Runtime.ComponentContext.context(lyn_pe, #{JSON.encode!(vn)}, #{JSON.encode!(key)}, #{emit_server_ast(def_ast, jsx_nodes, comp_map, nil)})", call_i}

          # `x = live(...)`
          {:=, _, [{var, _, nil}, {:live, _, live_args}]} when is_atom(var) and length(live_args) in [1, 2] ->
            vn = Atom.to_string(var)
            entry = Enum.find(analysis.lives, &(&1.var == vn))
            init_code = emit_server_ast(entry.init_ast, jsx_nodes, comp_map, nil)
            rpc_fqn_code = full_inspect(entry.rpc_fqn)
            rpc_args_code = "[#{Enum.map_join(entry.rpc_args, ", ", &emit_server_ast(&1, jsx_nodes, comp_map, nil))}]"

            code =
              if entry.channel_ast do
                ch_code = emit_server_ast(entry.channel_ast, jsx_nodes, comp_map, nil)
                "#{vn} = Lyn.Runtime.ComponentContext.live(lyn_pe, #{JSON.encode!(vn)}, #{ch_code}, #{init_code}, #{rpc_fqn_code}, #{rpc_args_code})"
              else
                "#{vn} = Lyn.Runtime.ComponentContext.live_auto(lyn_pe, #{JSON.encode!(vn)}, fn -> #{init_code} end, #{rpc_fqn_code}, #{rpc_args_code})"
              end

            {code, call_i}

          # `{...} = call(...)`
          {:=, _, [lhs, {:call, _, _}]} ->
            vars = Flow.call_slots(lhs)
            entry = Enum.at(analysis.calls, call_i) || hd(analysis.calls)
            init_code = if entry.initial_ast, do: emit_server_ast(entry.initial_ast, jsx_nodes, comp_map, nil), else: "nil"

            lhs_vars =
              0..5
              |> Enum.map(fn i -> Enum.at(vars, i) || "_lyn_c#{call_i}_#{i}" end)
              |> Enum.join(", ")

            {"{#{lhs_vars}} = Lyn.Runtime.ComponentContext.call_hook(lyn_pe, #{full_inspect(entry.slots)}, #{init_code})", call_i + 1}

          # Local handler `inc = fn -> ... end` -> blanked on server!
          {:=, _, [{var, _, nil}, {:fn, _, _}]} when is_atom(var) ->
            code = if keep_fn?.(Atom.to_string(var)), do: emit_server_ast(stmt, jsx_nodes, comp_map, nil), else: ""
            {code, call_i}

          other ->
            # Later code may give the name another value: what the browser gets is the value it had here
            kept = for {name, key} <- copies, Flow.used?(key), do: "#{Flow.server_name(key)} = #{name}"
            {Enum.join([emit_server_ast(other, jsx_nodes, comp_map, nil) | kept], "\n    "), call_i}
        end
      end)

    lines
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n    ")
  end

  # Compiles an interactive component's return JSX tree, emitting both server Elixir code
  # (with `data-pe-e`, `<!--pe:t:N-->`, `<!--pe:b:N-->`, `data-pe-h`) and JS binding definitions!
  defp compile_interactive_return(return_ast, jsx_nodes, comp_map, analysis, ce_env) do
    st = %{
      el_idx: 0,
      text_idx: 0,
      block_idx: 0,
      handler_idx: 0,
      events: [],
      texts: [],
      attrs: [],
      blocks: [],
      handlers: [],
      jsx_nodes: jsx_nodes,
      comp_map: comp_map,
      analysis: analysis,
      ce_env: ce_env,
      scope: analysis.scope,
      # when the code being read is on the page at all (see Flow)
      guard: 1
    }

    {code, st2} = emit_interactive_ast(return_ast, st)

    bindings = %{
      events: Enum.reverse(st2.events),
      texts: Enum.reverse(st2.texts),
      attrs: Enum.reverse(st2.attrs),
      blocks: Enum.reverse(st2.blocks),
      handlers: Enum.reverse(st2.handlers)
    }

    {code, bindings}
  end

  defp emit_interactive_ast(ast, st) do
    cond do
      el = Flow.jsx_of(ast) ->
        emit_interactive_jsx(el, st)

      not Flow.browser?(ast, st.scope) ->
        {emit_server_ast(ast, st.jsx_nodes, st.comp_map, nil), st}

      choice = server_choice(ast, st.scope) ->
        # Only the server decides: each branch is written as if it were there on its own, so components in it work
        emit_server_choice(choice, st)

      true ->
        emit_binding(ast, st)
    end
  end

  # `if admin do ... else ... end` with a condition that reads no state: {test, then, else}
  defp server_choice(ast, scope) do
    case ast do
      {:__block__, _, [one]} -> server_choice(one, scope)
      {:if, _, [test, blocks]} when is_list(blocks) -> decided(test, blocks[:do], blocks[:else], scope)
      {:unless, _, [test, blocks]} when is_list(blocks) -> decided(test, blocks[:else], blocks[:do], scope)
      {op, _, [test, then]} when op in [:and, :&&] -> if Flow.markup?(then, scope), do: decided(test, then, nil, scope)
      {:cond, m, [[do: [{:->, _, [[test], body]} | rest]]]} -> decided(test, body, if(rest != [], do: {:cond, m, [[do: rest]]}), scope)
      _ -> nil
    end
  end

  defp decided(test, then, otherwise, scope) do
    {_, assigns?} =
      Macro.prewalk(test, false, fn
        {:=, _, _} = n, _ -> {n, true}
        n, found -> {n, found}
      end)

    if not assigns? and not Flow.browser?(test, scope) and not Flow.markup?(test, scope), do: {test, then, otherwise}
  end

  defp emit_server_choice({test, then, otherwise}, st) do
    condition = Flow.condition(test, st.scope)
    {then_code, st2} = emit_interactive_ast(then, %{st | guard: Flow.both_hold(st.guard, condition)})
    {else_code, st3} = emit_interactive_ast(otherwise, %{st2 | guard: Flow.fails(st.guard, condition)})
    test_code = emit_server_ast(test, st.jsx_nodes, st.comp_map, nil)
    {"(if #{test_code}, do: (#{then_code}), else: (#{else_code}))", %{st3 | guard: st.guard}}
  end

  # A place whose content the browser computes again: text, or a block when it can be markup
  defp emit_binding(ast, st) do
    js = browser_value(ast, st.scope, st.guard, st.ce_env)

    if Flow.markup?(ast, st.scope) do
      bid = st.block_idx
      server_val = emit_server_ast(ast, st.jsx_nodes, st.comp_map, :in_block)
      st2 = %{st | block_idx: bid + 1, blocks: ["#{bid}: (s, p) => (#{js})" | st.blocks]}
      {"Lyn.Runtime.ComponentContext.reactive_block(lyn_pe, #{bid}, (#{server_val}))", st2}
    else
      tid = st.text_idx
      server_val = emit_server_ast(ast, st.jsx_nodes, st.comp_map, nil)
      st2 = %{st | text_idx: tid + 1, texts: ["#{tid}: (s, p) => (#{js})" | st.texts]}
      {"Lyn.Runtime.ComponentContext.reactive_text(lyn_pe, #{tid}, (#{server_val}))", st2}
    end
  end

  # What is inside permission="x" is on the page of those who have it
  defp permitted(nil, st), do: st

  defp permitted(%Attribute{kind: kind, value: v}, st) do
    perm = if kind == :string, do: v, else: v.ast
    %{st | guard: Flow.both_hold(st.guard, Flow.permission_condition(perm, st.scope))}
  end

  defp emit_interactive_jsx(%Element{is_fragment: true, children: children}, st) do
    {child_codes, st2} = Enum.map_reduce(children, st, &emit_interactive_child/2)
    {"Lyn.Runtime.Html.fragment([#{Enum.join(child_codes, ", ")}])", st2}
  end

  defp emit_interactive_jsx(%Element{tag: tag, is_component: true, attributes: attrs, children: children} = el, st) do
    stale = Enum.find(attrs, &(&1.kind == :expr and not Attribute.event_handler?(&1) and Flow.browser?(&1.value.ast, st.scope)))

    if stale do
      emit_component_again(el, st)
    else
      emit_component_once(tag, attrs, children, st)
    end
  end


  defp emit_interactive_jsx(%Element{tag: tag, is_component: false, attributes: attrs, children: children}, st) do
    perm_attr = Enum.find(attrs, &(&1.name == "permission"))
    non_perm_attrs = Enum.reject(attrs, &(&1.name == "permission"))
    outer = st.guard
    st = permitted(perm_attr, st)

    # Does this element have any events or reactive attributes?
    event_attrs = Enum.filter(non_perm_attrs, &Attribute.event_handler?/1)

    reactive_val_attrs =
      Enum.filter(non_perm_attrs, fn
        %Attribute{kind: :expr, value: %Expr{ast: ast}} = a ->
          not Attribute.event_handler?(a) and Flow.browser?(ast, st.scope)

        _ ->
          false
      end)

    needs_el_id? = event_attrs != [] or reactive_val_attrs != []

    {el_id, st2} =
      if needs_el_id? do
        {st.el_idx, %{st | el_idx: st.el_idx + 1}}
      else
        {nil, st}
      end

    # Register events & reactive attrs on this element
    {forwarded_handlers, st3} =
      Enum.reduce(event_attrs, {[], st2}, fn attr, {fwd, acc} ->
        ev = Attribute.event_name(attr)
        %Attribute{value: %Expr{ast: ast}} = attr

        # Check if this is a forwarded handler prop (e.g., onClick={on_advance})
        if fwd_name = Flow.prop_name(ast, acc.scope) do
          {fwd ++ [{fwd_name, ev}], acc}
        else
          # (what onMount's function gives is run when the element goes)
          h_js = browser_handler(ast, acc.scope, acc.guard, acc.ce_env, returns: ev == "mount")
          ev_entry = "{el: #{el_id}, event: #{JSON.encode!(ev)}, fn: #{h_js}}"
          {fwd, %{acc | events: [ev_entry | acc.events]}}
        end
      end)

    st4 =
      Enum.reduce(reactive_val_attrs, st3, fn attr, acc ->
        js_fn = browser_value(attr.value.ast, acc.scope, acc.guard, acc.ce_env)
        a_entry = "{el: #{el_id}, attr: #{JSON.encode!(attr.name)}, fn: (s, p) => (#{js_fn})}"
        %{acc | attrs: [a_entry | acc.attrs]}
      end)

    # Emit server-side attributes
    attr_tuples =
      non_perm_attrs
      |> Enum.reject(&Attribute.event_handler?/1)
      |> Enum.map(fn
        %Attribute{name: n, kind: :bool} -> "{#{JSON.encode!(n)}, true}"
        %Attribute{name: n, kind: :string, value: s} -> "{#{JSON.encode!(n)}, #{inspect(s)}}"
        %Attribute{name: n, kind: :expr, value: %Expr{ast: ast}} -> "{#{JSON.encode!(n)}, #{emit_server_ast(ast, st4.jsx_nodes, st4.comp_map, nil)}}"
      end)

    attr_tuples =
      if el_id != nil and (length(event_attrs) > length(forwarded_handlers) or reactive_val_attrs != []) do
        attr_tuples ++ ["{\"data-pe-e\", #{inspect(Integer.to_string(el_id))}}"]
      else
        attr_tuples
      end

    attr_tuples =
      if forwarded_handlers != [] do
        fwd_list = Enum.map_join(forwarded_handlers, ", ", fn {var, ev} -> "{#{var}, #{JSON.encode!(ev)}}" end)
        attr_tuples ++ ["{\"data-pe-h\", (case Lyn.Runtime.Handler.attribute([#{fwd_list}]) do \"\" -> nil; s -> s end)}"]
      else
        attr_tuples
      end

    {child_codes, st5} = Enum.map_reduce(children, st4, &emit_interactive_child/2)
    el_code = "Lyn.Runtime.Html.element(#{JSON.encode!(tag)}, [#{Enum.join(attr_tuples, ", ")}], [#{Enum.join(child_codes, ", ")}])"

    # If permission attribute is dynamic or static on an interactive element, wrap in server permission check
    wrapped = wrap_server_permission(perm_attr, el_code, st5.jsx_nodes, st5.comp_map)
    {wrapped, %{st5 | guard: outer}}
  end

  # A component whose props depend on state: the browser renders it again with them
  defp emit_component_again(el, st) do
    v = Flow.markup(el, st.scope)
    Flow.read(v, st.guard)
    bid = st.block_idx
    server_val = emit_static_server_jsx(el, st.jsx_nodes, st.comp_map, :in_block)
    block = "#{bid}: (s, p) => (#{ClientEmitter.emit_ast(v, st.ce_env)})"
    {"Lyn.Runtime.ComponentContext.reactive_block(lyn_pe, #{bid}, (#{server_val}))", %{st | block_idx: bid + 1, blocks: [block | st.blocks]}}
  end

  defp emit_component_once(tag, attrs, children, st) do
    fqn = Map.get(st.comp_map, tag, tag)
    perm_attr = Enum.find(attrs, &(&1.name == "permission"))
    outer = st.guard
    st = permitted(perm_attr, st)

    {prop_pairs, st2} =
      attrs
      |> Enum.reject(&(&1.name in ["key", "permission"]))
      |> Enum.map_reduce(st, fn attr, acc ->
        case attr do
          %Attribute{kind: :bool} ->
            {"#{JSON.encode!(attr.name)} => true", acc}

          %Attribute{kind: :string, value: s} ->
            {"#{JSON.encode!(attr.name)} => #{inspect(s)}", acc}

          %Attribute{kind: :expr, value: %Expr{ast: ast}} ->
            if Attribute.event_handler?(attr) do
              hid = acc.handler_idx
              h_js = browser_handler(ast, acc.scope, acc.guard, acc.ce_env)
              acc2 = %{acc | handler_idx: hid + 1, handlers: ["#{hid}: #{h_js}" | acc.handlers]}
              {"#{JSON.encode!(attr.name)} => Lyn.Runtime.ComponentContext.handler(lyn_pe, #{hid})", acc2}
            else
              code_s = emit_server_ast(ast, acc.jsx_nodes, acc.comp_map, nil)
              {"#{JSON.encode!(attr.name)} => #{code_s}", acc}
            end
        end
      end)

    {child_codes, st3} = Enum.map_reduce(children, st2, &emit_interactive_child/2)
    children_arg = if child_codes == [], do: "nil", else: "[#{Enum.join(child_codes, ", ")}]"
    # A child with state of its own takes over the markup inside it: what this component's state changes there would be lost
    kids = %Element{tag: "", is_fragment: true, children: children}
    opts = if children != [] and Flow.live_markup?(kids, st.scope), do: ", live_children: true", else: ""
    render_call = "Lyn.Runtime.ComponentRegistry.render(#{JSON.encode!(fqn)}, %{#{Enum.join(prop_pairs, ", ")}}, #{children_arg}#{opts})"

    wrapped = wrap_server_permission(perm_attr, render_call, st3.jsx_nodes, st3.comp_map)
    {wrapped, %{st3 | guard: outer}}
  end

  defp emit_interactive_child(%Text{value: v}, st), do: {full_inspect(v), st}

  defp emit_interactive_child(%Element{} = el, st), do: emit_interactive_jsx(el, st)

  defp emit_interactive_child(%Expr{ast: ast}, st), do: emit_interactive_ast(ast, st)

  # --- Server-side Elixir AST -> Elixir Code Emitter ---

  defp emit_server_ast(ast, jsx_nodes, comp_map, block_mode) do
    code = ast |> with_lines(nil) |> written()

    Regex.replace(~r/\b__LYN_JSX_(\d+)__\b/, code, fn _, id_str ->
      id = String.to_integer(id_str)
      node = Map.fetch!(jsx_nodes, id)
      emit_static_server_jsx(node, jsx_nodes, comp_map, block_mode)
    end)
  end

  # Macro.to_string, which loses the backslashes in the text of a string with an interpolation: "C:\\new \#{n}" got a
  # line break, and the \\#{x} of a text ran as code
  defp written(ast) do
    ast
    |> Macro.prewalk(fn
      {:<<>>, m, parts} = text -> if m[:lyn_raw] || not interpolated?(parts), do: text, else: {:<<>>, m, Enum.map(parts, &escaped/1)}
      # (sigils are kept as they were written, and names like :"a\#{n}" are right already)
      {f, m, [{:<<>>, tm, parts} | more]} = node when is_atom(f) -> if sigil?(f), do: {f, m, [{:<<>>, [lyn_raw: true] ++ tm, parts} | more]}, else: node
      {{:., _, [:erlang, _]} = f, m, [{:<<>>, tm, parts} | more]} -> {f, m, [{:<<>>, [lyn_raw: true] ++ tm, parts} | more]}
      other -> other
    end)
    |> Macro.to_string()
  end

  defp sigil?(name), do: name |> Atom.to_string() |> String.starts_with?("sigil_")

  defp interpolated?(parts) do
    Enum.any?(parts, &is_tuple/1) and Enum.all?(parts, &(is_binary(&1) or match?({:"::", _, [{{:., _, [Kernel, :to_string]}, _, [_]}, {:binary, _, _}]}, &1)))
  end

  # (characters that change the direction of writing, or end a line, are refused by Elixir as they are)
  @not_written ~w(2028 2029 202A 202B 202C 202D 202E 2066 2067 2068 2069)

  defp escaped(part) when is_binary(part) do
    part = part |> String.replace("\\", "\\\\") |> String.replace("\#{", "\\\#{")
    Enum.reduce(@not_written, part, fn code, part -> String.replace(part, <<String.to_integer(code, 16)::utf8>>, "\\u{#{code}}") end)
  end

  defp escaped(part), do: part

  # The code the server runs is written out again from what was parsed, so its lines aren't those of the .lynx file.
  # lyn_at_line(12, code) (Lyn.Runtime.Helpers) gives them back to Elixir, for its errors and stack traces: around
  # statements, the bodies of branches and functions, and arguments on a line of their own.
  defp with_lines(ast, cur) do
    case ast do
      {:__block__, m, stmts} when is_list(stmts) ->
        {:__block__, m, Enum.map(stmts, &with_lines(&1, cur))}

      {_, m, _} when is_list(m) ->
        line = m[:line]
        if line in [nil, cur], do: lines_inside(ast, cur), else: {:lyn_at_line, [], [line, lines_inside(ast, line)]}

      _ ->
        lines_inside(ast, cur)
    end
  end

  defp lines_inside(ast, cur) do
    go = &with_lines(&1, cur)

    case ast do
      {op, m, [left, right]} when op in [:=, :<-] -> {op, m, [left, go.(right)]}
      {:->, m, [head, body]} -> {:->, m, [head, go.(body)]}
      {:|>, m, [left, right]} -> {:|>, m, [go.(left), lines_inside(right, cur)]}
      {:fn, m, clauses} -> {:fn, m, Enum.map(clauses, &lines_inside(&1, cur))}
      {{:., _, [{:__aliases__, _, _}, _]} = f, m, args} -> {f, m, Enum.map(args, &argument_lines(&1, cur))}
      {:%{}, m, [{:|, um, [base, updates]}]} -> {:%{}, m, [{:|, um, [go.(base), argument_lines(updates, cur)]}]}
      {f, m, args} when f in [:%{}, :{}] -> {f, m, Enum.map(args, &argument_lines(&1, cur))}
      {op, m, [a, b]} when op in [:+, :-, :*, :/, :<>, :++, :&&, :||, :and, :or, :==, :!=, :>, :<, :>=, :<=] -> {op, m, [go.(a), go.(b)]}
      # if, case, cond, for, with, and macros of the app: only what is in their do ... end
      {f, m, args} when is_atom(f) and is_list(args) and args != [] -> {f, m, List.update_at(args, -1, &body_lines(&1, cur))}
      list when is_list(list) -> argument_lines(list, cur)
      _ -> ast
    end
  end

  defp argument_lines(arg, cur) do
    case arg do
      list when is_list(list) -> Enum.map(list, &argument_lines(&1, cur))
      {:|, m, [head, tail]} -> {:|, m, [with_lines(head, cur), with_lines(tail, cur)]}
      {k, v} -> {k, with_lines(v, cur)}
      other -> with_lines(other, cur)
    end
  end

  defp body_lines(blocks, cur) when is_list(blocks) and blocks != [] do
    if Keyword.keyword?(blocks) and Keyword.has_key?(blocks, :do) do
      Enum.map(blocks, fn
        {k, [{:->, _, _} | _] = clauses} -> {k, Enum.map(clauses, &lines_inside(&1, cur))}
        {k, body} when k in [:do, :else, :rescue, :after, :catch] -> {k, with_lines(body, cur)}
        pair -> pair
      end)
    else
      blocks
    end
  end

  defp body_lines(other, _cur), do: other

  defp emit_static_server_jsx(%Element{is_fragment: true, children: children}, jsx_nodes, comp_map, block_mode) do
    kids = Enum.map_join(children, ", ", &emit_static_child(&1, jsx_nodes, comp_map, block_mode))
    "Lyn.Runtime.Html.fragment([#{kids}])"
  end

  defp emit_static_server_jsx(%Element{tag: tag, is_component: true, attributes: attrs, children: children}, jsx_nodes, comp_map, block_mode) do
    fqn = Map.get(comp_map, tag, tag)
    perm_attr = Enum.find(attrs, &(&1.name == "permission"))

    props =
      attrs
      |> Enum.reject(&(&1.name in ["key", "permission"]))
      |> Enum.map_join(", ", fn
        %Attribute{name: n, kind: :bool} -> "#{JSON.encode!(n)} => true"
        %Attribute{name: n, kind: :string, value: s} -> "#{JSON.encode!(n)} => #{inspect(s)}"
        %Attribute{name: n, kind: :expr, value: %Expr{ast: c}} ->
          if Attribute.event_handler?(%Attribute{name: n}) do
            "#{JSON.encode!(n)} => nil"
          else
            "#{JSON.encode!(n)} => #{emit_server_ast(c, jsx_nodes, comp_map, block_mode)}"
          end
      end)

    kids = Enum.map_join(children, ", ", &emit_static_child(&1, jsx_nodes, comp_map, block_mode))
    children_arg = if kids == "", do: "nil", else: "[#{kids}]"
    opts_arg = if block_mode == :in_block, do: ", in_block: true", else: ""
    call_code = "Lyn.Runtime.ComponentRegistry.render(#{JSON.encode!(fqn)}, %{#{props}}, #{children_arg}#{opts_arg})"
    wrap_server_permission(perm_attr, call_code, jsx_nodes, comp_map)
  end

  defp emit_static_server_jsx(%Element{tag: tag, is_component: false, attributes: attrs, children: children}, jsx_nodes, comp_map, block_mode) do
    perm_attr = Enum.find(attrs, &(&1.name == "permission"))

    attr_tuples =
      attrs
      |> Enum.reject(&(&1.name == "permission" or Attribute.event_handler?(&1)))
      |> Enum.map_join(", ", fn
        %Attribute{name: n, kind: :bool} -> "{#{JSON.encode!(n)}, true}"
        %Attribute{name: n, kind: :string, value: s} -> "{#{JSON.encode!(n)}, #{inspect(s)}}"
        %Attribute{name: n, kind: :expr, value: %Expr{ast: c}} -> "{#{JSON.encode!(n)}, #{emit_server_ast(c, jsx_nodes, comp_map, block_mode)}}"
      end)

    kids = Enum.map_join(children, ", ", &emit_static_child(&1, jsx_nodes, comp_map, block_mode))
    el_code = "Lyn.Runtime.Html.element(#{JSON.encode!(tag)}, [#{attr_tuples}], [#{kids}])"
    wrap_server_permission(perm_attr, el_code, jsx_nodes, comp_map)
  end

  defp emit_static_child(%Text{value: v}, _jsx_nodes, _comp_map, _bm), do: full_inspect(v)
  defp emit_static_child(%Element{} = el, jsx_nodes, comp_map, bm), do: emit_static_server_jsx(el, jsx_nodes, comp_map, bm)
  defp emit_static_child(%Expr{ast: c}, jsx_nodes, comp_map, bm), do: emit_server_ast(c, jsx_nodes, comp_map, bm)

  defp wrap_server_permission(nil, code, _jsx_nodes, _comp_map), do: code

  defp wrap_server_permission(%Attribute{kind: :string, value: perm}, code, _jsx_nodes, _comp_map) do
    "(if Lyn.Permissions.allowed?(#{inspect(perm)}), do: #{code}, else: Lyn.Runtime.RawHtml.new(\"\"))"
  end

  defp wrap_server_permission(%Attribute{kind: :expr, value: %Expr{ast: c}}, code, jsx_nodes, comp_map) do
    pcode = emit_server_ast(c, jsx_nodes, comp_map, nil)
    "(if Lyn.Permissions.allowed?(#{pcode}), do: #{code}, else: Lyn.Runtime.RawHtml.new(\"\"))"
  end

  defp line_of({_, meta, _}) when is_list(meta), do: meta[:line]
  defp line_of(_), do: nil

  # The server functions the emitted JavaScript calls, and those live() reads again. Only these are open to RPC, so they
  # are read from the code itself. (In a string of the code, the quote after the parenthesis is escaped.)
  defp browser_calls(js_code, components) do
    in_code =
      ~r/window\.__lyn\.(?:callServer|serverValue)\(("(?:[^"\\]|\\.)*")/
      |> Regex.scan(js_code)
      |> MapSet.new(fn [_, name] -> JSON.decode!(name) end)

    called = Enum.filter(ClientEmitter.server_calls(), fn {name, _, _} -> name in in_code end)
    (called ++ Enum.flat_map(components, & &1.live_calls)) |> Enum.uniq() |> Enum.sort()
  end

  defp emit_elixir_module(mod_name, _ns, file, preambles, components, functions, calls) do
    preamble_code =
      Enum.map_join(preambles, "\n  ", fn
        {f, m, _} = ast when f != :alias and is_list(m) -> "lyn_at_line(#{m[:line] || 1}, #{written(ast)})"
        ast -> written(ast)
      end)
    comp_fns_code = Enum.map_join(components, "\n", & &1.elixir_fn)
    serv_fns_code = Enum.map_join(functions, "\n", & &1.elixir_fn)

    comp_regs =
      Enum.map_join(components, "\n    ", fn c ->
        m = c.meta

        """
        Lyn.Runtime.ComponentRegistry.register(#{full_inspect(m.fqn)}, %{
          fqn: #{full_inspect(m.fqn)},
          name: #{full_inspect(m.name)},
          module: __MODULE__,
          render_fn: &__MODULE__.__lyn_comp_#{m.name}/3,
          js: #{full_inspect(c.js)},
          debug_js: #{full_inspect(c.debug_js)},
          interactive: #{full_inspect(m.interactive)},
          params: #{full_inspect(m.params)},
          route: #{full_inspect(m.route)},
          auth: #{full_inspect(m.auth)},
          rate_limits: #{full_inspect(m.rate_limits)},
          middlewares: #{full_inspect(m.middlewares)},
          permissions: #{full_inspect(m.permissions)},
          file: #{full_inspect(m.file)},
          line: #{full_inspect(m.line)}
        })
        """
      end)

    fn_regs =
      functions
      |> Enum.filter(&(&1.meta.visibility == :def))
      |> Enum.uniq_by(&{&1.meta.name, length(&1.meta.params)})
      |> Enum.map_join("\n    ", fn f ->
        m = f.meta
        arity = length(m.params)

        """
        Lyn.Runtime.ServerRegistry.register(#{full_inspect(m.fqn)}, %{
          fqn: #{full_inspect(m.fqn)},
          name: #{full_inspect(m.name)},
          module: __MODULE__,
          handler: &__MODULE__.#{m.name}/#{arity},
          params: #{full_inspect(m.params)},
          route: #{full_inspect(m.route)},
          method: #{full_inspect(m.method)},
          auth: #{full_inspect(m.auth)},
          rate_limits: #{full_inspect(m.rate_limits)},
          middlewares: #{full_inspect(m.middlewares)},
          permissions: #{full_inspect(m.permissions)},
          admin: #{full_inspect(m.admin)},
          service: #{full_inspect(m.service)},
          file: #{full_inspect(m.file)},
          line: #{full_inspect(m.line)}
        })
        """
      end)

    """
    defmodule #{mod_name} do
      import Lyn.Runtime.Helpers, warn: false
      alias Lyn.{Auth, Cache, Context, Db, Live, Mail, Page, Permissions, Queue, Schedule, Storage}, warn: false
      alias Lyn.Db.{Query, Schema, Table}, warn: false
      alias Lyn.Http.{Request, Response, UploadedFile}, warn: false
      alias Lyn.Runtime.{Html, RawHtml, RpcError}, warn: false
      alias Lyn.Validation.Validator, warn: false
      #{preamble_code}

    #{serv_fns_code}
    #{comp_fns_code}

      def __lyn_register__ do
        #{comp_regs}
        #{fn_regs}
        Lyn.Runtime.ServerRegistry.register_calls(__MODULE__, #{full_inspect(file)}, #{full_inspect(calls)})
        :ok
      end
    end
    """
  end

  defp full_inspect(term) do
    inspect(term, limit: :infinity, printable_limit: :infinity)
  end

  defp split_return([]), do: {[], nil}
  defp split_return(list), do: {Enum.drop(list, -1), List.last(list)}

  defp eval_literal({:__aliases__, _, parts}), do: Module.concat(parts)
  defp eval_literal(lit) when is_binary(lit) or is_number(lit) or is_boolean(lit) or is_nil(lit) or is_atom(lit), do: lit
  defp eval_literal(list) when is_list(list), do: Enum.map(list, &eval_literal/1)
  defp eval_literal({k, v}), do: {eval_literal(k), eval_literal(v)}
  defp eval_literal({:%{}, _, pairs}), do: Map.new(pairs, fn {k, v} -> {eval_literal(k), eval_literal(v)} end)
  defp eval_literal(ast) do
    try do
      {val, _} = Code.eval_quoted(ast)
      val
    rescue
      _ -> nil
    end
  end

  defp eval_module_or_val({:__aliases__, _, parts}), do: Module.concat(parts)
  defp eval_module_or_val(other), do: eval_literal(other)

  defp derive_module_name(namespace, file) do
    base =
      file
      |> SourceFile.name()
      |> String.replace(~r/[^A-Za-z0-9_]+/, "_")
      |> Macro.camelize()

    base = if base == "" or not Regex.match?(~r/^[A-Z]/, base), do: "File#{base}", else: base
    # (with either extension, so that renaming a file changes nothing for those that call its functions)
    "#{namespace}.#{base}Lynx"
  end

  defp format_syntax_error(err, token) when is_binary(err), do: "#{err}#{token}"
  defp format_syntax_error({pre, post}, token), do: "#{pre}#{token}#{post}"
  defp format_syntax_error(other, token), do: "#{inspect(other)} #{inspect(token)}"
end
