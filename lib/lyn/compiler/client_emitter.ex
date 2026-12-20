defmodule Lyn.Compiler.ClientEmitter do
  @moduledoc """
  Compiles Elixir AST expressions, statements, event handlers, derived expressions,
  and JSX trees to minimal browser JavaScript targeting `window.__lyn` / `window.__pe` / `__pe.php.*`.
  Supports Elixir pipes `|>`, `"\#{...}"` interpolation, `if`/`unless`/`case`/`cond`/`try`,
  `fn -> ... end`, JS arrows `() => ...`, `String.*`, `Enum.*`, `List.*`, `Map.*`,
  `navigate()`, `Page.*`, `is_allowed()`, `z_index*()`, `call()` `$run`, auto-`async`/`await`
  for server RPC calls, and H-26 prototype-pollution guards.
  """

  alias Lyn.Compiler.JsxAst.{Attribute, Element, Expr, Text}
  alias Lyn.Compiler.SourceMap

  @js_globals MapSet.new(~w(
    window document console Math Date JSON Array Object FormData File Blob URL
    URLSearchParams localStorage sessionStorage navigator location history
    setTimeout clearTimeout setInterval clearInterval requestAnimationFrame
    fetch parseInt parseFloat encodeURIComponent decodeURIComponent Number String Boolean
    Intl Promise RegExp Error alert confirm prompt CustomEvent Event
  ))

  @string_fns MapSet.new(~w(
    trim trim_leading trim_trailing upcase downcase capitalize length contains?
    starts_with? ends_with? split replace slice pad_leading pad_trailing reverse
    duplicate to_integer to_float first last at
  ))

  @enum_fns MapSet.new(~w(
    map filter reject reduce count any? all? empty? find find_index member? at
    take drop slice reverse sort sort_by uniq uniq_by join sum min max concat
    flat_map with_index each group_by chunk_every frequencies
  ))

  @list_fns MapSet.new(~w(first last flatten insert_at delete_at replace_at wrap))
  @map_fns MapSet.new(~w(get put delete merge keys values has_key? take drop update))

  @kernel_fns MapSet.new(~w(
    to_string length map_size elem hd tl abs round trunc floor ceil min max rem div
    is_nil is_binary is_integer is_float is_number is_boolean is_list is_map is_atom
    trim strtolower strtoupper strlen str_contains str_starts_with str_ends_with
    str_replace sprintf number_format json_encode json_decode rawurlencode escape_html
    slugify humanize z_index z_index_next z_index_current z_index_release is_allowed isAllowed
  ))

  @doc """
  Environment map passed to `emit_expr/2` and `emit_handler/2`:
  - `states`: MapSet of state variable names (string)
  - `derived`: %{name => quoted_ast}
  - `locals`: MapSet of server-captured local/prop names (string)
  - `calls`: %{run_var_name => call_idx}
  - `server_fns`: %{short_name => fqn}
  - `pure_helpers`: %{short_name => js_fn_key}
  - `components`: %{short_name => fqn}
  - `jsx_nodes`: %{id => %Element{}}
  - `mode`: :render | :handler | :helper
  - `bound`: MapSet of JS-local parameter/variable names in scope
  - `async_ref`: Agent/process key tracking whether handler used `await`
  """
  def kernel_fn?(name), do: MapSet.member?(@kernel_fns, name)
  def js_global?(name), do: MapSet.member?(@js_globals, name)

  @doc "Whether the browser has `mod.fun` of Elixir's standard library (see runtime/elixir.js)."
  def supports?("String", f), do: MapSet.member?(@string_fns, f)
  def supports?("Enum", f), do: MapSet.member?(@enum_fns, f)
  def supports?("List", f), do: MapSet.member?(@list_fns, f)
  def supports?("Map", f), do: MapSet.member?(@map_fns, f)
  def supports?("Integer", f), do: f == "to_string"
  def supports?("Float", f), do: f in ["round", "to_string"]
  def supports?("Exception", f), do: f == "message"
  def supports?("URI", f), do: f in ["encode_www_form", "encode_query"]
  def supports?(m, f) when m in ["Page", "Lyn.Page"], do: f in ["path", "title", "head", "redirect"]
  def supports?(m, f) when m in ["Permissions", "Lyn.Permissions"], do: f in ["allowed?", "allowed"]
  def supports?(m, _) when m in ["ZIndex", "Lyn.Ui.ZIndex"], do: true
  def supports?(_, _), do: nil

  @lyn_modules ~w(Auth Cache Context Db Live Mail Queue Schedule Storage)

  @doc """
  Whether browser code can call `mod.fun`: `:ok` when the browser has it, when it's one of the browser's own objects, or
  when it may be a server function of another .lynx file; `:no` for what only the server has.
  """
  def module_fn(mod, fun, arity, aliases) do
    known = supports?(mod, fun)

    cond do
      mod == "Enum" and fun == "reduce" and arity == 2 -> :no
      known == true -> :ok
      known == false -> :no
      Map.has_key?(aliases, mod) -> :ok
      mod in @lyn_modules -> :no
      elixir_module?(mod, fun, arity) -> :no
      true -> :ok
    end
  end

  defp elixir_module?(mod, fun, arity) do
    module = Module.concat([mod])
    ours = match?({:module, _}, Code.ensure_loaded(module)) and not function_exported?(module, :__lyn_register__, 0)
    # (Date and JSON are also objects of the browser)
    ours and (not js_global?(mod) or Enum.any?(module.module_info(:exports), fn {f, a} -> Atom.to_string(f) == fun and a == arity end))
  end

  def parse_expr!(code) when is_binary(code) do
    pre = preprocess_js_arrows(code)

    case Code.string_to_quoted(pre, columns: true) do
      {:ok, ast} ->
        ast

      {:error, {meta, err, token}} ->
        raise ArgumentError, "Syntax error in .lynx expression (#{inspect(meta)}): #{inspect(err)} #{inspect(token)}"
    end
  end

  @doc "Converts JS arrow shorthands `() => expr`, `(e) => expr`, `e => expr` into Elixir `fn ... -> ... end`."
  def preprocess_js_arrows(code) when is_binary(code) do
    trimmed = String.trim(code)

    cond do
      Regex.match?(~r/^\(\s*\)\s*=>\s*\{([\s\S]*)\}\z/, trimmed) ->
        [_, body] = Regex.run(~r/^\(\s*\)\s*=>\s*\{([\s\S]*)\}\z/, trimmed)
        "fn -> #{body} end"

      Regex.match?(~r/^\(\s*([A-Za-z_][A-Za-z0-9_,\s]*)\s*\)\s*=>\s*\{([\s\S]*)\}\z/, trimmed) ->
        [_, params, body] = Regex.run(~r/^\(\s*([A-Za-z_][A-Za-z0-9_,\s]*)\s*\)\s*=>\s*\{([\s\S]*)\}\z/, trimmed)
        "fn #{params} -> #{body} end"

      Regex.match?(~r/^\(\s*\)\s*=>\s*([\s\S]+)\z/, trimmed) ->
        [_, body] = Regex.run(~r/^\(\s*\)\s*=>\s*([\s\S]+)\z/, trimmed)
        "fn -> #{body} end"

      Regex.match?(~r/^\(\s*([A-Za-z_][A-Za-z0-9_,\s]*)\s*\)\s*=>\s*([\s\S]+)\z/, trimmed) ->
        [_, params, body] = Regex.run(~r/^\(\s*([A-Za-z_][A-Za-z0-9_,\s]*)\s*\)\s*=>\s*([\s\S]+)\z/, trimmed)
        "fn #{params} -> #{body} end"

      Regex.match?(~r/^([A-Za-z_][A-Za-z0-9_]*)\s*=>\s*\{([\s\S]*)\}\z/, trimmed) ->
        [_, param, body] = Regex.run(~r/^([A-Za-z_][A-Za-z0-9_]*)\s*=>\s*\{([\s\S]*)\}\z/, trimmed)
        "fn #{param} -> #{body} end"

      Regex.match?(~r/^([A-Za-z_][A-Za-z0-9_]*)\s*=>\s*([\s\S]+)\z/, trimmed) ->
        [_, param, body] = Regex.run(~r/^([A-Za-z_][A-Za-z0-9_]*)\s*=>\s*([\s\S]+)\z/, trimmed)
        "fn #{param} -> #{body} end"

      true ->
        code
    end
  end

  @doc "JavaScript for an event handler; with `returns: true` it gives its last value, as the function of a `call()` does."
  def emit_handler(code_or_ast, env, opts \\ []) do
    ast = if is_binary(code_or_ast), do: parse_expr!(code_or_ast), else: code_or_ast
    env = Map.merge(default_env(), env) |> Map.put(:mode, :handler)
    # (the markup a handler is written in doesn't wait for the server because the handler does)
    outer = Process.get(:lyn_ce_async, false)
    Process.put(:lyn_ce_async_fns, [])
    reset_flags()

    {param_names, body_ast} =
      case ast do
        {:fn, _, [{:->, _, [params, body]}]} ->
          {extract_param_names(params), body}

        # Bare call reference like `onClick={run}` or `onClick={increment}`
        {var_atom, _, nil} when is_atom(var_atom) ->
          vname = Atom.to_string(var_atom)

          if Map.has_key?(env.calls, vname) do
            {["e"], {:__lyn_call_run__, [], [Map.fetch!(env.calls, vname)]}}
          else
            {["e"], ast}
          end

        other ->
          {["e"], other}
      end

    ev_param = List.first(param_names) || "_e"
    bound = Enum.reduce(param_names, env.bound, &MapSet.put(&2, &1))
    env2 = %{env | bound: bound}

    body_js = if opts[:returns], do: emit_returning(body_ast, env2), else: emit_statements(body_ast, env2)
    is_async = Process.get(:lyn_ce_async, false)
    Process.put(:lyn_ce_async, outer)
    async_kw = if is_async, do: "async ", else: ""

    param_sig =
      case param_names do
        [] -> "(s, p, _e)"
        [one] -> "(s, p, #{js_id(one)})"
        [first | rest] -> "(s, p, #{js_id(first)}, #{Enum.map_join(rest, ", ", &js_id/1)})"
      end

    # Ensure ev_param is never unused warning
    _ = ev_param
    "#{async_kw}#{param_sig} => { #{body_js}#{SourceMap.end_mark()} }"
  end

  @doc """
  Emits a hoisted local helper closure `(s, p, ...params) => { ... }` returning `{async?, params_js, body_js}`. Like any
  Elixir function, it gives its last value.
  """
  def emit_hoisted_helper({:fn, _, [{:->, _, [params, body]}]}, env) do
    param_names = extract_param_names(params)
    bound = Enum.reduce(param_names, env.bound, &MapSet.put(&2, &1))
    env2 = %{env | mode: :handler, bound: bound}

    Process.put(:lyn_ce_async, false)
    body_js = emit_returning(body, env2)
    async? = Process.get(:lyn_ce_async, false)
    params_js = Enum.map_join(param_names, ", ", &js_id/1)
    {async?, params_js, body_js <> SourceMap.end_mark()}
  end

  def emit_render_expr(code_or_ast, env) do
    ast = if is_binary(code_or_ast), do: parse_expr!(code_or_ast), else: code_or_ast
    env = Map.merge(default_env(), env) |> Map.put(:mode, :render)
    emit_ast(ast, env)
  end

  def emit_jsx_element(%Element{is_fragment: true, children: children}, env) do
    child_js = Enum.map(children, &emit_jsx_child(&1, env)) |> Enum.reject(&(&1 == ""))
    "__pe.frag([#{Enum.join(child_js, ", ")}])"
  end

  def emit_jsx_element(%Element{tag: tag, is_component: true, attributes: attrs, children: children}, env) do
    perm_attr = Enum.find(attrs, &(&1.name == "permission"))
    key_attr = Enum.find(attrs, &(&1.name == "key"))

    props_entries =
      attrs
      |> Enum.reject(&(&1.name in ["key", "permission"]))
      |> Enum.map(fn attr ->
        v =
          case attr do
            %Attribute{kind: :bool} -> "true"
            %Attribute{kind: :string, value: s} -> JSON.encode!(s)
            %Attribute{kind: :expr, value: %Expr{} = e} ->
              if Attribute.event_handler?(attr) do
                emit_handler(code_of(e), env)
              else
                emit_expr(e, env)
              end
          end

        "#{JSON.encode!(attr.name)}: #{v}"
      end)

    child_js = Enum.map(children, &emit_jsx_child(&1, env)) |> Enum.reject(&(&1 == ""))

    props_entries =
      if child_js != [] do
        props_entries ++ ["\"children\": [#{Enum.join(child_js, ", ")}]"]
      else
        props_entries
      end

    props_entries =
      if key_attr do
        kv =
          case key_attr do
            %Attribute{kind: :string, value: s} -> JSON.encode!(s)
            %Attribute{kind: :expr, value: %Expr{code: c}} -> emit_render_expr(c, env)
            _ -> "null"
          end

        ["\"key\": #{kv}" | props_entries]
      else
        props_entries
      end

    fqn = Map.get(env.components, tag, tag)
    call_js = "__pe.c(__pe.fn[#{JSON.encode!(fqn)}] || #{JSON.encode!(fqn)}, {#{Enum.join(props_entries, ", ")}})"

    wrap_permission_js(perm_attr, call_js, env)
  end

  def emit_jsx_element(%Element{tag: tag, is_component: false, attributes: attrs, children: children}, env) do
    perm_attr = Enum.find(attrs, &(&1.name == "permission"))

    attr_entries =
      attrs
      |> Enum.reject(&(&1.name == "permission"))
      |> Enum.map(fn attr ->
        cond do
          Attribute.event_handler?(attr) ->
            "#{JSON.encode!(attr.name)}: #{emit_handler(code_of(attr.value), env, returns: attr.name == "onMount")}"

          attr.kind == :bool ->
            "#{JSON.encode!(attr.name)}: true"

          attr.kind == :string ->
            "#{JSON.encode!(attr.name)}: #{JSON.encode!(attr.value)}"

          attr.kind == :expr ->
            "#{JSON.encode!(attr.name)}: #{emit_expr(attr.value, env)}"
        end
      end)

    attrs_obj = if attr_entries == [], do: "null", else: "{#{Enum.join(attr_entries, ", ")}}"
    child_js = Enum.map(children, &emit_jsx_child(&1, env)) |> Enum.reject(&(&1 == ""))
    args = [JSON.encode!(tag), attrs_obj | child_js]
    el_js = "__pe.h(#{Enum.join(args, ", ")})"

    wrap_permission_js(perm_attr, el_js, env)
  end

  defp wrap_permission_js(nil, inner_js, _env), do: inner_js

  defp wrap_permission_js(%Attribute{kind: :string, value: perm}, inner_js, _env) do
    "(__pe.php.is_allowed(#{JSON.encode!(perm)}) ? #{inner_js} : null)"
  end

  defp wrap_permission_js(%Attribute{value: %Expr{resolved: true, ast: test}}, inner_js, env) do
    "(__pe.php.ex_truthy(#{emit_ast(test, env)}) ? #{inner_js} : null)"
  end

  defp wrap_permission_js(%Attribute{kind: :expr, value: %Expr{code: c}}, inner_js, env) do
    "(__pe.php.is_allowed(#{emit_render_expr(c, env)}) ? #{inner_js} : null)"
  end

  defp emit_jsx_child(%Text{value: v}, _env), do: JSON.encode!(v)
  defp emit_jsx_child(%Element{} = el, env), do: emit_jsx_element(el, env)
  defp emit_jsx_child(%Expr{} = e, env), do: emit_expr(e, env)

  # (the code is a string until it is parsed; a string that is parsed is a string)
  defp emit_expr(%Expr{ast: nil, code: code}, env), do: emit_render_expr(code, env)
  defp emit_expr(%Expr{ast: ast}, env), do: emit_ast(ast, %{env | mode: :render})

  defp code_of(%Expr{ast: nil, code: code}), do: code
  defp code_of(%Expr{ast: ast}), do: ast

  defp emit_statements({:__block__, _, stmts}, env) do
    {js_stmts, _env2} =
      Enum.map_reduce(stmts, env, fn stmt, cur_env ->
        emit_stmt(stmt, cur_env)
      end)

    Enum.join(js_stmts, "; ")
  end

  defp emit_statements(single, env) do
    {js, _} = emit_stmt(single, env)
    js
  end

  # The body of a function, whose last statement is its value
  defp emit_returning({:__block__, _, stmts}, env) when stmts != [] do
    {init, [last]} = Enum.split(stmts, -1)
    {js, env2} = Enum.map_reduce(init, env, &emit_stmt/2)
    Enum.join(js ++ [emit_returning(last, env2)], "; ")
  end

  defp emit_returning({:if, _, [test, blocks]}, env) do
    c = emit_ast(test, env)
    otherwise = Keyword.get(blocks, :else)
    "#{mark(test, env)}if (__pe.php.ex_truthy(#{c})) { #{emit_returning(Keyword.get(blocks, :do), env)} } else { #{emit_returning(otherwise, env)} }"
  end

  defp emit_returning({:__lyn_do__, _, [items, body]}, env) do
    {js, env2} = emit_items(items, env)
    "{ #{js}; #{emit_returning(body, env2)} }"
  end

  defp emit_returning({:=, _, [{var, _, nil}, _]} = stmt, env) when is_atom(var) do
    {js, env2} = emit_stmt(stmt, env)
    "#{js}; return #{emit_ast({var, [], nil}, env2)}"
  end

  defp emit_returning({kw, _, _} = stmt, env) when kw in [:=, :try, :unless, :__lyn_seq__], do: emit_statements(stmt, env)
  defp emit_returning(ast, env), do: "#{mark(ast, env)}return #{emit_ast(ast, env)}"

  # Where a statement of a handler is written, for debugging (see SourceMap): at its own line, or the first one known in it
  defp mark(ast, %{mode: :handler}) do
    {_, places} =
      Macro.prewalk(ast, [], fn
        {_, meta, _} = node, acc when is_list(meta) -> {node, if(meta[:line], do: [{meta[:line], meta[:column] || 1} | acc], else: acc)}
        node, acc -> {node, acc}
      end)

    case List.last(places) do
      nil ->
        SourceMap.end_mark()

      {line, _} ->
        SourceMap.mark(line, for({^line, column} <- places, do: column) |> Enum.min())
    end
  end

  defp mark(_, _), do: ""

  # What a __lyn_do__ starts with: values computed on their first use, or at once in a handler
  defp emit_items(items, env) do
    {js, env} =
      Enum.map_reduce(items, env, fn
        {:let, name, 0, v}, e -> {"let #{js_id(name)} = #{emit_ast(v, e)}", %{e | bound: MapSet.put(e.bound, name)}}
        {:let, name, _, v}, e -> {"const #{js_id(name)} = ((f, v) => () => (v || (v = [f()]))[0])(() => #{emit_ast(v, e)})", e}
        {:run, v}, e -> emit_stmt(v, e)
      end)

    {Enum.join(js, "; "), env}
  end

  # (() => { ... })(), or awaited when the code in it waits for the server
  defp emit_iife(fun) do
    outer = Process.get(:lyn_ce_async, false)
    Process.put(:lyn_ce_async, false)
    body = fun.()
    inner = Process.get(:lyn_ce_async, false)
    Process.put(:lyn_ce_async, outer or inner)
    if inner, do: "(await (async () => { #{body} })())", else: "((() => { #{body} })())"
  end

  defp emit_stmt({kind, _, _} = block, env) when kind in [:__lyn_seq__, :__lyn_do__, :__block__], do: emit_stmt1(block, env)

  defp emit_stmt(stmt, env) do
    {js, env2} = emit_stmt1(stmt, env)
    {mark(stmt, env) <> js, env2}
  end

  defp emit_stmt1({:__lyn_seq__, _, [stmts]}, env) do
    {js, env2} = Enum.map_reduce(stmts, env, &emit_stmt/2)
    {Enum.join(js, "; "), env2}
  end

  defp emit_stmt1({:__lyn_do__, _, [items, body]}, env) do
    {js, env2} = emit_items(items, env)
    {"{ #{js}; #{emit_statements(body, env2)} }", env}
  end

  defp emit_stmt1({:__block__, _, stmts}, env) when stmts != [], do: {"{ #{emit_statements({:__block__, [], stmts}, env)} }", env}

  defp emit_stmt1({:=, _, [{var, _, nil}, rhs]}, env) when is_atom(var) do
    name = Atom.to_string(var)
    rhs_js = emit_ast(rhs, env)

    if match?({:fn, _, _}, rhs) and async_fn?(rhs_js) do
      Process.put(:lyn_ce_async_fns, [name | Process.get(:lyn_ce_async_fns, [])])
    end

    cond do
      name == "_" ->
        {rhs_js, env}

      MapSet.member?(env.states, name) ->
        {"s[#{JSON.encode!(name)}] = #{rhs_js}", env}

      MapSet.member?(env.bound, name) ->
        {"#{js_id(name)} = #{rhs_js}", env}

      true ->
        {"let #{js_id(name)} = #{rhs_js}", %{env | bound: MapSet.put(env.bound, name)}}
    end
  end

  defp emit_stmt1({:=, _, [{{:., _, [target, attr]}, _, _}, rhs]}, env) when is_atom(attr) do
    attr_s = Atom.to_string(attr)

    if attr_s in ["__proto__", "constructor", "prototype"] do
      {"null", env}
    else
      t_js = emit_ast(target, env)
      rhs_js = emit_ast(rhs, env)
      {"#{t_js}.#{attr_s} = #{rhs_js}", env}
    end
  end

  defp emit_stmt1({:if, _, [cond_ast, blocks]}, env) do
    c_js = emit_ast(cond_ast, env)
    do_js = emit_statements(Keyword.get(blocks, :do), env)

    case Keyword.fetch(blocks, :else) do
      {:ok, else_ast} ->
        {"if (__pe.php.ex_truthy(#{c_js})) { #{do_js} } else { #{emit_statements(else_ast, env)} }", env}

      :error ->
        {"if (__pe.php.ex_truthy(#{c_js})) { #{do_js} }", env}
    end
  end

  defp emit_stmt1({:unless, _, [cond_ast, blocks]}, env) do
    c_js = emit_ast(cond_ast, env)
    do_js = emit_statements(Keyword.get(blocks, :do), env)
    {"if (!__pe.php.ex_truthy(#{c_js})) { #{do_js} }", env}
  end

  defp emit_stmt1({:try, _, [blocks]}, env) do
    do_js = emit_statements(Keyword.get(blocks, :do), env)

    catch_js =
      case Keyword.get(blocks, :rescue) do
        nil -> if Keyword.has_key?(blocks, :after), do: "", else: "catch (_err) {}"
        clauses -> "catch (_error) { #{emit_rescues(clauses, env)} }"
      end

    after_js =
      case Keyword.get(blocks, :after) do
        nil -> ""
        aft -> " finally { #{emit_statements(aft, env)} }"
      end

    {"try { #{do_js} } #{catch_js}#{after_js}", env}
  end

  defp emit_stmt1({:__lyn_match__, _, [test, pattern]}, env) do
    {"if (!__pe.php.ex_truthy(#{emit_ast(test, env)})) throw new Error(#{JSON.encode!("no match of right hand side value for " <> pattern)})", env}
  end

  defp emit_stmt1(expr, env) do
    {emit_ast(expr, env), env}
  end

  # Each clause of a rescue is tried in turn; what none of them takes goes on
  defp emit_rescues([], _env), do: "throw _error"

  defp emit_rescues([{:->, _, [[{var, _, nil} | rest], body]} | more], env) do
    name = Atom.to_string(var)
    run = "{ const #{js_id(name)} = _error; #{emit_statements(body, %{env | bound: MapSet.put(env.bound, name)})} }"

    if rest == [true] do
      "if (_error && _error.name === \"LynServerError\") #{run} else { #{emit_rescues(more, env)} }"
    else
      run
    end
  end

  # --- Core Elixir AST -> JavaScript Expression Emitter ---

  def emit_ast(nil, _env), do: "null"
  def emit_ast(true, _env), do: "true"
  def emit_ast(false, _env), do: "false"
  def emit_ast(n, _env) when is_integer(n) or is_float(n), do: to_string(n)
  def emit_ast(s, _env) when is_binary(s), do: JSON.encode!(s)
  def emit_ast(a, _env) when is_atom(a), do: JSON.encode!(Atom.to_string(a))

  # List literal (or keyword list!)
  def emit_ast(list, env) when is_list(list) do
    if keyword_list_ast?(list) do
      pairs = Enum.map(list, fn {k, v} -> "#{JSON.encode!(Atom.to_string(k))}: #{emit_ast(v, env)}" end)
      "({#{Enum.join(pairs, ", ")}})"
    else
      items = Enum.map(list, &emit_ast(&1, env))
      "[#{Enum.join(items, ", ")}]"
    end
  end

  # 2-tuple literal
  def emit_ast({a, b}, env), do: "[#{emit_ast(a, env)}, #{emit_ast(b, env)}]"

  # General tuple
  def emit_ast({:{}, _, elems}, env), do: "[#{Enum.map_join(elems, ", ", &emit_ast(&1, env))}]"

  # What Lyn.Compiler.Flow resolved: state, sent values and the server's decisions, names computed again where they are read
  def emit_ast({:__lyn_state__, _, [name]}, _env), do: "s[#{JSON.encode!(name)}]"
  def emit_ast({:__lyn_if__, _, [id]}, _env), do: "p[\"?#{id}\"]"
  def emit_ast({:__lyn_server__, _, [code]}, _env), do: "p[#{JSON.encode!(Lyn.Compiler.Flow.value_key(code))}]"
  def emit_ast({:__lyn_static__, _, [_, _, form]}, env), do: emit_ast(form, env)
  def emit_ast({:__lyn_derived__, _, [_, v]}, env), do: "(#{emit_ast(v, env)})"
  def emit_ast({:__lyn_let__, _, [name, _]}, _env), do: "#{js_id(name)}()"
  def emit_ast({:__lyn_js__, _, [name, _]}, _env), do: js_id(name)
  def emit_ast({:__lyn_jsx__, _, [el]}, env), do: emit_jsx_element(el, env)
  def emit_ast({:__lyn_fnref__, _, [name]}, _env), do: "((..._a) => __lh_#{name}(s, p, ..._a))"

  def emit_ast({:__lyn_local__, _, [name, path]}, _env) do
    Enum.reduce(path, "p[#{JSON.encode!(name)}]", fn key, js -> "__pe.php.ex_get(#{js}, #{JSON.encode!(key)})" end)
  end

  def emit_ast({:__lyn_do__, _, [items, body]}, env) do
    emit_iife(fn ->
      {js, env2} = emit_items(items, env)
      "#{js}; return #{emit_ast(body, env2)};"
    end)
  end

  def emit_ast({:__lyn_seq__, _, [_]} = seq, env) do
    emit_iife(fn -> seq |> emit_stmt(env) |> elem(0) end)
  end

  # A tuple or a list of a size, in a pattern
  def emit_ast({:__lyn_size__, _, [x, n]}, env), do: "((_v) => Array.isArray(_v) && _v.length === #{n})(#{emit_ast(x, env)})"
  def emit_ast({:__lyn_min_size__, _, [x, n]}, env), do: "((_v) => Array.isArray(_v) && _v.length >= #{n})(#{emit_ast(x, env)})"

  def emit_ast({:.., _, [a, b]}, env) do
    "((a, b) => Array.from({length: Math.abs(b - a) + 1}, (_, i) => (a <= b ? a + i : a - i)))(#{emit_ast(a, env)}, #{emit_ast(b, env)})"
  end

  def emit_ast({:hd, _, [x]}, env), do: "__pe.php.list_first(#{emit_ast(x, env)})"
  def emit_ast({:tl, _, [x]}, env), do: "__pe.php.enum_drop(#{emit_ast(x, env)}, 1)"

  # Embedded JSX placeholder
  def emit_ast({var_atom, _, nil}, env) when is_atom(var_atom) do
    name = Atom.to_string(var_atom)

    cond do
      String.starts_with?(name, "__LYN_JSX_") and String.ends_with?(name, "__") ->
        id_str = name |> String.replace_prefix("__LYN_JSX_", "") |> String.replace_suffix("__", "")
        id = String.to_integer(id_str)
        node = Map.fetch!(env.jsx_nodes, id)
        emit_jsx_element(node, env)

      MapSet.member?(env.bound, name) ->
        js_id(name)

      MapSet.member?(env.states, name) ->
        "s[#{JSON.encode!(name)}]"

      Map.has_key?(env.derived, name) ->
        if MapSet.member?(env.inlining, name) do
          "null"
        else
          env2 = %{env | inlining: MapSet.put(env.inlining, name)}
          "(#{emit_ast(Map.fetch!(env.derived, name), env2)})"
        end

      Map.has_key?(env.calls, name) ->
        idx = Map.fetch!(env.calls, name)
        "((..._a) => s.__call(#{idx}, ..._a))"

      MapSet.member?(env.locals, name) ->
        record_read_path(name)
        "p[#{JSON.encode!(name)}]"

      MapSet.member?(@js_globals, name) ->
        name

      true ->
        js_id(name)
    end
  end

  # String interpolation `"Hello, #{name}!"`
  def emit_ast({:<<>>, _, parts}, env) do
    pieces =
      Enum.map(parts, fn
        s when is_binary(s) ->
          JSON.encode!(s)

        {:"::", _, [{{:., _, [Kernel, :to_string]}, _, [inner]}, {:binary, _, nil}]} ->
          "__pe.php.to_string(#{emit_ast(inner, env)})"

        {:"::", _, [inner, {:binary, _, nil}]} ->
          "__pe.php.to_string(#{emit_ast(inner, env)})"

        other ->
          "__pe.php.to_string(#{emit_ast(other, env)})"
      end)

    case pieces do
      [] -> "\"\""
      [one] -> one
      many -> "(#{Enum.join(many, " + ")})"
    end
  end

  # Pipe operator `a |> f(b)` -> desugar into `f(a, b)`!
  def emit_ast({:|>, _, [left, right]}, env) do
    desugared =
      case right do
        {fun, meta, args} when is_list(args) -> {fun, meta, [left | args]}
        {fun, meta, nil} -> {fun, meta, [left]}
        other -> other
      end

    emit_ast(desugared, env)
  end

  # Map update `%{map | k: v}`
  def emit_ast({:%{}, _, [{:|, _, [base, updates]}]}, env) do
    patch_js = emit_map_pairs(updates, env)
    "__pe.php.ex_map_update(#{emit_ast(base, env)}, #{patch_js})"
  end

  # Map literal `%{a: 1, "b" => 2}`
  def emit_ast({:%{}, _, pairs}, env) do
    emit_map_pairs(pairs, env)
  end

  # Bracket access `map["key"]` or `list[0]`
  def emit_ast({{:., _, [Access, :get]}, _, [obj, key]}, env) do
    maybe_record_nested_read(obj, key, env)
    "__pe.php.ex_get(#{emit_ast(obj, env)}, #{emit_ast(key, env)})"
  end

  # Internal call() runner
  def emit_ast({:__lyn_call_run__, _, [idx]}, _env) do
    "s.__call(#{idx})"
  end

  # Operators
  def emit_ast({:<>, _, [a, b]}, env), do: "__pe.php.ex_concat(#{emit_ast(a, env)}, #{emit_ast(b, env)})"
  def emit_ast({:++, _, [a, b]}, env), do: "__pe.php.ex_list_concat(#{emit_ast(a, env)}, #{emit_ast(b, env)})"
  def emit_ast({:--, _, [a, b]}, env), do: "__pe.php.ex_list_sub(#{emit_ast(a, env)}, #{emit_ast(b, env)})"
  def emit_ast({:in, _, [a, b]}, env), do: "__pe.php.ex_in(#{emit_ast(a, env)}, #{emit_ast(b, env)})"

  def emit_ast({op, _, [a, b]}, env) when op in [:+, :-, :*, :/] do
    "(#{emit_ast(a, env)} #{op} #{emit_ast(b, env)})"
  end

  def emit_ast({:-, _, [a]}, env), do: "(-(#{emit_ast(a, env)}))"
  def emit_ast({:+, _, [a]}, env), do: "(+(#{emit_ast(a, env)}))"

  def emit_ast({op, _, [a, b]}, env) when op in [:<, :<=, :>, :>=] do
    "(#{emit_ast(a, env)} #{op} #{emit_ast(b, env)})"
  end

  def emit_ast({op, _, [a, b]}, env) when op in [:==, :===] do
    same_js(a, b, env)
  end

  def emit_ast({op, _, [a, b]}, env) when op in [:!=, :!==] do
    "!" <> same_js(a, b, env)
  end

  # a && b is a itself when a is nil or false
  def emit_ast({op, _, [a, b]}, env) when op in [:and, :&&] do
    a_js = emit_ast(a, env)

    cond do
      yes_no?(a) -> "(__pe.php.ex_truthy(#{a_js}) ? #{emit_ast(b, env)} : false)"
      match?({:__lyn_if__, _, _}, a) or match?({:__lyn_state__, _, _}, a) -> "(__pe.php.ex_truthy(#{a_js}) ? #{emit_ast(b, env)} : #{a_js})"
      true -> pick_js("_v", emit_ast(b, env), "_v", a_js)
    end
  end

  def emit_ast({op, _, [a, b]}, env) when op in [:or, :||] do
    pick_js("_v", "_v", emit_ast(b, env), emit_ast(a, env))
  end

  def emit_ast({op, _, [a]}, env) when op in [:not, :!] do
    "(!__pe.php.ex_truthy(#{emit_ast(a, env)}))"
  end

  # Inline `if` expression
  def emit_ast({:if, _, [cond_ast, blocks]}, env) do
    c = emit_ast(cond_ast, env)
    t = emit_ast(Keyword.get(blocks, :do), env)
    f = if Keyword.has_key?(blocks, :else), do: emit_ast(Keyword.get(blocks, :else), env), else: "null"
    "(__pe.php.ex_truthy(#{c}) ? #{t} : #{f})"
  end

  def emit_ast({:unless, _, [cond_ast, blocks]}, env) do
    c = emit_ast(cond_ast, env)
    t = emit_ast(Keyword.get(blocks, :do), env)
    f = if Keyword.has_key?(blocks, :else), do: emit_ast(Keyword.get(blocks, :else), env), else: "null"
    "(!__pe.php.ex_truthy(#{c}) ? #{t} : #{f})"
  end

  # `cond do ... end`
  def emit_ast({:cond, _, [[do: clauses]]}, env) do
    emit_cond_clauses(clauses, env)
  end

  # `case expr do ... end`
  def emit_ast({:case, _, [subj, [do: clauses]]}, env) do
    s_js = emit_ast(subj, env)
    chain = emit_case_clauses(clauses, "_cv", env)
    "((_cv) => #{chain})(#{s_js})"
  end

  # Anonymous function `fn x -> ... end`
  def emit_ast({:fn, _, [{:->, _, [params, body]}]}, env) do
    pnames = extract_param_names(params)
    bound = Enum.reduce(pnames, env.bound, &MapSet.put(&2, &1))
    env2 = %{env | bound: bound}
    ps = Enum.map_join(pnames, ", ", &js_id/1)

    outer = Process.get(:lyn_ce_async, false)
    Process.put(:lyn_ce_async, false)

    js =
      case body do
        {:__lyn_do__, _, _} -> "(#{ps}) => #{emit_returning(body, env2)}"
        {:__block__, _, [_, _ | _]} -> "(#{ps}) => { #{emit_returning(body, env2)}; }"
        _ -> "(#{ps}) => (#{mark(body, env2)}#{emit_ast(body, env2)})"
      end

    # A function that waits for the server is async itself; what is around it isn't because of it
    async = if Process.get(:lyn_ce_async, false), do: "async ", else: ""
    Process.put(:lyn_ce_async, outer)
    "(#{async}#{js})"
  end

  # Capture shorthand `&(&1 + 1)`
  def emit_ast({:&, _, [body]}, env) do
    env2 = %{env | bound: MapSet.union(env.bound, MapSet.new(["_arg1", "_arg2", "_arg3"]))}
    rewritten = rewrite_capture_args(body)
    "((_arg1, _arg2, _arg3) => (#{emit_ast(rewritten, env2)}))"
  end

  # Block expression `(a; b)` -> IIFE
  def emit_ast({:__block__, _, []}, _env), do: "null"
  def emit_ast({:__block__, _, [single]}, env), do: emit_ast(single, env)

  def emit_ast({:__block__, _, stmts}, env), do: emit_iife(fn -> emit_returning({:__block__, [], stmts}, env) end)

  def emit_ast({:try, _, _} = ast, env), do: emit_iife(fn -> ast |> emit_stmt(env) |> elem(0) end)

  # Assignment inside expression
  def emit_ast({:=, _, _} = assign, env) do
    {js, _} = emit_stmt(assign, env)
    "(#{js})"
  end

  def emit_ast({{:., _, [{:__lyn_fnref__, _, [name]}]}, _, args}, env) do
    call_args = Enum.join(["s", "p" | Enum.map(args, &emit_ast(&1, env))], ", ")

    if env.mode == :handler do
      Process.put(:lyn_ce_async, true)
      "(await __lh_#{name}(#{call_args}))"
    else
      "__lh_#{name}(#{call_args})"
    end
  end

  # Local hoisted helper closure or call() runner invocation: `execute_move.(a, b)` or `upload_run.(url, file)`
  def emit_ast({{:., _, [{var, _, nil}]}, _, args}, env) when is_atom(var) and is_list(args) do
    vn = Atom.to_string(var)
    a_js = Enum.map_join(args, ", ", &emit_ast(&1, env))

    cond do
      Map.has_key?(env.calls, vn) ->
        idx = Map.fetch!(env.calls, vn)
        call_expr = if a_js == "", do: "s.__call(#{idx})", else: "s.__call(#{idx}, #{a_js})"

        if env.mode == :handler do
          Process.put(:lyn_ce_async, true)
          "(await #{call_expr})"
        else
          call_expr
        end

      MapSet.member?(Map.get(env, :local_handlers, MapSet.new()), vn) ->
        call_args = if a_js == "", do: "s, p", else: "s, p, #{a_js}"

        if env.mode == :handler do
          Process.put(:lyn_ce_async, true)
          "(await __lh_#{vn}(#{call_args}))"
        else
          "__lh_#{vn}(#{call_args})"
        end

      true ->
        # (a function that waits for the server gives a promise)
        if vn in Process.get(:lyn_ce_async_fns, []) do
          Process.put(:lyn_ce_async, true)
          "(await #{js_id(vn)}(#{a_js}))"
        else
          "#{js_id(vn)}(#{a_js})"
        end
    end
  end

  # A function that is itself computed: `pick(n).(x)`
  def emit_ast({{:., _, [f]}, _, args}, env) when is_list(args) and not is_atom(f) do
    "#{emit_ast(f, env)}(#{Enum.map_join(args, ", ", &emit_ast(&1, env))})"
  end

  # Module / Property calls: `String.trim(x)`, `Enum.map(xs, fn)`, `Page.title(x)`, `e.target.value`, `e.preventDefault()`
  def emit_ast({{:., _, [target, attr]}, meta, args}, env) when is_atom(attr) do
    attr_s = Atom.to_string(attr)
    if meta[:line], do: Process.put(:lyn_ce_line, meta[:line])

    case target do
      {:__aliases__, _, mod_parts} ->
        mod_name = Enum.map_join(mod_parts, ".", &Atom.to_string/1)
        emit_module_call(mod_name, attr_s, args || [], env)

      _ ->
        # Property access vs method call on JS object or map
        t_js = emit_ast(target, env)

        cond do
          is_list(args) and args != [] ->
            a_js = Enum.map_join(args, ", ", &emit_ast(&1, env))
            "#{t_js}.#{attr_s}(#{a_js})"

          # Distinguish `e.preventDefault()` (call with parens) vs `e.target.value` (no-parens field)
          # In Elixir AST, `x.foo()` has `args == []` with `no_parens` absent, whereas `x.foo` has `no_parens: true`
          is_list(args) and args == [] and method_like?(attr_s) ->
            "#{t_js}.#{attr_s}()"

          true ->
            # H-26: prototype-pollution safe property access for maps/props
            if attr_s in ["__proto__", "constructor", "prototype"] do
              "null"
            else
              maybe_record_nested_read(target, attr_s, env)

              if dom_event_chain?(target, env) do
                "#{t_js}.#{attr_s}"
              else
                "__pe.php.ex_get(#{t_js}, #{JSON.encode!(attr_s)})"
              end
            end
        end
    end
  end

  # Local / Special / Server Function calls
  def emit_ast({fn_atom, _, args}, env) when is_atom(fn_atom) and is_list(args) do
    fname = Atom.to_string(fn_atom)

    cond do
      fname == "navigate" ->
        emit_navigate(args, env)

      Map.has_key?(env.calls, fname) ->
        idx = Map.fetch!(env.calls, fname)
        a_js = Enum.map_join(args, ", ", &emit_ast(&1, env))
        call_expr = if a_js == "", do: "s.__call(#{idx})", else: "s.__call(#{idx}, #{a_js})"

        if env.mode == :handler do
          Process.put(:lyn_ce_async, true)
          "(await #{call_expr})"
        else
          call_expr
        end

      fname == "sprintf" and length(args) == 2 ->
        [format, values] = args
        "__pe.php.sprintf(#{emit_ast(format, env)}, ...(#{emit_ast(values, env)} || []))"

      MapSet.member?(@kernel_fns, fname) ->
        a_js = Enum.map_join(args, ", ", &emit_ast(&1, env))
        "__pe.php.#{fname}(#{a_js})"

      Map.has_key?(env.pure_helpers, fname) ->
        key = Map.fetch!(env.pure_helpers, fname)
        a_js = Enum.map_join(args, ", ", &emit_ast(&1, env))
        "__pe.fn[#{JSON.encode!(key)}](#{a_js})"

      Map.has_key?(env.server_fns, fname) ->
        fqn = Map.fetch!(env.server_fns, fname)
        a_js = Enum.map_join(args, ", ", &emit_ast(&1, env))

        if env.mode == :handler do
          Process.put(:lyn_ce_async, true)
          "(await window.__lyn.callServer(#{server_call(fqn, args)}, [#{a_js}]))"
        else
          "window.__lyn.serverValue(#{server_call(fqn, args)}, [#{a_js}], #{JSON.encode!(fqn)})"
        end

      MapSet.member?(@js_globals, fname) ->
        a_js = Enum.map_join(args, ", ", &emit_ast(&1, env))
        "#{fname}(#{a_js})"

      MapSet.member?(env.bound, fname) ->
        a_js = Enum.map_join(args, ", ", &emit_ast(&1, env))
        "#{js_id(fname)}(#{a_js})"

      true ->
        a_js = Enum.map_join(args, ", ", &emit_ast(&1, env))
        "__pe.fn[#{JSON.encode!(fname)}](#{a_js})"
    end
  end

  def emit_ast(other, _env) do
    raise Lyn.Compiler.CompileError, message: "The browser can't run #{other |> Macro.to_string() |> String.slice(0, 60)}"
  end

  # Elixir compares lists and maps by what is in them
  defp same_js(a, b, env) do
    if plain_value?(a) or plain_value?(b) do
      "(#{emit_ast(a, env)} === #{emit_ast(b, env)})"
    else
      "__pe.php.same(#{emit_ast(a, env)}, #{emit_ast(b, env)})"
    end
  end

  defp plain_value?({:__lyn_static__, _, [_, _, form]}), do: plain_value?(form)
  defp plain_value?({op, _, [_, _]}) when op in [:+, :-, :*, :/, :<>], do: true
  defp plain_value?({op, _, [_]}) when op in [:-, :length, :to_string, :not, :!], do: true
  defp plain_value?({:<<>>, _, _}), do: true
  defp plain_value?(x), do: is_number(x) or is_binary(x) or is_atom(x)

  defp yes_no?({op, _, [_, _]}) when op in [:==, :!=, :===, :!==, :<, :>, :<=, :>=, :in], do: true
  defp yes_no?({op, _, [_]}) when op in [:not, :!, :is_nil], do: true
  defp yes_no?(_), do: false

  # (v => v is truthy ? yes : no)(value), where what is picked may wait for the server
  defp pick_js(v, yes, no, value_js) do
    if String.contains?(yes <> no, "(await ") do
      "(await (async (#{v}) => __pe.php.ex_truthy(#{v}) ? #{yes} : #{no})(#{value_js}))"
    else
      "((#{v} => __pe.php.ex_truthy(#{v}) ? #{yes} : #{no})(#{value_js}))"
    end
  end

  defp emit_module_call("String", fn_s, args, env) do
    if MapSet.member?(@string_fns, fn_s) do
      clean = String.trim_trailing(fn_s, "?")
      "__pe.php.string_#{clean}(#{Enum.map_join(args, ", ", &emit_ast(&1, env))})"
    else
      "null"
    end
  end

  defp emit_module_call("Enum", fn_s, args, env) do
    if MapSet.member?(@enum_fns, fn_s) do
      clean = String.trim_trailing(fn_s, "?")
      js = Enum.map(args, &emit_ast(&1, env))

      if Enum.any?(js, &async_fn?/1) do
        one_by_one(fn_s, js)
      else
        "__pe.php.enum_#{clean}(#{Enum.join(js, ", ")})"
      end
    else
      "null"
    end
  end

  defp emit_module_call("List", fn_s, args, env) do
    if MapSet.member?(@list_fns, fn_s) do
      "__pe.php.list_#{fn_s}(#{Enum.map_join(args, ", ", &emit_ast(&1, env))})"
    else
      "null"
    end
  end

  defp emit_module_call("Map", fn_s, args, env) do
    if MapSet.member?(@map_fns, fn_s) do
      clean = String.trim_trailing(fn_s, "?")
      "__pe.php.map_#{clean}(#{Enum.map_join(args, ", ", &emit_ast(&1, env))})"
    else
      "null"
    end
  end

  defp emit_module_call("Integer", "to_string", args, env) do
    "__pe.php.integer_to_string(#{Enum.map_join(args, ", ", &emit_ast(&1, env))})"
  end

  defp emit_module_call("Float", fn_s, args, env) when fn_s in ["round", "to_string"] do
    "__pe.php.float_#{fn_s}(#{Enum.map_join(args, ", ", &emit_ast(&1, env))})"
  end

  defp emit_module_call("Exception", "message", [arg], env) do
    "(((_e) => (_e && _e.message) ? _e.message : String(_e))(#{emit_ast(arg, env)}))"
  end

  defp emit_module_call("URI", "encode_www_form", [arg], env) do
    "encodeURIComponent(__pe.php.to_string(#{emit_ast(arg, env)}))"
  end

  defp emit_module_call("URI", "encode_query", [arg], env) do
    "(new URLSearchParams(#{emit_ast(arg, env)}).toString())"
  end

  defp emit_module_call(mod, fn_s, args, env) when mod in ["Page", "Lyn.Page"] do
    case fn_s do
      "path" ->
        Process.put(:lyn_ce_nav, true)
        "location.pathname"

      "title" ->
        v = List.first(args) |> emit_ast(env)
        "(document.title = __pe.php.to_string(#{v}))"

      "head" ->
        v = List.first(args) |> emit_ast(env)
        "window.__lyn.head(__pe.php.to_string(#{v}))"

      "redirect" ->
        url_js = List.first(args) |> emit_ast(env)
        opts = Enum.at(args, 1)

        same_origin_js =
          case opts do
            kw when is_list(kw) ->
              case Keyword.fetch(kw, :external) do
                {:ok, ext_ast} -> "!(#{emit_ast(ext_ast, env)})"
                :error -> "true"
              end

            _ ->
              "true"
          end

        # H-09: browser redirects stay same-origin unless external: true
        "window.__lyn.navigate(#{url_js}, {replace: true, sameOrigin: #{same_origin_js}})"

      _ ->
        "null"
    end
  end

  defp emit_module_call(mod, fn_s, args, env) when mod in ["Permissions", "Lyn.Permissions"] and fn_s in ["allowed?", "allowed"] do
    "__pe.php.is_allowed(#{Enum.map_join(args, ", ", &emit_ast(&1, env))})"
  end

  defp emit_module_call(mod, fn_s, args, env) when mod in ["ZIndex", "Lyn.Ui.ZIndex"] do
    target =
      case fn_s do
        "layer" -> "z_index"
        "next" -> "z_index_next"
        "current" -> "z_index_current"
        "release" -> "z_index_release"
        _ -> "z_index"
      end

    "__pe.php.#{target}(#{Enum.map_join(args, ", ", &emit_ast(&1, env))})"
  end

  defp emit_module_call(mod, fn_s, args, env) do
    a_js = Enum.map_join(args, ", ", &emit_ast(&1, env))

    if MapSet.member?(@js_globals, mod) do
      if fn_s == "new" do
        "new #{mod}(#{a_js})"
      else
        "#{mod}.#{fn_s}(#{a_js})"
      end
    else
      resolved_mod = Map.get(Map.get(env, :module_aliases, %{}), mod, mod)
      fqn = "#{resolved_mod}.#{fn_s}"

      if env.mode == :handler do
        Process.put(:lyn_ce_async, true)
        "(await window.__lyn.callServer(#{server_call(fqn, args)}, [#{a_js}]))"
      else
        "window.__lyn.serverValue(#{server_call(fqn, args)}, [#{a_js}], #{JSON.encode!(fqn)})"
      end
    end
  end

  # A function that calls the server, for each item: the next one when the last one's answer is there, as in Elixir
  defp one_by_one(fn_s, [list, f]) when fn_s in ["each", "map", "flat_map"] do
    Process.put(:lyn_ce_async, true)

    last =
      case fn_s do
        "each" -> "\"ok\""
        "map" -> "_r"
        "flat_map" -> "_r.flat()"
      end

    "(await (async (_l, _f) => { const _r = []; for (const _x of __pe.php.enum_map(_l, (x) => x)) _r.push(await _f(_x)); return #{last}; })(#{list}, #{f}))"
  end

  defp one_by_one(fn_s, _) do
    raise Lyn.Compiler.CompileError,
      line: Process.get(:lyn_ce_line),
      message: "A function given to Enum.#{fn_s} in the browser can't wait for the server. Get what it needs with Enum.map first"
  end

  defp async_fn?(js), do: String.starts_with?(js, "(async (")

  # Which server functions the code calls, and with how many arguments: those are open to RPC (see ServerRegistry)
  defp server_call(fqn, args) do
    Process.put(:lyn_ce_calls, [{fqn, length(args)} | Process.get(:lyn_ce_calls, [])])
    JSON.encode!(fqn)
  end

  def reset_server_calls, do: Process.put(:lyn_ce_calls, [])
  def server_calls, do: Process.get(:lyn_ce_calls, [])

  defp emit_navigate([url_ast], env) do
    "window.__lyn.navigate(#{emit_ast(url_ast, env)})"
  end

  defp emit_navigate([url_ast, opts_ast], env) do
    "window.__lyn.navigate(#{emit_ast(url_ast, env)}, #{emit_ast(opts_ast, env)})"
  end

  defp emit_navigate(_, _env), do: "null"

  defp emit_map_pairs(pairs, env) do
    entries =
      Enum.map(pairs, fn
        {k, v} when is_atom(k) ->
          ks = Atom.to_string(k)
          if ks in ["__proto__", "constructor", "prototype"], do: nil, else: "#{JSON.encode!(ks)}: #{emit_ast(v, env)}"

        {k, v} when is_binary(k) ->
          if k in ["__proto__", "constructor", "prototype"], do: nil, else: "#{JSON.encode!(k)}: #{emit_ast(v, env)}"

        {k, v} ->
          "[#{emit_ast(k, env)}]: #{emit_ast(v, env)}"
      end)
      |> Enum.reject(&is_nil/1)

    "({#{Enum.join(entries, ", ")}})"
  end

  defp emit_cond_clauses([], _env), do: "null"

  defp emit_cond_clauses([{:->, _, [[true], body]} | _], env), do: emit_ast(body, env)

  defp emit_cond_clauses([{:->, _, [[test], body]} | rest], env) do
    "(__pe.php.ex_truthy(#{emit_ast(test, env)}) ? #{emit_ast(body, env)} : #{emit_cond_clauses(rest, env)})"
  end

  defp emit_case_clauses([], _var, _env), do: "null"

  defp emit_case_clauses([{:->, _, [[{:_, _, nil}], body]} | _], _var, env), do: emit_ast(body, env)

  defp emit_case_clauses([{:->, _, [[pat], body]} | rest], var, env) do
    case pat do
      {v, _, nil} when is_atom(v) ->
        vn = Atom.to_string(v)
        env2 = %{env | bound: MapSet.put(env.bound, vn)}
        "(((#{js_id(vn)}) => #{emit_ast(body, env2)})(#{var}))"

      lit ->
        "(#{var} === #{emit_ast(lit, env)} ? #{emit_ast(body, env)} : #{emit_case_clauses(rest, var, env)})"
    end
  end

  defp extract_param_names(params) do
    Enum.map(params, fn
      {name, _, nil} when is_atom(name) -> Atom.to_string(name)
      _ -> "_p"
    end)
  end

  defp rewrite_capture_args({:&, _, [n]}) when is_integer(n) and n in [1, 2, 3] do
    {String.to_atom("_arg#{n}"), [], nil}
  end

  defp rewrite_capture_args({a, b, c}) do
    {rewrite_capture_args(a), b, rewrite_capture_args(c)}
  end

  defp rewrite_capture_args({a, b}), do: {rewrite_capture_args(a), rewrite_capture_args(b)}
  defp rewrite_capture_args(list) when is_list(list), do: Enum.map(list, &rewrite_capture_args/1)
  defp rewrite_capture_args(other), do: other

  defp keyword_list_ast?([]), do: false
  defp keyword_list_ast?(list), do: Enum.all?(list, fn {k, _} when is_atom(k) -> true; _ -> false end)

  defp method_like?(name) do
    name in ~w(
      preventDefault stopPropagation focus blur click select submit reset
      setData getData clearData querySelector querySelectorAll getElementById
      addEventListener removeEventListener closest appendChild remove
      setAttribute getAttribute removeAttribute toggle add contains
      push pop shift unshift splice slice join split trim toLowerCase toUpperCase
      startsWith endsWith includes replace indexOf toFixed toString valueOf
      getItem setItem removeItem clear now getTime toISOString scrollIntoView
      writeText readText log warn error info
    )
  end

  defp dom_event_chain?({:__lyn_js__, _, _}, _env), do: true

  defp dom_event_chain?({var, _, nil}, env) when is_atom(var) do
    vn = Atom.to_string(var)
    MapSet.member?(env.bound, vn) or MapSet.member?(@js_globals, vn)
  end

  defp dom_event_chain?({{:., _, [inner, _]}, _, _}, env), do: dom_event_chain?(inner, env)
  defp dom_event_chain?(_, _env), do: false

  defp maybe_record_nested_read({var, _, nil}, key, env) when is_atom(var) and is_binary(key) do
    vn = Atom.to_string(var)
    if MapSet.member?(env.locals, vn), do: record_read_path("#{vn}.#{key}")
  end

  defp maybe_record_nested_read(_, _, _), do: :ok

  defp record_read_path(path) do
    paths = Process.get(:lyn_ce_reads, [])
    unless path in paths, do: Process.put(:lyn_ce_reads, [path | paths])
  end

  defp reset_flags do
    Process.put(:lyn_ce_async, false)
  end

  def take_nav_used?, do: Process.get(:lyn_ce_nav, false)
  def reset_render_flags do
    Process.put(:lyn_ce_nav, false)
    Process.put(:lyn_ce_reads, [])
  end
  def take_read_paths, do: Process.get(:lyn_ce_reads, []) |> Enum.reverse() |> Enum.uniq()

  defp js_id(name) do
    if name in ~w(class default delete do else export extends finally for function if import in instanceof new return super switch this throw try typeof var void while with yield let static await async) do
      "_ex_" <> name
    else
      name
    end
  end

  def default_env do
    %{
      states: MapSet.new(),
      derived: %{},
      locals: MapSet.new(),
      calls: %{},
      server_fns: %{},
      pure_helpers: %{},
      components: %{},
      jsx_nodes: %{},
      mode: :render,
      bound: MapSet.new(),
      inlining: MapSet.new()
    }
  end
end
