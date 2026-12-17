defmodule Lyn.Compiler.CompiledFile do
  @moduledoc "Compilation output for a single `.lynx` file."

  defstruct file: nil,
            module_name: nil,
            namespace: nil,
            elixir_code: "",
            js_code: "",
            components: [],
            server_functions: [],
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

  alias Lyn.Compiler.{ClientEmitter, CompiledFile, CompileError, JsxParser, SourceMap}
  alias Lyn.Compiler.JsxAst.{Attribute, Element, Expr, Text}

  @doc "Compiles `.lynx` source string and returns `%CompiledFile{}`."
  def compile_source(source, opts \\ []) when is_binary(source) do
    file = Keyword.get(opts, :file, "<eval>.lynx")
    namespace = Keyword.get(opts, :namespace, "App.Ui")
    module_name = Keyword.get(opts, :module_name) || derive_module_name(namespace, file)

    # 1. Extract all JSX trees into __LYN_JSX_N__ placeholders (preserving line numbers!)
    {template, jsx_nodes} = JsxParser.extract(source, file)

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

    # 4. Unwrap optional `defmodule Mod do ... end`
    {actual_mod, actual_ns, body_stmts} = unwrap_module(ast, module_name, namespace)

    # 5. Collect top-level declarations (components + server functions + imports/aliases) with attributes
    {decls, preamble_asts} = collect_declarations(body_stmts, comp_names_set, actual_ns, file)

    comp_map =
      decls
      |> Enum.filter(&(&1.kind == :component))
      |> Map.new(&{&1.name, &1.fqn})

    server_fn_map =
      decls
      |> Enum.filter(&(&1.kind == :function and &1.visibility == :def))
      |> Map.new(&{&1.name, &1.fqn})

    module_aliases = extract_module_aliases(preamble_asts)

    # 6. Compile each declaration
    compiled_decls =
      Enum.map(decls, fn decl ->
        case decl.kind do
          :component -> compile_component(decl, jsx_nodes, comp_map, server_fn_map, module_aliases, source, file)
          :function -> compile_function(decl, jsx_nodes, comp_map, actual_mod)
        end
      end)

    components = Enum.filter(compiled_decls, &(&1.kind == :component))
    functions = Enum.filter(compiled_decls, &(&1.kind == :function))

    # 7. Emit runnable Elixir module source
    elixir_code = emit_elixir_module(actual_mod, actual_ns, file, preamble_asts, components, functions)

    js_code =
      components
      |> Enum.map(& &1.js)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")

    %CompiledFile{
      file: file,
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

  @doc "Compiles `.lynx` source and loads the generated module directly into the BEAM VM."
  def compile_and_load!(source, opts \\ []) do
    compiled = compile_source(source, opts)
    load_compiled!(compiled)
    compiled
  end

  def load_compiled!(%CompiledFile{elixir_code: code, file: file}) do
    Code.compiler_options(ignore_module_conflict: true)
    modules = Code.compile_string(code, file)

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
          {:@, _, [{attr_name, _, attr_args}]} when attr_name in [:route, :auth, :rate_limit, :middleware, :permission, :admin, :service, :component] ->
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
    clean_head = strip_param_types(decl.head_ast) |> Macro.to_string()

    elixir_fn = """
      #{decl.visibility} #{clean_head} do
        #{body_code}
      end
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

  defp compile_component(decl, jsx_nodes, comp_map, server_fn_map, module_aliases, raw_source, file) do
    stmts = block_to_list(decl.body)
    {body_stmts, return_ast} = split_return(stmts)
    param_names = Enum.map(decl.params, & &1.name) |> MapSet.new()

    # Analyze top-level reactivity declarations: state, context, live, call, local handlers, derived vars, reactive Page.*
    analysis = analyze_component_body(body_stmts, param_names, server_fn_map, module_aliases, jsx_nodes)

    interactive? =
      MapSet.size(analysis.states) > 0 or
        map_size(analysis.contexts) > 0 or
        length(analysis.lives) > 0 or
        length(analysis.calls) > 0 or
        has_jsx_events?(return_ast, jsx_nodes)

    ClientEmitter.reset_render_flags()

    ce_env = %{
      states: analysis.states,
      derived: analysis.derived,
      locals: MapSet.union(param_names, analysis.locals),
      local_handlers: MapSet.new(Map.keys(analysis.local_handlers)),
      calls: analysis.call_runs,
      server_fns: server_fn_map,
      module_aliases: module_aliases,
      pure_helpers: %{},
      components: comp_map,
      jsx_nodes: jsx_nodes,
      mode: :render,
      bound: MapSet.new(),
      inlining: MapSet.new()
    }

    # Build server-side body lines + JS bindings
    {server_body_lines, js_code, debug_js} =
      if interactive? do
        # Compile return JSX into a reactive island with element indices, events, texts, attrs, blocks!
        {server_ret_code, bindings} =
          compile_interactive_return(return_ast, jsx_nodes, comp_map, analysis, ce_env)

        # Reactive Page.* effects
        page_effects =
          Enum.map(analysis.reactive_page, fn {kind, arg_ast} ->
            "{kind: #{JSON.encode!(kind)}, fn: (s, p) => (#{ClientEmitter.emit_ast(arg_ast, ce_env)})}"
          end)

        # Compile call() entries
        calls_js =
          Enum.map(analysis.calls, fn c ->
            vars_js = JSON.encode!(c.slots)
            lazy_js = if c.lazy, do: "true", else: "false"

            target_part =
              if c.is_fn do
                "fn: #{ClientEmitter.emit_handler(c.target_ast, ce_env)}"
              else
                url_js = ClientEmitter.emit_ast(c.target_ast, ce_env)
                method_js = if c.method, do: ", method: (s, p) => (#{ClientEmitter.emit_ast(c.method, ce_env)})", else: ""
                headers_js = if c.headers_ast, do: ", headers: (s, p) => (#{ClientEmitter.emit_ast(c.headers_ast, ce_env)})", else: ""
                body_js = if c.body_ast, do: ", body: (s, p) => (#{ClientEmitter.emit_ast(c.body_ast, ce_env)})", else: ""
                "url: (s, p) => (#{url_js})#{method_js}#{headers_js}#{body_js}"
              end

            "{vars: #{vars_js}, lazy: #{lazy_js}, #{target_part}}"
          end)

        def_parts = []
        def_parts = if bindings.events != [], do: def_parts ++ ["events: [#{Enum.join(bindings.events, ", ")}]"], else: def_parts
        def_parts = if bindings.texts != [], do: def_parts ++ ["texts: {#{Enum.join(bindings.texts, ", ")}}"], else: def_parts
        def_parts = if bindings.attrs != [], do: def_parts ++ ["attrs: [#{Enum.join(bindings.attrs, ", ")}]"], else: def_parts
        def_parts = if bindings.blocks != [], do: def_parts ++ ["blocks: {#{Enum.join(bindings.blocks, ", ")}}"], else: def_parts
        def_parts = if bindings.handlers != [], do: def_parts ++ ["handlers: {#{Enum.join(bindings.handlers, ", ")}}"], else: def_parts
        def_parts = if map_size(analysis.contexts) > 0, do: def_parts ++ ["context: #{JSON.encode!(analysis.contexts)}"], else: def_parts
        def_parts = if analysis.lives != [], do: def_parts ++ ["live: true"], else: def_parts
        def_parts = if page_effects != [], do: def_parts ++ ["page: [#{Enum.join(page_effects, ", ")}]"], else: def_parts
        def_parts = if calls_js != [], do: def_parts ++ ["calls: [#{Enum.join(calls_js, ", ")}]"], else: def_parts
        def_parts = if ClientEmitter.take_nav_used?(), do: def_parts ++ ["nav: true"], else: def_parts

        # Hoist local helper closures so handlers can call them (e.g. `execute_move.(tid, col_id, 0)`)
        hoisted_js =
          analysis.local_handlers
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.map(fn {hname, fn_ast} ->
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

        # Emit server-side statements with state/context/live/call rewrites & local-handler stripping
        read_paths = ClientEmitter.take_read_paths()
        capture_names = MapSet.union(param_names, analysis.locals) |> MapSet.delete("children") |> MapSet.to_list()

        server_stmts =
          emit_component_server_stmts(body_stmts, analysis, jsx_nodes, comp_map, server_fn_map)

        capture_line =
          if capture_names != [] do
            pairs = Enum.map_join(capture_names, ", ", fn n -> "#{JSON.encode!(n)} => #{n}" end)
            "Lyn.Runtime.ComponentContext.capture_map(lyn_pe, %{#{pairs}})"
          else
            ""
          end

        send_only_line = "Lyn.Runtime.ComponentContext.send_only(lyn_pe, #{full_inspect(read_paths)})"

        # Silence unused-variable warnings for client-only state/call/param variables
        ignore_vars =
          (MapSet.to_list(analysis.states) ++
             Map.keys(analysis.call_runs) ++
             Map.keys(analysis.derived) ++
             MapSet.to_list(param_names))
          |> Enum.uniq()
          |> Enum.reject(&(&1 in ["", "_"] or String.starts_with?(&1, "_")))

        ignore_line =
          if ignore_vars != [] do
            "_ = {#{Enum.join(ignore_vars, ", ")}}"
          else
            ""
          end

        lines =
          [
            "Lyn.Runtime.ComponentContext.mark_interactive(lyn_pe)",
            server_stmts,
            ignore_line,
            capture_line,
            send_only_line,
            server_ret_code
          ]
          |> Enum.reject(&(&1 == ""))

        {lines, js, dbg}
      else
        server_stmts = emit_component_server_stmts(body_stmts, analysis, jsx_nodes, comp_map, server_fn_map)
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
            "#{p.name} = Map.get(lyn_props, #{JSON.encode!(p.name)}, #{Macro.to_string(p.default_ast)})"

          true ->
            "#{p.name} = Map.get(lyn_props, #{JSON.encode!(p.name)})"
        end
      end)

    elixir_fn = """
      def __lyn_comp_#{decl.name}(lyn_props, lyn_children, lyn_pe) do
        _ = {lyn_props, lyn_children, lyn_pe}
        #{param_bindings}
        #{Enum.join(server_body_lines, "\n    ")}
      end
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

    %{kind: :component, elixir_fn: elixir_fn, js: js_code, debug_js: debug_js, meta: meta}
  end

  defp analyze_component_body(stmts, param_names, server_fn_map, module_aliases, _jsx_nodes) do
    acc = %{
      states: MapSet.new(),
      contexts: %{},
      lives: [],
      calls: [],
      call_runs: %{},
      local_handlers: %{},
      derived: %{},
      locals: MapSet.new(),
      reactive_page: [],
      reactive_vars: MapSet.new()
    }

    Enum.reduce(stmts, acc, fn stmt, a ->
      case stmt do
        # `x = state(init)` / `x = use_state(init)`
        {:=, _, [{var, _, nil}, {hook, _, [_init]}]} when is_atom(var) and hook in [:state, :use_state] ->
          vn = Atom.to_string(var)
          %{a | states: MapSet.put(a.states, vn), reactive_vars: MapSet.put(a.reactive_vars, vn)}

        # `x = context("key", default)`
        {:=, _, [{var, _, nil}, {:context, _, [key, _def]}]} when is_atom(var) and is_binary(key) ->
          vn = Atom.to_string(var)

          %{
            a
            | states: MapSet.put(a.states, vn),
              contexts: Map.put(a.contexts, vn, key),
              reactive_vars: MapSet.put(a.reactive_vars, vn)
          }

        # `x = live(init)` or `x = live("ch", init)`
        {:=, _, [{var, _, nil}, {:live, _, live_args}]} when is_atom(var) and length(live_args) in [1, 2] ->
          vn = Atom.to_string(var)
          init_ast = List.last(live_args)
          {rpc_fqn, rpc_args} = detect_live_rpc(init_ast, server_fn_map, module_aliases)
          ch_ast = if length(live_args) == 2, do: hd(live_args), else: nil

          %{
            a
            | states: MapSet.put(a.states, vn),
              lives: a.lives ++ [%{var: vn, channel_ast: ch_ast, init_ast: init_ast, rpc_fqn: rpc_fqn, rpc_args: rpc_args}],
              reactive_vars: MapSet.put(a.reactive_vars, vn)
          }

        # `{data, status, error, loading, run, progress} = call(target, opts)` or `[...] = call(...)`
        {:=, _, [lhs, {:call, _, call_args}]} when is_list(call_args) and call_args != [] ->
          slot_vars = extract_call_slots(lhs)
          idx = length(a.calls)
          target_ast = hd(call_args)
          opts = if length(call_args) > 1 and is_list(Enum.at(call_args, 1)), do: Enum.at(call_args, 1), else: []
          is_fn = match?({:fn, _, _}, target_ast)

          slots =
            %{
              "data" => Enum.at(slot_vars, 0),
              "status" => Enum.at(slot_vars, 1),
              "error" => Enum.at(slot_vars, 2),
              "loading" => Enum.at(slot_vars, 3),
              "progress" => Enum.at(slot_vars, 5)
            }
            |> Enum.reject(fn {_, v} -> is_nil(v) or v == "_" end)
            |> Map.new()

          run_var = Enum.at(slot_vars, 4)

          state_names = Map.values(slots) |> MapSet.new()

          call_entry = %{
            idx: idx,
            slots: slots,
            run_var: run_var,
            target_ast: target_ast,
            is_fn: is_fn,
            initial_ast: Keyword.get(opts, :initial),
            method: Keyword.get(opts, :method),
            headers_ast: Keyword.get(opts, :headers),
            body_ast: Keyword.get(opts, :body),
            lazy: Keyword.get(opts, :lazy, false)
          }

          call_runs = if run_var && run_var != "_", do: Map.put(a.call_runs, run_var, idx), else: a.call_runs

          %{
            a
            | states: MapSet.union(a.states, state_names),
              reactive_vars: MapSet.union(a.reactive_vars, state_names),
              calls: a.calls ++ [call_entry],
              call_runs: call_runs
          }

        # Local handler `inc = fn -> ... end`
        {:=, _, [{var, _, nil}, {:fn, _, _} = fn_ast]} when is_atom(var) ->
          vn = Atom.to_string(var)
          %{a | local_handlers: Map.put(a.local_handlers, vn, fn_ast)}

        # Reactive Page.title / Page.head / Page.redirect
        {{:., _, [{:__aliases__, _, mod_parts}, pfn]}, _, [arg | _]}
        when mod_parts in [[:Page], [:Lyn, :Page]] and pfn in [:title, :head, :redirect] ->
          if references_any?(arg, a.reactive_vars) do
            %{a | reactive_page: a.reactive_page ++ [{Atom.to_string(pfn), arg}]}
          else
            a
          end

        # Derived state or server-captured local `x = expr`
        {:=, _, [{var, _, nil}, rhs]} when is_atom(var) ->
          vn = Atom.to_string(var)

          cond do
            vn == "_" or MapSet.member?(param_names, vn) ->
              a

            references_any?(rhs, a.reactive_vars) ->
              %{a | derived: Map.put(a.derived, vn, rhs), reactive_vars: MapSet.put(a.reactive_vars, vn)}

            true ->
              %{a | locals: MapSet.put(a.locals, vn)}
          end

        _ ->
          a
      end
    end)
  end

  defp extract_call_slots({:{}, _, list}), do: Enum.map(list, &slot_var_name/1)
  defp extract_call_slots({a, b}), do: [slot_var_name(a), slot_var_name(b)]
  defp extract_call_slots(list) when is_list(list), do: Enum.map(list, &slot_var_name/1)
  defp extract_call_slots(single), do: [slot_var_name(single)]

  defp slot_var_name({name, _, nil}) when is_atom(name), do: Atom.to_string(name)
  defp slot_var_name(_), do: nil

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

  defp emit_component_server_stmts(stmts, analysis, jsx_nodes, comp_map, _server_fn_map) do
    {lines, _call_i} =
      Enum.map_reduce(stmts, 0, fn stmt, call_i ->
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
            vars = extract_call_slots(lhs)
            entry = Enum.at(analysis.calls, call_i) || hd(analysis.calls)
            init_code = if entry.initial_ast, do: emit_server_ast(entry.initial_ast, jsx_nodes, comp_map, nil), else: "nil"

            lhs_vars =
              0..5
              |> Enum.map(fn i -> Enum.at(vars, i) || "_lyn_c#{call_i}_#{i}" end)
              |> Enum.join(", ")

            {"{#{lhs_vars}} = Lyn.Runtime.ComponentContext.call_hook(lyn_pe, #{full_inspect(entry.slots)}, #{init_code})", call_i + 1}

          # Local handler `inc = fn -> ... end` -> blanked on server!
          {:=, _, [{var, _, nil}, {:fn, _, _}]} when is_atom(var) ->
            vn = Atom.to_string(var)
            code = if Map.has_key?(analysis.local_handlers, vn), do: "", else: emit_server_ast(stmt, jsx_nodes, comp_map, nil)
            {code, call_i}

          other ->
            {emit_server_ast(other, jsx_nodes, comp_map, nil), call_i}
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
      ce_env: ce_env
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

  defp emit_interactive_ast({var_atom, _, nil}, st) when is_atom(var_atom) do
    name = Atom.to_string(var_atom)

    if String.starts_with?(name, "__LYN_JSX_") and String.ends_with?(name, "__") do
      id = name |> String.replace_prefix("__LYN_JSX_", "") |> String.replace_suffix("__", "") |> String.to_integer()
      node = Map.fetch!(st.jsx_nodes, id)
      emit_interactive_jsx(node, st)
    else
      {emit_server_ast({var_atom, [], nil}, st.jsx_nodes, st.comp_map, nil), st}
    end
  end

  defp emit_interactive_ast(other_ast, st) do
    # Return expression is conditional/dynamic (e.g., `if ok, do: <div/>, else: <span/>`) -> wrap whole return in reactive block!
    bid = st.block_idx
    js_block = ClientEmitter.emit_ast(other_ast, st.ce_env)
    server_inner = emit_server_ast(other_ast, st.jsx_nodes, st.comp_map, :in_block)
    st2 = %{st | block_idx: bid + 1, blocks: ["#{bid}: (s, p) => (#{js_block})" | st.blocks]}
    {"Lyn.Runtime.ComponentContext.reactive_block(lyn_pe, #{bid}, #{server_inner})", st2}
  end

  defp emit_interactive_jsx(%Element{is_fragment: true, children: children}, st) do
    {child_codes, st2} = Enum.map_reduce(children, st, &emit_interactive_child/2)
    {"Lyn.Runtime.Html.fragment([#{Enum.join(child_codes, ", ")}])", st2}
  end

  defp emit_interactive_jsx(%Element{tag: tag, is_component: true, attributes: attrs, children: children}, st) do
    fqn = Map.get(st.comp_map, tag, tag)
    perm_attr = Enum.find(attrs, &(&1.name == "permission"))

    {prop_pairs, st2} =
      attrs
      |> Enum.reject(&(&1.name in ["key", "permission"]))
      |> Enum.map_reduce(st, fn attr, acc ->
        case attr do
          %Attribute{kind: :bool} ->
            {"#{JSON.encode!(attr.name)} => true", acc}

          %Attribute{kind: :string, value: s} ->
            {"#{JSON.encode!(attr.name)} => #{inspect(s)}", acc}

          %Attribute{kind: :expr, value: %Expr{code: c}} ->
            if Attribute.event_handler?(attr) do
              hid = acc.handler_idx
              h_ast = resolve_handler_ast(c, acc.analysis)
              h_js = ClientEmitter.emit_handler(h_ast, acc.ce_env)
              acc2 = %{acc | handler_idx: hid + 1, handlers: ["#{hid}: #{h_js}" | acc.handlers]}
              {"#{JSON.encode!(attr.name)} => Lyn.Runtime.ComponentContext.handler(lyn_pe, #{hid})", acc2}
            else
              code_s = emit_server_expr_code(c, acc.jsx_nodes, acc.comp_map, nil)
              {"#{JSON.encode!(attr.name)} => #{code_s}", acc}
            end
        end
      end)

    {child_codes, st3} = Enum.map_reduce(children, st2, &emit_interactive_child/2)
    children_arg = if child_codes == [], do: "nil", else: "[#{Enum.join(child_codes, ", ")}]"
    render_call = "Lyn.Runtime.ComponentRegistry.render(#{JSON.encode!(fqn)}, %{#{Enum.join(prop_pairs, ", ")}}, #{children_arg})"

    wrapped = wrap_server_permission(perm_attr, render_call, st3.jsx_nodes, st3.comp_map)
    {wrapped, st3}
  end

  defp emit_interactive_jsx(%Element{tag: tag, is_component: false, attributes: attrs, children: children}, st) do
    perm_attr = Enum.find(attrs, &(&1.name == "permission"))
    non_perm_attrs = Enum.reject(attrs, &(&1.name == "permission"))

    # Does this element have any events or reactive attributes?
    event_attrs = Enum.filter(non_perm_attrs, &Attribute.event_handler?/1)

    reactive_val_attrs =
      Enum.filter(non_perm_attrs, fn
        %Attribute{kind: :expr, value: %Expr{code: c}} = a ->
          not Attribute.event_handler?(a) and expr_is_reactive?(c, st.analysis)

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
        %Attribute{value: %Expr{code: c}} = attr
        trimmed = String.trim(c)

        # Check if this is a forwarded handler prop (e.g., onClick={on_advance})
        if Regex.match?(~r/^[a-z_][A-Za-z0-9_]*\z/, trimmed) and
             not Map.has_key?(acc.analysis.local_handlers, trimmed) and
             not Map.has_key?(acc.analysis.call_runs, trimmed) do
          {fwd ++ [{trimmed, ev}], acc}
        else
          h_ast = resolve_handler_ast(c, acc.analysis)
          h_js = ClientEmitter.emit_handler(h_ast, acc.ce_env)
          ev_entry = "{el: #{el_id}, event: #{JSON.encode!(ev)}, fn: #{h_js}}"
          {fwd, %{acc | events: [ev_entry | acc.events]}}
        end
      end)

    st4 =
      Enum.reduce(reactive_val_attrs, st3, fn attr, acc ->
        js_fn = ClientEmitter.emit_render_expr(attr.value.code, acc.ce_env)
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
        %Attribute{name: n, kind: :expr, value: %Expr{code: c}} -> "{#{JSON.encode!(n)}, #{emit_server_expr_code(c, st4.jsx_nodes, st4.comp_map, nil)}}"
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
    {wrapped, st5}
  end

  defp emit_interactive_child(%Text{value: v}, st), do: {full_inspect(v), st}

  defp emit_interactive_child(%Element{} = el, st), do: emit_interactive_jsx(el, st)

  defp emit_interactive_child(%Expr{code: c, nested_jsx: nested}, st) do
    has_nested_jsx = map_size(nested) > 0

    nested_reactive? =
      has_nested_jsx and
        Enum.any?(Map.values(nested), &element_is_reactive?(&1, st.analysis, st.jsx_nodes))

    reactive? = expr_is_reactive?(c, st.analysis) or nested_reactive?

    cond do
      reactive? and has_nested_jsx ->
        bid = st.block_idx
        js_expr = ClientEmitter.emit_render_expr(c, st.ce_env)
        server_val = emit_server_expr_code(c, st.jsx_nodes, st.comp_map, :in_block)
        st2 = %{st | block_idx: bid + 1, blocks: ["#{bid}: (s, p) => (#{js_expr})" | st.blocks]}
        {"Lyn.Runtime.ComponentContext.reactive_block(lyn_pe, #{bid}, #{server_val})", st2}

      reactive? ->
        tid = st.text_idx
        js_expr = ClientEmitter.emit_render_expr(c, st.ce_env)
        server_val = emit_server_expr_code(c, st.jsx_nodes, st.comp_map, nil)
        st2 = %{st | text_idx: tid + 1, texts: ["#{tid}: (s, p) => (#{js_expr})" | st.texts]}
        {"Lyn.Runtime.ComponentContext.reactive_text(lyn_pe, #{tid}, #{server_val})", st2}

      true ->
        {emit_server_expr_code(c, st.jsx_nodes, st.comp_map, nil), st}
    end
  end

  defp element_is_reactive?(%Element{attributes: attrs, children: children}, analysis, jsx_nodes) do
    Enum.any?(attrs, fn
      %Attribute{kind: :expr, value: %Expr{code: c}} = a ->
        Attribute.event_handler?(a) or expr_is_reactive?(c, analysis)

      _ ->
        false
    end) or
      Enum.any?(children, fn
        %Element{} = c ->
          element_is_reactive?(c, analysis, jsx_nodes)

        %Expr{code: c, nested_jsx: n} ->
          expr_is_reactive?(c, analysis) or
            Enum.any?(Map.values(n), &element_is_reactive?(&1, analysis, jsx_nodes))

        _ ->
          false
      end)
  end

  defp resolve_handler_ast(code, analysis) do
    trimmed = String.trim(code)

    case Map.get(analysis.local_handlers, trimmed) do
      nil -> ClientEmitter.parse_expr!(code)
      fn_ast -> fn_ast
    end
  end

  defp expr_is_reactive?(code, analysis) do
    try do
      ast = ClientEmitter.parse_expr!(code)
      references_any?(ast, analysis.reactive_vars) or references_page_path?(ast)
    rescue
      _ -> false
    end
  end

  defp has_jsx_events?(ast, jsx_nodes) do
    found_ids =
      ast
      |> Macro.prewalk([], fn
        {var, _, nil} = node, acc when is_atom(var) ->
          s = Atom.to_string(var)

          if String.starts_with?(s, "__LYN_JSX_") and String.ends_with?(s, "__") do
            id = s |> String.replace_prefix("__LYN_JSX_", "") |> String.replace_suffix("__", "") |> String.to_integer()
            {node, [id | acc]}
          else
            {node, acc}
          end

        node, acc ->
          {node, acc}
      end)
      |> elem(1)

    Enum.any?(found_ids, fn id ->
      case Map.get(jsx_nodes, id) do
        nil -> false
        el -> element_has_events?(el, jsx_nodes)
      end
    end)
  end

  defp element_has_events?(%Element{attributes: attrs, children: children}, jsx_nodes) do
    Enum.any?(attrs, &Attribute.event_handler?/1) or
      Enum.any?(children, fn
        %Element{} = c -> element_has_events?(c, jsx_nodes)
        %Expr{nested_jsx: n} -> Enum.any?(Map.values(n), &element_has_events?(&1, jsx_nodes))
        _ -> false
      end)
  end

  # --- Server-side Elixir AST -> Elixir Code Emitter ---

  defp emit_server_expr_code(code, jsx_nodes, comp_map, block_mode) do
    case Code.string_to_quoted(ClientEmitter.preprocess_js_arrows(code)) do
      {:ok, ast} -> emit_server_ast(ast, jsx_nodes, comp_map, block_mode)
      {:error, _} -> "nil"
    end
  end

  defp emit_server_ast(ast, jsx_nodes, comp_map, block_mode) do
    code = Macro.to_string(ast)

    Regex.replace(~r/\b__LYN_JSX_(\d+)__\b/, code, fn _, id_str ->
      id = String.to_integer(id_str)
      node = Map.fetch!(jsx_nodes, id)
      emit_static_server_jsx(node, jsx_nodes, comp_map, block_mode)
    end)
  end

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
        %Attribute{name: n, kind: :expr, value: %Expr{code: c}} ->
          if Attribute.event_handler?(%Attribute{name: n}) do
            "#{JSON.encode!(n)} => nil"
          else
            "#{JSON.encode!(n)} => #{emit_server_expr_code(c, jsx_nodes, comp_map, block_mode)}"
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
        %Attribute{name: n, kind: :expr, value: %Expr{code: c}} -> "{#{JSON.encode!(n)}, #{emit_server_expr_code(c, jsx_nodes, comp_map, block_mode)}}"
      end)

    kids = Enum.map_join(children, ", ", &emit_static_child(&1, jsx_nodes, comp_map, block_mode))
    el_code = "Lyn.Runtime.Html.element(#{JSON.encode!(tag)}, [#{attr_tuples}], [#{kids}])"
    wrap_server_permission(perm_attr, el_code, jsx_nodes, comp_map)
  end

  defp emit_static_child(%Text{value: v}, _jsx_nodes, _comp_map, _bm), do: full_inspect(v)
  defp emit_static_child(%Element{} = el, jsx_nodes, comp_map, bm), do: emit_static_server_jsx(el, jsx_nodes, comp_map, bm)
  defp emit_static_child(%Expr{code: c}, jsx_nodes, comp_map, bm), do: emit_server_expr_code(c, jsx_nodes, comp_map, bm)

  defp wrap_server_permission(nil, code, _jsx_nodes, _comp_map), do: code

  defp wrap_server_permission(%Attribute{kind: :string, value: perm}, code, _jsx_nodes, _comp_map) do
    "(if Lyn.Permissions.allowed?(#{inspect(perm)}), do: #{code}, else: Lyn.Runtime.RawHtml.new(\"\"))"
  end

  defp wrap_server_permission(%Attribute{kind: :expr, value: %Expr{code: c}}, code, jsx_nodes, comp_map) do
    pcode = emit_server_expr_code(c, jsx_nodes, comp_map, nil)
    "(if Lyn.Permissions.allowed?(#{pcode}), do: #{code}, else: Lyn.Runtime.RawHtml.new(\"\"))"
  end

  defp emit_elixir_module(mod_name, _ns, _file, preambles, components, functions) do
    preamble_code = Enum.map_join(preambles, "\n  ", &Macro.to_string/1)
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
      alias Lyn.{Auth, Context, Db, Live, Mail, Page, Permissions, Queue, Schedule, Storage}, warn: false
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

  defp references_any?(ast, var_set) do
    if MapSet.size(var_set) == 0 do
      false
    else
      ast
      |> Macro.prewalk(false, fn
        {var, _, nil} = node, found when is_atom(var) ->
          {node, found or MapSet.member?(var_set, Atom.to_string(var))}

        node, found ->
          {node, found}
      end)
      |> elem(1)
    end
  end

  defp references_page_path?(ast) do
    ast
    |> Macro.prewalk(false, fn
      {{:., _, [{:__aliases__, _, parts}, :path]}, _, _} = node, found when parts in [[:Page], [:Lyn, :Page]] ->
        {node, true or found}

      node, found ->
        {node, found}
    end)
    |> elem(1)
  end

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
      |> Path.basename(".lynx")
      |> String.replace(~r/[^A-Za-z0-9_]+/, "_")
      |> Macro.camelize()

    base = if base == "" or not Regex.match?(~r/^[A-Z]/, base), do: "File#{base}", else: base
    "#{namespace}.#{base}Lynx"
  end

  defp format_syntax_error(err, token) when is_binary(err), do: "#{err}#{token}"
  defp format_syntax_error({pre, post}, token), do: "#{pre}#{token}#{post}"
  defp format_syntax_error(other, token), do: "#{inspect(other)} #{inspect(token)}"
end
