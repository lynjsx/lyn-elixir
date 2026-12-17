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
    to_string length map_size elem abs round trunc floor ceil min max rem div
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

  def emit_handler(code_or_ast, env) do
    ast = if is_binary(code_or_ast), do: parse_expr!(code_or_ast), else: code_or_ast
    env = Map.merge(default_env(), env) |> Map.put(:mode, :handler)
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

    body_js = emit_statements(body_ast, env2)
    is_async = Process.get(:lyn_ce_async, false)
    async_kw = if is_async, do: "async ", else: ""

    param_sig =
      case param_names do
        [] -> "(s, p, _e)"
        [one] -> "(s, p, #{js_id(one)})"
        [first | rest] -> "(s, p, #{js_id(first)}, #{Enum.map_join(rest, ", ", &js_id/1)})"
      end

    # Ensure ev_param is never unused warning
    _ = ev_param
    "#{async_kw}#{param_sig} => { #{body_js} }"
  end

  @doc "Emits a hoisted local helper closure `(s, p, ...params) => { ... }` returning `{async?, params_js, body_js}`."
  def emit_hoisted_helper({:fn, _, [{:->, _, [params, body]}]}, env) do
    param_names = extract_param_names(params)
    bound = Enum.reduce(param_names, env.bound, &MapSet.put(&2, &1))
    env2 = %{env | mode: :handler, bound: bound}

    Process.put(:lyn_ce_async, false)
    body_js = emit_statements(body, env2)
    async? = Process.get(:lyn_ce_async, false)
    params_js = Enum.map_join(param_names, ", ", &js_id/1)
    {async?, params_js, body_js}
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
            %Attribute{kind: :expr, value: %Expr{code: c}} ->
              if Attribute.event_handler?(attr) do
                emit_handler(c, env)
              else
                emit_render_expr(c, env)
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
            %Attribute{value: %Expr{code: c}} = attr
            "#{JSON.encode!(attr.name)}: #{emit_handler(c, env)}"

          attr.kind == :bool ->
            "#{JSON.encode!(attr.name)}: true"

          attr.kind == :string ->
            "#{JSON.encode!(attr.name)}: #{JSON.encode!(attr.value)}"

          attr.kind == :expr ->
            "#{JSON.encode!(attr.name)}: #{emit_render_expr(attr.value.code, env)}"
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

  defp wrap_permission_js(%Attribute{kind: :expr, value: %Expr{code: c}}, inner_js, env) do
    "(__pe.php.is_allowed(#{emit_render_expr(c, env)}) ? #{inner_js} : null)"
  end

  defp emit_jsx_child(%Text{value: v}, _env), do: JSON.encode!(v)
  defp emit_jsx_child(%Element{} = el, env), do: emit_jsx_element(el, env)
  defp emit_jsx_child(%Expr{code: code}, env), do: emit_render_expr(code, env)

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

  defp emit_stmt({:=, _, [{var, _, nil}, rhs]}, env) when is_atom(var) do
    name = Atom.to_string(var)
    rhs_js = emit_ast(rhs, env)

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

  defp emit_stmt({:=, _, [{{:., _, [target, attr]}, _, _}, rhs]}, env) when is_atom(attr) do
    attr_s = Atom.to_string(attr)

    if attr_s in ["__proto__", "constructor", "prototype"] do
      {"null", env}
    else
      t_js = emit_ast(target, env)
      rhs_js = emit_ast(rhs, env)
      {"#{t_js}.#{attr_s} = #{rhs_js}", env}
    end
  end

  defp emit_stmt({:if, _, [cond_ast, blocks]}, env) do
    c_js = emit_ast(cond_ast, env)
    do_js = emit_statements(Keyword.get(blocks, :do), env)

    case Keyword.fetch(blocks, :else) do
      {:ok, else_ast} ->
        {"if (__pe.php.ex_truthy(#{c_js})) { #{do_js} } else { #{emit_statements(else_ast, env)} }", env}

      :error ->
        {"if (__pe.php.ex_truthy(#{c_js})) { #{do_js} }", env}
    end
  end

  defp emit_stmt({:unless, _, [cond_ast, blocks]}, env) do
    c_js = emit_ast(cond_ast, env)
    do_js = emit_statements(Keyword.get(blocks, :do), env)
    {"if (!__pe.php.ex_truthy(#{c_js})) { #{do_js} }", env}
  end

  defp emit_stmt({:try, _, [blocks]}, env) do
    do_js = emit_statements(Keyword.get(blocks, :do), env)

    catch_js =
      case Keyword.get(blocks, :rescue) do
        [{:->, _, [[{err_var, _, nil}], rescue_body]} | _] when is_atom(err_var) ->
          ename = Atom.to_string(err_var)
          env2 = %{env | bound: MapSet.put(env.bound, ename)}
          "catch (#{js_id(ename)}) { #{emit_statements(rescue_body, env2)} }"

        [{:->, _, [_, rescue_body]} | _] ->
          "catch (_err) { #{emit_statements(rescue_body, env)} }"

        _ ->
          "catch (_err) {}"
      end

    after_js =
      case Keyword.get(blocks, :after) do
        nil -> ""
        aft -> " finally { #{emit_statements(aft, env)} }"
      end

    {"try { #{do_js} } #{catch_js}#{after_js}", env}
  end

  defp emit_stmt(expr, env) do
    {emit_ast(expr, env), env}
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
    "(#{emit_ast(a, env)} === #{emit_ast(b, env)})"
  end

  def emit_ast({op, _, [a, b]}, env) when op in [:!=, :!==] do
    "(#{emit_ast(a, env)} !== #{emit_ast(b, env)})"
  end

  def emit_ast({op, _, [a, b]}, env) when op in [:and, :&&] do
    "(__pe.php.ex_truthy(#{emit_ast(a, env)}) ? #{emit_ast(b, env)} : false)"
  end

  def emit_ast({op, _, [a, b]}, env) when op in [:or, :||] do
    "((_v => __pe.php.ex_truthy(_v) ? _v : #{emit_ast(b, env)})(#{emit_ast(a, env)}))"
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

    case body do
      {:__block__, _, stmts} when length(stmts) > 1 ->
        {init, [last]} = Enum.split(stmts, -1)
        {init_js, env3} = Enum.map_reduce(init, env2, &emit_stmt/2)
        last_js = emit_ast(last, env3)
        "((#{ps}) => { #{Enum.join(init_js, "; ")}; return #{last_js}; })"

      _ ->
        "((#{ps}) => (#{emit_ast(body, env2)}))"
    end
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

  def emit_ast({:__block__, _, stmts}, env) do
    {init, [last]} = Enum.split(stmts, -1)
    {init_js, env2} = Enum.map_reduce(init, env, &emit_stmt/2)
    last_js = emit_ast(last, env2)
    "((() => { #{Enum.join(init_js, "; ")}; return #{last_js}; })())"
  end

  # Assignment inside expression
  def emit_ast({:=, _, _} = assign, env) do
    {js, _} = emit_stmt(assign, env)
    "(#{js})"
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
        "#{js_id(vn)}(#{a_js})"
    end
  end

  # Module / Property calls: `String.trim(x)`, `Enum.map(xs, fn)`, `Page.title(x)`, `e.target.value`, `e.preventDefault()`
  def emit_ast({{:., _, [target, attr]}, _, args}, env) when is_atom(attr) do
    attr_s = Atom.to_string(attr)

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
          "(await window.__lyn.callServer(#{JSON.encode!(fqn)}, [#{a_js}]))"
        else
          "window.__lyn.serverValue(#{JSON.encode!(fqn)}, [#{a_js}], #{JSON.encode!(fqn)})"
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

  def emit_ast(_other, _env), do: "null"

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
      "__pe.php.enum_#{clean}(#{Enum.map_join(args, ", ", &emit_ast(&1, env))})"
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
        "(await window.__lyn.callServer(#{JSON.encode!(fqn)}, [#{a_js}]))"
      else
        "window.__lyn.serverValue(#{JSON.encode!(fqn)}, [#{a_js}], #{JSON.encode!(fqn)})"
      end
    end
  end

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
