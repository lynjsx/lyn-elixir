defmodule Lyn.Compiler.Flow do
  @moduledoc """
  What a component's body computes, and which of it the browser needs.

  The server runs the body as it is written. The browser runs none of it: when state changes it computes again what
  depends on it. `body/2` reads the body's statements into a scope that says what each name stands for, `value/2`
  turns an expression into one the browser can compute (every `case`, `cond`, `unless`, `with` and `for` becomes an
  `if` or a function call, and every name is resolved), and `Lyn.Compiler.ClientEmitter` writes it as JavaScript.
  What can't be followed is a `CompileError` at its line, never a value that stays what it was.

  A condition that reads no state can't change in the browser. The server decides it, and only its answer is sent (a
  decision, `__lyn_if__`). `read/2` walks what the browser runs, with a formula (`Lyn.Compiler.Bdd`) of the decisions
  and the conditions on state under which each place is reached, and notes what is read there. State conditions are
  left open at the end ("is there a state in which this is read?"), so the server can tell for each value whether the
  browser of this visitor can come to read it, and leaves it out of the page otherwise
  (`Lyn.Runtime.ComponentContext.send_reads/4`).

  A scope maps a name to one of:

    * `{:state, name}` - state, context, live data, or a result of `call()`
    * `{:runner, name}` - the function that runs a `call()`
    * `{:handler, key}` - a function written in the component
    * `{:local, key}` - a prop, or a value the server computed
    * `{:children, key}` - the component's children
    * `{:src, uid, ast, scope, info}` - computed again wherever it is read, from `ast` in `scope`
    * `{:let, uid, js_name, ast, scope, info}` - a name assigned inside an expression
    * `{:js, uid, js_name}` - a parameter of a function in markup
    * `{:plain, name}` - a variable of an event handler

  and `:computed` to where the component's body computes a variable declared with state() (see `computed_states/1`).
  """

  alias Lyn.Compiler.{Bdd, ClientEmitter, CompileError}
  alias Lyn.Compiler.JsxAst.{Attribute, Element, Expr}

  @hooks [:state, :use_state, :context, :live, :call]
  @page_kinds [:title, :head, :redirect]
  @comparisons [:==, :===, :!=, :!==, :<, :>, :<=, :>=]
  @operators [:+, :-, :*, :/, :<>, :++, :--, :in, :.., :or, :||] ++ @comparisons
  @none {:__lyn_none__, [], []}

  # The functions of Enum that give items of their list, one of them, or each of them to a function
  @same_items [:filter, :reject, :sort_by, :take, :drop, :slice, :reverse]
  @one_item [:find, :at]
  @each_item [:map, :each, :flat_map, :any?, :all?, :count, :find_index, :group_by, :uniq_by, :filter, :reject, :sort_by, :find]

  # --- The state of one component's compilation ----------------------------------------------------------------------

  def start(opts) do
    Bdd.reset()

    Process.put(:lyn_flow, %{
      file: Keyword.fetch!(opts, :file),
      component: Keyword.fetch!(opts, :component),
      jsx_nodes: Keyword.fetch!(opts, :jsx_nodes),
      components: Keyword.get(opts, :components, %{}),
      functions: Keyword.get(opts, :functions, %{}),
      module_aliases: Keyword.get(opts, :module_aliases, %{}),
      emit: Keyword.fetch!(opts, :emit),
      line: Keyword.get(opts, :line, 1),
      column: 1,
      mode: :render,
      states: MapSet.new(),
      next: 1,
      keys: %{},
      used: MapSet.new(),
      handlers: %{},
      handler_js: %{},
      resolved: %{},
      lets: %{},
      decisions: [],
      decision_ids: %{},
      atoms: %{},
      atom_info: %{},
      terms: %{},
      truths: %{},
      reads: %{},
      seen: MapSet.new(),
      origins: %{},
      inlining: []
    })

    :ok
  end

  defp st, do: Process.get(:lyn_flow)
  defp get(key), do: Map.fetch!(st(), key)
  defp set(key, value), do: Process.put(:lyn_flow, %{st() | key => value})

  defp fresh do
    n = get(:next)
    set(:next, n + 1)
    n
  end

  defp at(meta) when is_list(meta) do
    case Keyword.get(meta, :line) do
      nil -> :ok
      line -> Process.put(:lyn_flow, %{st() | line: line, column: Keyword.get(meta, :column, 1)})
    end
  end

  defp at(_), do: :ok

  def fail(message) do
    raise CompileError, message: message, file: get(:file), line: get(:line), column: get(:column)
  end

  defp with_mode(mode, fun) do
    prev = get(:mode)
    set(:mode, mode)

    try do
      fun.()
    after
      set(:mode, prev)
    end
  end

  defp handler_mode?, do: get(:mode) == :handler

  # --- Reading code: the names it uses ---------------------------------------------------------------------------------

  @doc "The JSX element a placeholder variable stands for, or nil."
  def jsx_of({name, _, ctx}) when is_atom(name) and is_atom(ctx) do
    case Atom.to_string(name) do
      "__LYN_JSX_" <> rest -> Map.get(get(:jsx_nodes), rest |> String.trim_trailing("__") |> String.to_integer())
      _ -> nil
    end
  end

  def jsx_of(_), do: nil

  # The names read from outside of ast, and what else matters about it: :jsx, :events (in its markup), :page_path
  defp free(ast), do: free(ast, MapSet.new())

  defp free({:__block__, _, stmts}, bound) when is_list(stmts) do
    {found, _} =
      Enum.reduce(stmts, {MapSet.new(), bound}, fn stmt, {acc, b} ->
        {MapSet.union(acc, free(stmt, b)), bind(b, assigned(stmt))}
      end)

    found
  end

  defp free({:=, _, [pat, rhs]}, bound), do: MapSet.union(free(rhs, bound), pins(pat, bound))

  # (a cond's clauses start with conditions, not with patterns)
  defp free({:cond, _, [[do: clauses]]}, bound) do
    union(for {:->, _, [[test], body]} <- clauses, do: MapSet.union(free(test, bound), free(body, bind(bound, assigned(test)))))
  end

  defp free({:->, _, [params, body]}, bound) do
    {pats, guards} = split_when(params)
    inner = bind(bound, Enum.flat_map(pats, &pattern_vars/1))
    union([free(body, inner) | Enum.map(guards, &free(&1, inner)) ++ Enum.map(pats, &pins(&1, bound))])
  end

  defp free({kw, _, args}, bound) when kw in [:for, :with] and is_list(args) do
    {found, _} =
      Enum.reduce(args, {MapSet.new(), bound}, fn
        {:<-, _, [pat, rhs]}, {acc, b} ->
          {pats, guards} = split_when([pat])
          inner = bind(b, Enum.flat_map(pats, &pattern_vars/1))
          {union([acc, free(rhs, b)] ++ Enum.map(pats, &pins(&1, b)) ++ Enum.map(guards, &free(&1, inner))), inner}

        opts, {acc, b} when is_list(opts) ->
          {union([acc | Enum.map(opts, fn {k, v} -> free(v, if(k in [:else, :into], do: bound, else: b)) end)]), b}

        other, {acc, b} ->
          {MapSet.union(acc, free(other, b)), bind(b, assigned(other))}
      end)

    found
  end

  defp free({kw, _, [test, blocks]}, bound) when kw in [:if, :unless] and is_list(blocks) do
    inner = bind(bound, assigned(test))
    union([free(test, bound) | Enum.map(blocks, fn {_, b} -> free(b, inner) end)])
  end

  defp free({:match?, _, [pat, rhs]}, bound) do
    {pats, guards} = split_when([pat])
    inner = bind(bound, Enum.flat_map(pats, &pattern_vars/1))
    union([free(rhs, bound) | Enum.map(guards, &free(&1, inner)) ++ Enum.map(pats, &pins(&1, bound))])
  end

  defp free({:"::", _, [inner, _type]}, bound), do: free(inner, bound)
  defp free({:quote, _, _}, _bound), do: MapSet.new()
  # (no value: never wrapped as something the server knows)
  defp free({:__lyn_none__, _, _}, _bound), do: MapSet.new([:jsx])

  defp free({{:., _, [{:__aliases__, _, mod}, :path]}, _, _}, _bound) when mod in [[:Page], [:Lyn, :Page]],
    do: MapSet.new([:page_path])

  defp free({name, _, ctx} = var, bound) when is_atom(name) and is_atom(ctx) do
    s = Atom.to_string(name)

    cond do
      el = jsx_of(var) -> MapSet.put(free_jsx(el, bound), :jsx)
      s == "_" or name in [:__MODULE__, :__ENV__, :__DIR__] or MapSet.member?(bound, s) -> MapSet.new()
      true -> MapSet.new([s])
    end
  end

  defp free({f, _, args}, bound) when is_list(args) do
    fs = if is_tuple(f), do: [free(f, bound)], else: []
    union(fs ++ Enum.map(args, &free(&1, bound)))
  end

  defp free({a, b}, bound), do: MapSet.union(free(a, bound), free(b, bound))
  defp free(list, bound) when is_list(list), do: union(Enum.map(list, &free(&1, bound)))
  defp free(_, _), do: MapSet.new()

  defp free_jsx(%Element{attributes: attrs, children: children} = el, bound) do
    from_attrs =
      Enum.map(attrs, fn
        %Attribute{kind: :expr, value: %Expr{ast: ast}} = a ->
          if Attribute.event_handler?(a), do: MapSet.new([:events]), else: free(ast, bound)

        _ ->
          MapSet.new()
      end)

    from_children =
      Enum.map(children, fn
        %Element{} = c -> free_jsx(c, bound)
        %Expr{ast: ast} -> free(ast, bound)
        _ -> MapSet.new()
      end)

    comp = if el.is_component, do: [MapSet.new([:component])], else: []
    union(comp ++ from_attrs ++ from_children)
  end

  defp union(sets), do: Enum.reduce(sets, MapSet.new(), &MapSet.union/2)
  defp bind(bound, names), do: Enum.reduce(names, bound, &MapSet.put(&2, &1))

  # The names a statement assigns for the ones after it
  defp assigned({:=, _, [pat, rhs]}), do: pattern_vars(pat) ++ assigned(rhs)
  defp assigned({op, _, [a, b]}) when op in [:and, :&&], do: assigned(a) ++ assigned(b)
  defp assigned(_), do: []

  defp split_when([{:when, _, args}]), do: {Enum.drop(args, -1), [List.last(args)]}
  defp split_when(params), do: {params, []}

  @doc "The names a pattern assigns."
  def pattern_vars(pat) do
    case pat do
      {:^, _, _} -> []
      {:"::", _, [inner, _]} -> pattern_vars(inner)
      {:_, _, ctx} when is_atom(ctx) -> []
      {name, _, ctx} when is_atom(name) and is_atom(ctx) -> [Atom.to_string(name)]
      {:%{}, _, pairs} -> Enum.flat_map(pairs, fn {_k, v} -> pattern_vars(v) end)
      {:%, _, [_, map]} -> pattern_vars(map)
      {_, _, args} when is_list(args) -> Enum.flat_map(args, &pattern_vars/1)
      {a, b} -> pattern_vars(a) ++ pattern_vars(b)
      list when is_list(list) -> Enum.flat_map(list, &pattern_vars/1)
      _ -> []
    end
    |> Enum.uniq()
  end

  defp pins(pat, bound) do
    {_, found} =
      Macro.prewalk(pat, MapSet.new(), fn
        {:^, _, [v]} = n, acc -> {n, MapSet.union(acc, free(v, bound))}
        n, acc -> {n, acc}
      end)

    found
  end

  # --- What a name or an expression is ---------------------------------------------------------------------------------

  # dynamic: the browser has to compute it again; events: its markup has handlers; jsx: it is (or may hold) markup
  defp info(ast, sc) do
    Enum.reduce(free(ast), %{dynamic: false, events: false, jsx: false, children: false}, fn
      :page_path, acc -> %{acc | dynamic: true}
      :events, acc -> %{acc | events: true}
      :jsx, acc -> %{acc | jsx: true}
      :component, acc -> acc
      name, acc -> merge_info(acc, binding_info(Map.get(sc, name)))
    end)
  end

  defp binding_info({:local, _}), do: %{}
  defp binding_info({:children, _}), do: %{children: true, jsx: true}
  defp binding_info({:src, _, _, _, info}), do: info
  defp binding_info({:let, _, _, _, _, info}), do: info
  # A function: what it gives may be markup. One that calls itself is looked into once.
  defp binding_info({:handler, key}) do
    {f, sc} = Map.fetch!(get(:handlers), key)
    i = info(f, Map.reject(sc, fn {_, b} -> b == {:handler, key} end))
    %{i | dynamic: true}
  end

  defp binding_info(_), do: %{dynamic: true}

  defp merge_info(a, b), do: Map.merge(a, b, fn _k, x, y -> x or y end)

  @doc "Whether the browser has to render this: it depends on state, or its markup has event handlers."
  def browser?(ast, sc) do
    i = info(ast, sc)
    i.dynamic or i.events
  end

  def dynamic?(ast, sc), do: info(ast, sc).dynamic

  @doc "Whether the markup of an element depends on state or has handlers."
  def live_markup?(%Element{} = el, sc) do
    i = info(put_jsx(el), sc)
    i.dynamic or i.events
  end

  @doc "The prop that holds the handler in onClick={on_close}, or nil when the code is this component's own."
  def prop_name({name, _, ctx}, sc) when is_atom(name) and is_atom(ctx) do
    s = Atom.to_string(name)
    if match?({:local, _}, Map.get(sc, s)), do: s
  end

  def prop_name(_, _), do: nil

  @doc "An element as the browser renders it."
  def markup(%Element{} = el, sc), do: value(put_jsx(el), sc)

  def events?(ast, sc), do: info(ast, sc).events
  def markup?(ast, sc), do: info(ast, sc).jsx

  # The server can compute it, and once is enough. In an event handler, where a call is made when the event comes, only
  # code without calls to the app's own functions counts.
  defp static?(ast, sc) do
    i = info(ast, sc)
    not i.dynamic and not i.events and not jsx_inside?(ast) and (not handler_mode?() or pure?(ast))
  end

  defp jsx_inside?(ast), do: MapSet.member?(free(ast), :jsx)

  defp pure?(ast) do
    {_, pure} =
      Macro.prewalk(ast, true, fn
        node, false ->
          {node, false}

        {{:., _, [{:__aliases__, _, mod}, f]}, _, args} = node, true when is_list(args) ->
          m = Enum.map_join(mod, ".", &Atom.to_string/1)
          {node, m in ["String", "Enum", "List", "Map", "Integer", "Float"] and ClientEmitter.supports?(m, Atom.to_string(f))}

        {{:., _, [inner]}, _, _} = node, true when inner != Access ->
          {node, false}

        {f, _, args} = node, true when is_atom(f) and is_list(args) ->
          name = Atom.to_string(f)
          {node, not Map.has_key?(get(:functions), name) and pure_call?(f, name, length(args))}

        node, true ->
          {node, true}
      end)

    pure
  end

  @when_it_runs ~w(z_index z_index_next z_index_current z_index_release is_allowed isAllowed)

  defp pure_call?(f, name, n) do
    cond do
      name in @when_it_runs -> false
      f in [:__aliases__, :__lyn_serve__, :->, :.., :{}, :when, :if, :unless, :cond, :case, :sigil_w, :sigil_s, :match?] -> true
      true -> Macro.special_form?(f, n) or Macro.operator?(f, n) or ClientEmitter.kernel_fn?(name)
    end
  end

  # --- The body --------------------------------------------------------------------------------------------------------

  @doc """
  `x = state(init)` is `x = init` when a later statement of the body gives x a new value: such a variable is computed, so
  it is one like any other from here on. Returns the statements, and where the body computes each:
  `{stmts, %{name => meta}}`.
  """
  def computed_states(stmts) do
    hooks =
      for {:=, _, [pat, {hook, _, args}]} <- stmts, hook in @hooks, is_list(args), name <- pattern_vars(pat), reduce: %{} do
        acc -> Map.update(acc, name, 1, &(&1 + 1))
      end

    Enum.map_reduce(Enum.with_index(stmts, 1), %{}, fn {stmt, i}, computed ->
      with {:=, m, [{var, _, ctx} = lhs, {hook, hm, [init]}]} when is_atom(ctx) and hook in [:state, :use_state] <- stmt,
           name = Atom.to_string(var),
           1 <- hooks[name],
           {:=, at, _} <- stmts |> Enum.drop(i) |> Enum.find(&(match?({:=, _, _}, &1) and name in assigned(&1))) do
        # (in a block, state(context(...)) stays an expression, which no_hooks/1 refuses)
        init = if match?({h, _, args} when h in @hooks and is_list(args), init), do: {:__block__, hm, [init]}, else: init
        {{:=, m, [lhs, init]}, Map.put(computed, name, at)}
      else
        _ -> {stmt, computed}
      end
    end)
  end

  @doc """
  Reads a component's statements. Returns `%{scope:, hooks:, items:, page:}`: `items` are the statements with the names
  the server has to keep a copy of, `[{stmt, [{name, key}]}]`.
  """
  def body(stmts, params) do
    {stmts, computed} = computed_states(stmts)

    {scope, _} =
      Enum.reduce(params, {%{computed: computed}, nil}, fn name, {sc, _} ->
        key = new_key(name)
        {Map.put(sc, name, if(name == "children", do: {:children, key}, else: {:local, key})), nil}
      end)

    acc = %{
      scope: scope,
      states: MapSet.new(),
      contexts: %{},
      lives: [],
      calls: [],
      call_runs: %{},
      items: [],
      page: []
    }

    res = Enum.reduce(stmts, acc, &statement/2)
    set(:states, res.states)

    # A handler runs later: it may use what is declared after it
    handlers = Map.new(get(:handlers), fn {k, {ast, sc}} -> {k, {ast, Map.merge(res.scope, sc)}} end)
    set(:handlers, handlers)
    %{res | items: Enum.reverse(res.items), page: Enum.reverse(res.page)}
  end

  defp new_key(name) do
    n = Map.get(get(:keys), name, 0) + 1
    set(:keys, Map.put(get(:keys), name, n))
    if n == 1, do: name, else: "#{name}__#{n}"
  end

  defp keep(a, stmt, copies \\ []), do: %{a | items: [{stmt, copies} | a.items]}

  defp hook?(name), do: name in @hooks and not Map.has_key?(get(:functions), Atom.to_string(name))

  defp statement({_, meta, _} = stmt, a) do
    at(meta)
    statement1(stmt, a)
  end

  defp statement(stmt, a), do: keep(a, stmt)

  defp statement1({:=, _, [{var, _, ctx}, {hook, _, [init]}]} = stmt, a) when is_atom(ctx) and hook in [:state, :use_state] do
    no_hooks(init)
    a |> keep(stmt) |> add_states([Atom.to_string(var)])
  end

  defp statement1({:=, _, [{var, _, ctx}, {:context, _, [key, default]}]} = stmt, a) when is_atom(ctx) and is_binary(key) do
    no_hooks(default)
    a = a |> keep(stmt) |> add_states([Atom.to_string(var)])
    %{a | contexts: Map.put(a.contexts, Atom.to_string(var), key)}
  end

  defp statement1({:=, _, [{var, _, ctx}, {:live, _, args}]} = stmt, a) when is_atom(ctx) and length(args) in [1, 2] do
    Enum.each(args, &no_hooks/1)
    name = Atom.to_string(var)
    a = a |> keep(stmt) |> add_states([name])
    %{a | lives: a.lives ++ [%{var: name, args: args}]}
  end

  defp statement1({:=, _, [lhs, {:call, _, [target | rest]}]} = stmt, a) do
    slots = call_slots(lhs)
    opts = if is_list(List.first(rest)), do: hd(rest), else: []

    named =
      %{"data" => 0, "status" => 1, "error" => 2, "loading" => 3, "progress" => 5}
      |> Enum.map(fn {k, i} -> {k, Enum.at(slots, i)} end)
      |> Enum.reject(fn {_, v} -> v in [nil, "_"] end)
      |> Map.new()

    run = Enum.at(slots, 4)
    idx = length(a.calls)
    a = a |> keep(stmt) |> add_states(Map.values(named))

    entry = %{
      idx: idx,
      slots: named,
      target_ast: target,
      is_fn: match?({:fn, _, _}, target),
      initial_ast: Keyword.get(opts, :initial),
      method: Keyword.get(opts, :method),
      headers_ast: Keyword.get(opts, :headers),
      body_ast: Keyword.get(opts, :body),
      lazy: Keyword.get(opts, :lazy, false)
    }

    a = %{a | calls: a.calls ++ [entry]}

    if run in [nil, "_"] do
      a
    else
      taken(a, run)
      %{a | call_runs: Map.put(a.call_runs, run, idx), scope: Map.put(a.scope, run, {:runner, run})}
    end
  end

  defp statement1({:=, _, [{var, _, ctx}, {:fn, _, _} = f]} = stmt, a) when is_atom(ctx) do
    name = Atom.to_string(var)
    taken(a, name)
    key = new_key("fn " <> name) |> String.replace_prefix("fn ", "")
    set(:handlers, Map.put(get(:handlers), key, {f, Map.put(a.scope, name, {:handler, key})}))
    a = keep(a, stmt)
    %{a | scope: Map.put(a.scope, name, {:handler, key})}
  end

  defp statement1({:=, _, [pat, rhs]} = stmt, a) do
    no_hooks(rhs)
    names = pattern_vars(pat)
    Enum.each(names, &taken(a, &1))
    i = info(rhs, a.scope)

    cond do
      not i.dynamic and not i.events and not i.jsx ->
        copies = Enum.map(names, &{&1, new_key(&1)})
        a = keep(a, stmt, copies)
        %{a | scope: Enum.reduce(copies, a.scope, fn {n, k}, sc -> Map.put(sc, n, {:local, k}) end)}

      true ->
        a = keep(a, stmt)
        %{a | scope: bind_pattern(pat, rhs, a.scope, a.scope)}
    end
  end

  defp statement1(stmt, a) do
    no_hooks(stmt)
    lost_assignment(stmt, a.scope)
    a = keep(a, stmt)
    if page_calls(stmt) == [], do: a, else: %{a | page: [{stmt, a.scope, get(:line)} | a.page]}
  end

  # if n > 0 do label = "some" end: in Elixir a branch can't change a name outside it, so this shows nothing
  defp lost_assignment({kw, _, args} = stmt, sc) when kw in [:if, :unless, :cond, :case] and is_list(args) do
    branches =
      case List.last(args) do
        [do: [{:->, _, _} | _] = clauses] -> Enum.map(clauses, fn {:->, _, [_, b]} -> b end)
        blocks when is_list(blocks) -> Keyword.values(blocks)
        _ -> []
      end

    for b <- branches do
      last = if match?({:__block__, _, [_ | _]}, b), do: b |> elem(2) |> List.last(), else: b

      case last do
        {:=, m, [{name, _, ctx}, _]} when is_atom(name) and is_atom(ctx) ->
          s = Atom.to_string(name)

          if Map.has_key?(sc, s) and dynamic?(stmt, sc) do
            at(m)
            fail("#{s} = ... inside #{kw} doesn't change #{s} outside it: in Elixir a branch gives a value. Write #{s} = #{kw} ..., with the values in the branches")
          end

        {kw2, _, args2} when kw2 in [:if, :unless, :cond, :case] and is_list(args2) ->
          if dynamic?(stmt, sc), do: lost_assignment(last, sc)

        _ ->
          :ok
      end
    end

    :ok
  end

  defp lost_assignment(_, _), do: :ok

  defp add_states(a, names) do
    Enum.each(names, &taken(a, &1))
    %{a | states: MapSet.union(a.states, MapSet.new(names)), scope: Enum.reduce(names, a.scope, &Map.put(&2, &1, {:state, &1}))}
  end

  defp taken(a, name) do
    case Map.get(a.scope, name) do
      {kind, _} when kind in [:state, :runner] ->
        fail(
          "#{name} is state, so #{name} = ... in the component's body would show in the first page only. " <>
            "Give the computed value a name of its own, and change state in an event handler"
        )

      _ ->
        :ok
    end
  end

  defp no_hooks(ast) do
    Macro.prewalk(ast, fn
      {name, meta, args} = node when is_atom(name) and is_list(args) ->
        arity_ok = if name == :context, do: length(args) == 2, else: length(args) in 1..2

        if hook?(name) and arity_ok do
          at(meta)
          fail("#{name}() has to be a statement of its own at the top of the component (x = #{name}(...)), not inside an if, a function or another expression")
        end

        node

      node ->
        node
    end)
  end

  def call_slots({:{}, _, list}), do: Enum.map(list, &slot_name/1)
  def call_slots({a, b}), do: [slot_name(a), slot_name(b)]
  def call_slots(list) when is_list(list), do: Enum.map(list, &slot_name/1)
  def call_slots(single), do: [slot_name(single)]

  defp slot_name({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: Atom.to_string(name)
  defp slot_name(_), do: nil

  # --- Patterns --------------------------------------------------------------------------------------------------------

  # The scope with pat's names bound to the parts of the value of src (read in src_scope)
  defp bind_pattern(pat, src, src_scope, scope) do
    Enum.reduce(pattern_parts(pat, src), scope, fn {name, part}, sc ->
      Map.put(sc, name, {:src, fresh(), part, src_scope, info(part, src_scope)})
    end)
  end

  # [{name, code for its part of src}]
  defp pattern_parts(pat, src) do
    case pat do
      {:^, _, _} -> []
      {:_, _, ctx} when is_atom(ctx) -> []
      {name, _, ctx} when is_atom(name) and is_atom(ctx) -> [{Atom.to_string(name), src}]
      {:=, _, [a, b]} -> pattern_parts(a, src) ++ pattern_parts(b, src)
      {a, b} -> pattern_parts({:{}, [], [a, b]}, src)
      {:{}, _, elems} -> elems |> Enum.with_index() |> Enum.flat_map(fn {p, i} -> pattern_parts(p, part(src, {:elem, i})) end)
      [{:|, _, [h, t]}] -> pattern_parts(h, {:hd, [], [src]}) ++ pattern_parts(t, {:tl, [], [src]})
      list when is_list(list) -> list |> list_pattern() |> list_parts(src, 0)
      {:%{}, _, pairs} -> Enum.flat_map(pairs, fn {k, p} -> pattern_parts(p, part(src, {:key, map_key(k)})) end)
      {:%, _, _} -> fail("The browser can't match a struct")
      {:<>, _, [prefix, rest]} when is_binary(prefix) -> pattern_parts(rest, call(:String, :slice, [src, String.length(prefix), 1_000_000_000]))
      lit when is_binary(lit) or is_number(lit) or is_atom(lit) -> []
      _ -> cant_match(pat)
    end
  end

  defp list_pattern(list) do
    case List.last(list) do
      {:|, _, [last, tail]} -> {Enum.drop(list, -1) ++ [last], tail}
      _ -> {list, nil}
    end
  end

  defp list_parts({items, tail}, src, from) do
    heads = items |> Enum.with_index(from) |> Enum.flat_map(fn {p, i} -> pattern_parts(p, call(:Enum, :at, [src, i])) end)
    if tail, do: heads ++ pattern_parts(tail, call(:Enum, :drop, [src, length(items)])), else: heads
  end

  defp cant_match(pat), do: fail("The browser can't match the pattern #{show(pat)}; use a cond, or match on it before it meets state")

  defp map_key(k) when is_atom(k) or is_binary(k) or is_number(k), do: k
  defp map_key(k), do: cant_match(k)

  defp call(mod, f, args), do: {{:., [], [{:__aliases__, [], [mod]}, f]}, [], args}
  defp both(true, b), do: b
  defp both(a, true), do: a
  defp both(a, b), do: {:&&, [], [a, b]}

  # Code that says whether src matches pat; true when it always does
  defp pattern_test(pat, src) do
    case pat do
      {:_, _, ctx} when is_atom(ctx) -> true
      {name, _, ctx} when is_atom(name) and is_atom(ctx) -> true
      {:^, _, [v]} -> {:===, [], [src, v]}
      {:=, _, [a, b]} -> both(pattern_test(a, src), pattern_test(b, src))
      {a, b} -> pattern_test({:{}, [], [a, b]}, src)
      {:{}, _, elems} -> Enum.reduce(Enum.with_index(elems), size_test(src, length(elems)), fn {p, i}, acc -> both(acc, pattern_test(p, part(src, {:elem, i}))) end)
      [] -> {:===, [], [src, []]}
      list when is_list(list) -> list_test(list_pattern(list), src)
      {:%{}, _, pairs} -> Enum.reduce(pairs, map_test(src), fn {k, p}, acc -> acc |> both(key_test(src, map_key(k))) |> both(pattern_test(p, part(src, {:key, k}))) end)
      {:<>, _, [prefix, rest]} when is_binary(prefix) -> {:is_binary, [], [src]} |> both(call(:String, :starts_with?, [src, prefix])) |> both(pattern_test(rest, src))
      lit when is_binary(lit) or is_number(lit) or is_atom(lit) -> {:===, [], [src, lit]}
      {:-, _, [n]} when is_number(n) -> {:===, [], [src, -n]}
      _ -> cant_match(pat)
    end
  end

  defp size_test({:{}, _, elems}, n), do: length(elems) == n
  defp size_test({_, _}, n), do: n == 2
  defp size_test(src, n), do: {:__lyn_size__, [], [src, n]}

  defp list_test({items, tail}, src) do
    size = if tail, do: {:__lyn_min_size__, [], [src, length(items)]}, else: size_test(src, length(items))

    tests = items |> Enum.with_index() |> Enum.reduce(size, fn {p, i}, acc -> both(acc, pattern_test(p, call(:Enum, :at, [src, i]))) end)
    if tail, do: both(tests, pattern_test(tail, call(:Enum, :drop, [src, length(items)]))), else: tests
  end

  defp map_test({:%{}, _, _}), do: true
  defp map_test(src), do: {:is_map, [], [src]}

  defp key_test({:%{}, _, pairs}, k) when is_list(pairs) do
    if Keyword.keyword?(pairs) or Enum.all?(pairs, &match?({_, _}, &1)), do: Enum.any?(pairs, fn {pk, _} -> pk === k end), else: true
  end

  defp key_test(src, k), do: call(:Map, :has_key?, [src, k])

  # Code for a part of the value of ast: {:elem, i} of a tuple or {:key, k} of a map. Written out where ast says it, so
  # the parts a name doesn't need aren't read with it.
  defp part(ast, step) do
    case {ast, step} do
      {{:__block__, m, stmts}, _} when stmts != [] ->
        {:__block__, m, Enum.drop(stmts, -1) ++ [part(List.last(stmts), step)]}

      {{:{}, _, elems}, {:elem, i}} when i < length(elems) ->
        Enum.at(elems, i)

      {{a, b}, {:elem, i}} when i in [0, 1] ->
        elem({a, b}, i)

      {{:%{}, _, [{:|, _, [base, updates]}]}, {:key, k}} ->
        case List.keyfind(updates, k, 0) do
          {_, v} -> v
          nil -> part(base, step)
        end

      {{:%{}, _, pairs}, {:key, k}} when is_list(pairs) ->
        case List.keyfind(pairs, k, 0) do
          {_, v} -> v
          nil -> if Enum.all?(pairs, fn {pk, _} -> is_atom(pk) or is_binary(pk) end), do: nil, else: part_of(ast, step)
        end

      {{kw, m, [test, blocks]}, _} when kw in [:if, :unless] and is_list(blocks) ->
        if structured?(ast), do: {kw, m, [test, Enum.map(blocks, fn {k, b} -> {k, part(b, step)} end)]}, else: part_of(ast, step)

      {{:cond, m, [[do: clauses]]}, _} ->
        if structured?(ast), do: {:cond, m, [[do: map_clauses(clauses, step)]]}, else: part_of(ast, step)

      {{:case, m, [subj, [do: clauses]]}, _} ->
        if structured?(ast), do: {:case, m, [subj, [do: map_clauses(clauses, step)]]}, else: part_of(ast, step)

      {nil, {:key, _}} ->
        nil

      _ ->
        part_of(ast, step)
    end
  end

  defp map_clauses(clauses, step), do: Enum.map(clauses, fn {:->, m, [l, b]} -> {:->, m, [l, part(b, step)]} end)

  defp part_of(ast, {:elem, i}), do: {:elem, [], [ast, i]}
  defp part_of(ast, {:key, k}), do: {{:., [], [Access, :get]}, [], [ast, k]}

  # Whether ast writes out a tuple or a map, in some branch
  defp structured?(ast) do
    case ast do
      {:__block__, _, stmts} when stmts != [] -> structured?(List.last(stmts))
      {kw, _, [_, blocks]} when kw in [:if, :unless] and is_list(blocks) -> Enum.any?(blocks, fn {_, b} -> structured?(b) end)
      {:cond, _, [[do: clauses]]} -> Enum.any?(clauses, fn {:->, _, [_, b]} -> structured?(b) end)
      {:case, _, [_, [do: clauses]]} -> Enum.any?(clauses, fn {:->, _, [_, b]} -> structured?(b) end)
      {:{}, _, _} -> true
      {:%{}, _, _} -> true
      {_, _} -> true
      _ -> false
    end
  end

  # What a name stands for, when it is written out: {code, the scope it is written in}
  defp look({name, _, ctx} = var, sc) when is_atom(name) and is_atom(ctx) do
    case Map.get(sc, Atom.to_string(name)) do
      {:src, _, ast, in_scope, _} -> look(ast, in_scope)
      {:let, _, _, ast, in_scope, _} -> look(ast, in_scope)
      {:handler, key} -> Map.get(get(:handlers), key, {var, sc})
      _ -> {var, sc}
    end
  end

  defp look({:__block__, _, [one]}, sc), do: look(one, sc)
  defp look(ast, sc), do: {ast, sc}

  # --- Expressions the browser computes --------------------------------------------------------------------------------

  @doc "The expression as the browser computes it, with every name resolved and every choice an `if`."
  def value(ast, sc) do
    case ast do
      {_, meta, _} -> at(meta)
      _ -> :ok
    end

    if not handler_mode?() and worth_wrapping?(ast) and static?(ast, sc) do
      static(ast, sc)
    else
      value1(ast, sc)
    end
  end

  defp worth_wrapping?({:fn, _, _}), do: false
  defp worth_wrapping?({:&, _, _}), do: false
  defp worth_wrapping?({_, _, _} = ast), do: not jsx_inside?(ast)
  defp worth_wrapping?(_), do: false

  # What the server knows: the browser computes it from the props it gets, or gets the result when it can't
  defp static(ast, sc) do
    saved = {get(:line), get(:column)}

    form =
      if children?(ast, sc) do
        value1(ast, sc)
      else
        try do
          value1(ast, sc)
        rescue
          _ in CompileError -> nil
        end
      end

    {line, column} = saved
    Process.put(:lyn_flow, %{st() | line: line, column: column})
    {:__lyn_static__, [line: line, column: column], [ast, sc, form || {:__lyn_server__, [], [code(ast, sc)]}]}
  end

  defp children?(ast, sc) do
    case look(ast, sc) do
      {{name, _, ctx}, in_scope} when is_atom(name) and is_atom(ctx) -> match?({:children, _}, Map.get(in_scope, Atom.to_string(name)))
      _ -> false
    end
  end

  defp value1(ast, sc) do
    case ast do
      {:__block__, _, []} ->
        nil

      {:__block__, _, [one]} ->
        value(one, sc)

      {:__block__, _, stmts} ->
        block(stmts, sc, &value/2)

      {:__lyn_none__, _, _} ->
        ast

      {:__lyn_serve__, _, [src]} ->
        {:__lyn_server__, [], [code(src, sc)]}

      {name, meta, ctx} when is_atom(name) and is_atom(ctx) ->
        case jsx_of(ast) do
          nil -> name_value(Atom.to_string(name), meta, sc)
          %Element{is_component: true} = el -> component(el, sc)
          el -> {:__lyn_jsx__, meta, [element(el, sc)]}
        end

      {:|>, _, [left, right]} ->
        value(pipe(left, right), sc)

      {kw, _, args} when kw in [:if, :unless, :cond, :case, :with] and is_list(args) ->
        choice(ast, sc, &value/2)

      {:for, _, args} when is_list(args) ->
        value(comprehension(args), sc)

      {op, meta, [a, b]} when op in [:and, :&&] ->
        left = if static?(a, sc) or jsx_inside?(a), do: condition(a, sc), else: value(a, sc)
        {op, meta, [left, value(b, sc)]}

      {op, meta, [a]} when op in [:not, :!] ->
        {op, meta, [condition(a, sc)]}

      {:=, _, _} ->
        if handler_mode?(), do: assignment(ast, sc) |> elem(0), else: fail("The browser can't follow an assignment inside an expression; assign #{show(ast)} on a line of its own")

      {:fn, meta, clauses} ->
        {:fn, meta, function(clauses, sc)}

      {:&, _, [_]} ->
        value(capture(ast), sc)

      {{:., _, [Access, :get]}, meta, [obj, key]} ->
        field(ast, meta, obj, key, {:key, key}, sc)

      {{:., _, [{:__aliases__, _, mod}, f]}, meta, args} when is_atom(f) ->
        module_call(Enum.map_join(mod, ".", &Atom.to_string/1), f, meta, args, ast, sc)

      {{:., dm, [target, f]}, meta, []} when is_atom(f) ->
        if Keyword.get(meta, :no_parens, false) and not browser_thing?(target, sc) do
          field(ast, meta, target, Atom.to_string(f), {:key, f}, sc)
        else
          {{:., dm, [value(target, sc), f]}, meta, []}
        end

      {{:., dm, [target, f]}, meta, args} when is_atom(f) ->
        {{:., dm, [value(target, sc), f]}, meta, values(args, sc)}

      {{:., _, [f]}, meta, args} ->
        apply_fn(f, args, meta, sc)

      {:elem, meta, [obj, i]} when is_integer(i) ->
        case step_into(obj, {:elem, i}, sc) do
          {src, in_scope} -> value(src, in_scope)
          nil -> {:elem, meta, [value(obj, sc), i]}
        end

      {:then, _, [x, f]} ->
        value({{:., [], [f]}, [], [x]}, sc)

      {sigil, _, _} when sigil in [:sigil_w, :sigil_W, :sigil_s, :sigil_S] ->
        sigil(ast)

      {:<<>>, meta, parts} ->
        {:<<>>, meta, Enum.map(parts, &interpolated(&1, sc))}

      {:%{}, meta, [{:|, um, [base, updates]}]} ->
        {:%{}, meta, [{:|, um, [value(base, sc), pairs(updates, sc)]}]}

      {:%{}, meta, kvs} ->
        {:%{}, meta, pairs(kvs, sc)}

      {:{}, meta, elems} ->
        {:{}, meta, values(elems, sc)}

      {size, meta, [x, n]} when size in [:__lyn_size__, :__lyn_min_size__] ->
        {size, meta, [value(x, sc), n]}

      {:try, meta, [blocks]} ->
        if handler_mode?(), do: try_in_handler(meta, blocks, sc), else: cant_run("try")

      {:__aliases__, _, _} ->
        ast

      {name, meta, args} when is_atom(name) and is_list(args) ->
        function_call(name, meta, args, sc)

      {a, b} ->
        {value(a, sc), value(b, sc)}

      list when is_list(list) ->
        case List.last(list) do
          {:|, m, [last, tail]} -> {:++, m, [values(Enum.drop(list, -1) ++ [last], sc), value(tail, sc)]}
          _ -> if list != [] and Keyword.keyword?(list), do: pairs(list, sc), else: values(list, sc)
        end

      lit when is_number(lit) or is_binary(lit) or is_atom(lit) ->
        lit

      _ ->
        fail("The browser can't run #{show(ast)}")
    end
  end

  defp values(list, sc), do: Enum.map(list, &value(&1, sc))
  defp pairs(kvs, sc), do: Enum.map(kvs, fn {k, v} -> {if(is_atom(k) or is_binary(k), do: k, else: value(k, sc)), value(v, sc)} end)

  defp interpolated({:"::", m, [{{:., _, [Kernel, :to_string]} = f, fm, [inner]}, type]}, sc), do: {:"::", m, [{f, fm, [value(inner, sc)]}, type]}
  defp interpolated({:"::", m, [inner, {:binary, _, _} = type]}, sc), do: {:"::", m, [value(inner, sc), type]}
  defp interpolated(s, _sc) when is_binary(s), do: s
  defp interpolated(_, _), do: cant_run("binary syntax")

  defp cant_run(what), do: fail("The browser can't run #{what}. Compute it in a server function, or before it meets state")

  defp show(ast), do: ast |> Macro.to_string() |> String.replace(~r/\s+/, " ") |> String.slice(0, 60)

  defp pipe(left, right) do
    case right do
      {{:., _, _} = f, m, args} when is_list(args) -> {f, m, [left | args]}
      {f, m, args} when is_atom(f) and is_list(args) -> {f, m, [left | args]}
      {f, m, ctx} when is_atom(f) and is_atom(ctx) -> {f, m, [left]}
      _ -> fail("The browser can't pipe into #{show(right)}")
    end
  end

  defp sigil(ast) do
    if free(ast) == MapSet.new() and not interpolation?(ast) do
      {v, _} = Code.eval_quoted(ast)
      v
    else
      cant_run("a sigil with an interpolation")
    end
  end

  defp interpolation?({_, _, [{:<<>>, _, parts}, _]}), do: not Enum.all?(parts, &is_binary/1)

  # window, e.target, a DOM element: what the browser gives, not data
  defp browser_thing?(target, sc) do
    case target do
      {name, _, ctx} when is_atom(name) and is_atom(ctx) ->
        case Map.get(sc, Atom.to_string(name)) do
          {:plain, _} -> true
          {:js, _, _} -> true
          nil -> true
          _ -> false
        end

      {{:., _, [inner, f]}, _, args} when is_atom(f) and is_list(args) ->
        browser_thing?(inner, sc)

      _ ->
        false
    end
  end

  defp name_value(name, meta, sc) do
    case Map.get(sc, name) do
      {:state, _} ->
        if handler_mode?(), do: {String.to_atom(name), meta, nil}, else: {:__lyn_state__, meta, [name]}

      {:runner, _} ->
        {String.to_atom(name), meta, nil}

      {:handler, key} ->
        if handler_mode?() do
          need_handler(key)
          {:__lyn_fnref__, meta, [key]}
        else
          {f, in_scope} = Map.fetch!(get(:handlers), key)
          value(f, in_scope)
        end

      {:local, key} ->
        {:__lyn_local__, meta, [key, []]}

      {:children, _} ->
        fail(
          "children is markup the server rendered, which the browser can't render again when state changes. " <>
            "Keep {children} in markup that stays, and show or hide the element around it: <div hidden={...}>{children}</div>"
        )

      {:src, uid, ast, in_scope, _} ->
        {:__lyn_derived__, meta, [uid, once({uid, get(:mode)}, fn -> value(ast, in_scope) end)]}

      {:let, uid, js, _, _, _} ->
        {:__lyn_let__, meta, [js, uid]}

      {:js, uid, js} ->
        {:__lyn_js__, meta, [js, uid]}

      {:plain, js} ->
        {String.to_atom(js), meta, nil}

      nil ->
        {String.to_atom(name), meta, nil}
    end
  end

  defp once(key, fun) do
    case Map.fetch(get(:resolved), key) do
      {:ok, v} ->
        v

      :error ->
        line = {get(:line), get(:column)}
        v = fun.()
        Process.put(:lyn_flow, %{st() | line: elem(line, 0), column: elem(line, 1), resolved: Map.put(get(:resolved), key, v)})
        v
    end
  end

  # obj[key] and obj.key: from a value the server sends, only that field is read
  defp field(_ast, meta, obj, key, step, sc) do
    const = is_binary(key) or is_atom(key)

    case const && step_into(obj, step, sc) do
      {src, in_scope} ->
        value(src, in_scope)

      _ ->
        from = value(obj, sc)

        case bare(from) do
          {:__lyn_local__, _, [name, path]} when const and key != nil ->
            {:__lyn_local__, meta, [name, path ++ [to_string(key)]]}

          _ ->
            {{:., meta, [Access, :get]}, meta, [from, value(key, sc)]}
        end
    end
  end

  defp bare({:__lyn_static__, _, [_, _, form]}), do: bare(form)
  defp bare({:__lyn_derived__, _, [_, v]}), do: bare(v)
  defp bare(v), do: v

  # The code of a part of obj, when obj is written out somewhere the compiler can see
  defp step_into(obj, step, sc) do
    {ast, in_scope} = look(obj, sc)

    cond do
      structured?(ast) ->
        {part(ast, step), in_scope}

      true ->
        case ast do
          {{:., _, [{:__aliases__, _, [:Map]}, :put]}, _, [base, k, v]} when is_atom(k) or is_binary(k) ->
            if step == {:key, k}, do: {v, in_scope}, else: {part_of(base, step), in_scope}

          _ ->
            nil
        end
    end
  end

  defp module_call(mod, f, meta, args, ast, sc) do
    name = Atom.to_string(f)
    {{:., dm, [target, _]}, _, _} = ast

    cond do
      mod == "Map" and f in [:get, :fetch!] and length(args) == 2 and (is_atom(List.last(args)) or is_binary(List.last(args))) ->
        [obj, key] = args
        field(ast, meta, obj, key, {:key, key}, sc)

      mod == "Kernel" ->
        value({f, meta, args}, sc)

      mod == "Enum" and f == :map_join and length(args) == 3 ->
        [list, joiner, fun] = args
        value(call(:Enum, :join, [call(:Enum, :map, [list, fun]), joiner]), sc)

      mod == "Enum" and f == :map_join and length(args) == 2 ->
        value(call(:Enum, :join, [call(:Enum, :map, args)]), sc)

      true ->
        case ClientEmitter.module_fn(mod, name, length(args), get(:module_aliases)) do
          :ok -> {{:., dm, [target, f]}, meta, values(args, sc)}
          :no -> fail("The browser can't run #{mod}.#{name}/#{length(args)}. Compute it in a server function, or before it meets state")
        end
    end
  end

  defp function_call(name, meta, args, sc) do
    s = Atom.to_string(name)
    functions = get(:functions)

    cond do
      hook?(name) and not handler_mode?() ->
        no_hooks({name, meta, args})

      Map.get(functions, s) == :private and not ClientEmitter.kernel_fn?(s) ->
        fail("#{s}() is private (defp), so the browser can't call it. Make it a def, which checks its arguments, or compute the value before it meets state")

      Map.has_key?(functions, s) or ClientEmitter.kernel_fn?(s) or s == "navigate" or name in @operators or
        ClientEmitter.js_global?(s) or Map.has_key?(sc, s) or name == :__lyn_call_run__ ->
        {name, meta, values(args, sc)}

      true ->
        fail("The browser can't run #{s}/#{length(args)}. Compute it in a server function, or before it meets state")
    end
  end

  # f.(args)
  defp apply_fn(f, args, meta, sc) do
    case {handler_mode?(), f} do
      {true, {name, _, ctx}} when is_atom(name) and is_atom(ctx) ->
        case Map.get(sc, Atom.to_string(name)) do
          {:handler, key} ->
            need_handler(key)
            {{:., meta, [{:__lyn_fnref__, meta, [key]}]}, meta, values(args, sc)}

          _ ->
            {{:., meta, [value(f, sc)]}, meta, values(args, sc)}
        end

      _ ->
        case look(f, sc) do
          {{:fn, _, [{:->, _, [params, body]}]}, in_scope} when length(params) == length(args) ->
            key = {:call, f, args}
            if key in get(:inlining), do: fail("The browser can't run a function that calls itself here")
            set(:inlining, [key | get(:inlining)])

            inner =
              Enum.zip(params, args)
              |> Enum.reduce(in_scope, fn {p, arg}, acc -> bind_pattern(p, arg, sc, acc) end)

            out = value(body, inner)
            set(:inlining, tl(get(:inlining)))
            out

          _ ->
            {{:., meta, [value(f, sc)]}, meta, values(args, sc)}
        end
    end
  end

  defp capture({:&, m, [{:/, _, [{f, fm, _}, arity]}]}) when is_integer(arity) do
    params = for i <- Enum.take(1..9, arity), do: {:"_arg#{i}", [], nil}
    {:fn, m, [{:->, m, [params, {f, fm, params}]}]}
  end

  defp capture({:&, m, [body]}) do
    {body, count} =
      Macro.prewalk(body, 0, fn
        {:&, _, [i]}, n when is_integer(i) -> {{:"_arg#{i}", [], nil}, max(i, n)}
        node, n -> {node, n}
      end)

    {:fn, m, [{:->, m, [for(i <- Enum.take(1..9, count), do: {:"_arg#{i}", [], nil}), body]}]}
  end

  # A function's clauses, as one with plain parameters
  defp function(clauses, sc) do
    case clauses do
      [{:->, m, [params, body]}] ->
        {pats, guards} = split_when(params)

        if guards == [] and Enum.all?(pats, &always?/1) do
          {names, inner} =
            Enum.map_reduce(pats, sc, fn p, acc ->
              case p do
                {name, _, ctx} when is_atom(name) and is_atom(ctx) and name != :_ ->
                  param(Atom.to_string(name), acc)

                _ ->
                  {js, acc} = param("_p", acc)
                  {js, bind_pattern(p, {:_p, [], nil}, acc, acc)}
              end
            end)

          [{:->, m, [names, with_body(body, inner)]}]
        else
          by_case(clauses, m, length(pats), sc)
        end

      [{:->, m, [params, _]} | _] ->
        {pats, _} = split_when(params)
        by_case(clauses, m, length(pats), sc)
    end
  end

  defp by_case(clauses, m, arity, sc) do
    args = for i <- Enum.take(1..9, arity), do: {:"_p#{i}", [], nil}
    {names, inner} = Enum.map_reduce(args, sc, fn {n, _, _}, acc -> param(Atom.to_string(n), acc) end)

    clauses =
      Enum.map(clauses, fn {:->, cm, [params, body]} ->
        {pats, guards} = split_when(params)
        pat = if arity == 1, do: hd(pats), else: {:{}, [], pats}
        {:->, cm, [if(guards == [], do: [pat], else: [{:when, [], [pat | guards]}]), body]}
      end)

    subject = if arity == 1, do: hd(args), else: {:{}, [], args}
    [{:->, m, [names, with_body({:case, m, [subject, [do: clauses]]}, inner)]}]
  end

  defp with_body(body, sc), do: value(body, sc)

  # A pattern that matches whatever comes: names, and tuples of them
  defp always?(p) do
    case p do
      {name, _, ctx} when is_atom(name) and is_atom(ctx) -> true
      {:{}, _, elems} -> Enum.all?(elems, &always?/1)
      {a, b} -> always?(a) and always?(b)
      _ -> false
    end
  end

  defp param(name, sc) do
    if handler_mode?() do
      js = plain_name(name)
      {{String.to_atom(js), [], nil}, Map.put(sc, name, {:plain, js})}
    else
      js = js_name(name, sc)
      uid = fresh()
      {{String.to_atom(js), [uid: uid], nil}, Map.put(sc, name, {:js, uid, js})}
    end
  end

  # s and p are the state and the props in a handler's JavaScript, and a name of state means the state there
  defp plain_name(name), do: if(name in ["s", "p"] or MapSet.member?(get(:states), name), do: name <> "_", else: name)

  defp js_name(name, sc) do
    taken =
      Enum.any?(sc, fn
        {_, {:js, _, js}} -> js == name
        {_, {:let, _, js, _, _, _}} -> js == name
        _ -> false
      end)

    if taken or ClientEmitter.js_global?(name) or name in ["s", "p"], do: "#{name}_#{fresh()}", else: name
  end

  # --- Choices: if, unless, cond, case, with ---------------------------------------------------------------------------

  # `leaf` turns the code of a branch into what the browser runs: a value, a condition, or a handler's statements
  defp choice({kw, meta, args} = ast, sc, leaf) do
    at(meta)

    case {kw, args} do
      {:if, [test, blocks]} ->
        if_else(meta, test, blocks[:do], blocks[:else], sc, leaf)

      {:unless, [test, blocks]} ->
        if_else(meta, {:!, meta, [test]}, blocks[:do], blocks[:else], sc, leaf)

      {:cond, [[do: clauses]]} ->
        Enum.reduce(Enum.reverse(clauses), nil, fn {:->, m, [[test], body]}, rest ->
          fn -> if_else(m, test, body, rest && {:__lyn_lazy__, [], [rest]}, sc, leaf) end
        end).()

      {:case, [subject, [do: clauses]]} ->
        case_of(meta, subject, clauses, sc, leaf)

      {:with, args} ->
        with_chain(args, sc, leaf)

      _ ->
        fail("The browser can't run #{show(ast)}")
    end
  end

  defp branch(nil, _sc, leaf), do: leaf.(nil, %{})
  defp branch({:__lyn_lazy__, _, [f]}, _sc, _leaf), do: f.()
  defp branch(body, sc, leaf), do: leaf.(body, sc)

  defp if_else(meta, test, then, otherwise, sc, leaf) do
    case test do
      true ->
        branch(then, sc, leaf)

      {:=, _, [pat, rhs]} ->
        # if user = current_user() do ... user ... end
        {items, inner} = bind_let(pat, rhs, sc)
        seen = if match?({_, _, c} when is_atom(c), pat), do: pat, else: rhs
        wrap(items, {:if, meta, [condition(seen, if(seen == pat, do: inner, else: sc)), [do: branch(then, inner, leaf), else: branch(otherwise, sc, leaf)]]})

      _ ->
        {:if, meta, [condition(test, sc), [do: branch(then, sc, leaf), else: branch(otherwise, sc, leaf)]]}
    end
  end

  defp case_of(meta, subject, clauses, sc, leaf) do
    if static?(subject, sc) do
      # The server matches, with all of Elixir's patterns, and sends what the patterns took out of it
      clauses
      |> Enum.reverse()
      |> Enum.reduce(nil, fn {:->, m, [[head], body]}, rest ->
        {[pat], guards} = split_when([head])
        names = pattern_vars(pat)

        inner =
          Enum.reduce(names, sc, fn name, acc ->
            var = {String.to_atom(name), [], nil}
            {src, src_scope} = taken_out(pat, name, var, subject, m, sc)
            Map.put(acc, name, {:src, fresh(), src, src_scope, info(src, src_scope)})
          end)

        fn ->
          at(m)
          matches = if always_matches?(pat), do: true, else: condition({:match?, m, [without_names(pat), subject]}, sc)
          test = Enum.reduce(guards, matches, fn g, t -> if t == true, do: condition(g, inner), else: {:&&, m, [t, condition(g, inner)]} end)
          other = rest || fn -> branch(nil, sc, leaf) end
          if test == true, do: branch(body, inner, leaf), else: {:if, m, [test, [do: branch(body, inner, leaf), else: other.()]]}
        end
      end)
      |> then(& &1.())
    else
      {items, subject, inner_scope} = hold(subject, sc)

      clauses
      |> Enum.reverse()
      |> Enum.reduce(nil, fn {:->, m, [[head], body]}, rest ->
        fn ->
          at(m)
          {[pat], guards} = split_when([head])
          {shown, shown_scope} = if jsx_inside?(subject), do: {subject, inner_scope}, else: look_tuple(subject, inner_scope)
          inner = bind_pattern(pat, shown, shown_scope, inner_scope)
          matches = pattern_test(pat, shown)
          test = if matches == true, do: true, else: condition(matches, pin_scope(pat, shown_scope, inner_scope))
          test = Enum.reduce(guards, test, fn g, t -> if t == true, do: condition(g, inner), else: {:&&, m, [t, condition(g, inner)]} end)
          other = rest || fn -> branch(nil, sc, leaf) end
          if test == true, do: branch(body, inner, leaf), else: {:if, m, [test, [do: branch(body, inner, leaf), else: other.()]]}
        end
      end)
      |> then(&wrap(items, &1.()))
      |> tap(fn _ -> at(meta) end)
    end
  end

  defp always_matches?({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: true
  defp always_matches?(_), do: false

  # A name in a pattern on a value the server has: the value itself, or what the pattern took out of it
  defp taken_out(pat, name, var, subject, m, sc) do
    if always_matches?(pat) do
      _ = name
      {subject, sc}
    else
      take = {:case, m, [subject, [do: [{:->, m, [[only(pat, name)], var]}, {:->, m, [[{:_, [], nil}], nil]}]]]}
      {{:__lyn_serve__, m, [take]}, sc}
    end
  end

  # {x, x} matches two parts that are the same; other names say nothing about whether a pattern matches
  defp without_names(pat) do
    {_, all} =
      Macro.prewalk(pat, [], fn
        {n, _, ctx} = node, acc when is_atom(n) and is_atom(ctx) -> {node, [n | acc]}
        node, acc -> {node, acc}
      end)

    if Enum.uniq(all -- [:_]) == all -- [:_], do: only(pat, nil), else: pat
  end

  # pat with the other names as _, so nothing is said to be unused
  defp only({:^, _, _} = pin, _name), do: pin
  defp only({n, m, ctx}, name) when is_atom(n) and is_atom(ctx), do: {if(Atom.to_string(n) == name, do: n, else: :_), m, ctx}
  defp only({:"::", m, [inner, type]}, name), do: {:"::", m, [only(inner, name), type]}
  defp only({f, m, args}, name) when is_list(args), do: {f, m, only(args, name)}
  defp only({a, b}, name), do: {only(a, name), only(b, name)}
  defp only(list, name) when is_list(list), do: Enum.map(list, &only(&1, name))
  defp only(other, _name), do: other

  # Whether the tuple or map a name stands for is written out: match its parts one by one
  defp look_tuple(subject, sc) do
    {ast, in_scope} = look(subject, sc)

    case ast do
      {a, b} -> {{a, b}, in_scope}
      {:{}, _, _} -> {ast, in_scope}
      _ -> {subject, sc}
    end
  end

  # ^name in a pattern reads the scope the case is in
  defp pin_scope(pat, shown_scope, sc) do
    Enum.reduce(pins(pat, MapSet.new()), shown_scope, fn name, acc -> if is_binary(name) and sc[name], do: Map.put(acc, name, sc[name]), else: acc end)
  end

  # The subject of a case is computed once: as it is when it's cheap to repeat, else in a name of its own
  defp hold(subject, sc) do
    case subject do
      {:__block__, _, [one]} -> hold(one, sc)
      {name, _, ctx} when is_atom(name) and is_atom(ctx) -> {[], subject, sc}
      {a, b} -> hold_parts([a, b], sc, fn [x, y] -> {x, y} end)
      {:{}, m, elems} -> hold_parts(elems, sc, &{:{}, m, &1})
      lit when is_number(lit) or is_binary(lit) or is_atom(lit) -> {[], subject, sc}
      _ ->
        name = "_cv#{fresh()}"
        {items, inner} = bind_let({String.to_atom(name), [], nil}, subject, sc)
        {items, {String.to_atom(name), [], nil}, inner}
    end
  end

  defp hold_parts(elems, sc, build) do
    if handler_mode?() do
      {items, held, inner} =
        Enum.reduce(elems, {[], [], sc}, fn e, {items, held, acc} ->
          {i, h, inner} = hold(e, acc)
          {items ++ i, held ++ [h], inner}
        end)

      {items, build.(held), inner}
    else
      {[], build.(elems), sc}
    end
  end

  defp wrap([], body), do: body
  defp wrap(items, body), do: {:__lyn_do__, [], [items, body]}

  # Binds the names of pat to rhs, computed once: [{:let, js name, uid, expression}] and the scope after it
  defp bind_let(pat, rhs, sc) do
    case pat do
      {name, _, ctx} when is_atom(name) and is_atom(ctx) ->
        s = Atom.to_string(name)

        cond do
          name == :_ ->
            {[], sc}

          handler_mode?() ->
            js = plain_name(s)
            {[{:let, js, 0, value(rhs, sc)}], Map.put(sc, s, {:plain, js})}

          true ->
            js = js_name(s, sc)
            uid = fresh()
            v = value(rhs, sc)
            set(:lets, Map.put(get(:lets), uid, v))
            {[{:let, js, uid, v}], Map.put(sc, s, {:let, uid, js, rhs, sc, info(rhs, sc)})}
        end

      _ ->
        if structured?(rhs) or match?({n, _, c} when is_atom(n) and is_atom(c), rhs) do
          {[], bind_pattern(pat, rhs, sc, sc)}
        else
          name = "_t#{fresh()}"
          var = {String.to_atom(name), [], nil}
          {items, inner} = bind_let(var, rhs, sc)
          {items, bind_pattern(pat, var, inner, inner)}
        end
    end
  end

  defp with_chain(args, sc, leaf) do
    {opts, clauses} = List.pop_at(args, -1)
    if not Keyword.keyword?(opts || nil), do: fail("The browser can't run this with")
    other = {:_w, [], nil}

    ast =
      Enum.reduce(Enum.reverse(clauses), opts[:do], fn
        {:<-, m, [pat, rhs]}, rest ->
          otherwise = if opts[:else], do: {:case, m, [other, [do: opts[:else]]]}, else: other
          if always_matches?(pat), do: {:__block__, m, [{:=, m, [pat, rhs]}, rest]}, else: {:case, m, [rhs, [do: [{:->, m, [[pat], rest]}, {:->, m, [[other], otherwise]}]]]}

        {_, m, _} = stmt, rest ->
          {:__block__, m, [stmt, rest]}
      end)

    branch(ast, sc, leaf)
  end

  defp comprehension(args) do
    {opts, gens} = List.pop_at(args, -1)
    if not (Keyword.keyword?(opts) and Keyword.keys(opts) == [:do]), do: cant_run("a for with into:, reduce: or uniq:")

    case gens do
      [{:<-, m, [pat, list]}] ->
        if always?(pat), do: {{:., m, [{:__aliases__, m, [:Enum]}, :map]}, m, [list, {:fn, m, [{:->, m, [[pat], opts[:do]]}]}]}, else: for_rest(gens, opts[:do])

      _ ->
        for_rest(gens, opts[:do])
    end
  end

  defp for_rest([], body), do: [body]

  defp for_rest([{:<-, m, [pat, list]} | rest], body) do
    {pats, _} = split_when([pat])
    inner = for_rest(rest, body)
    clauses = [{:->, m, [[pat], inner]}] ++ if(always?(hd(pats)) and pats == [pat], do: [], else: [{:->, m, [[{:_, [], nil}], []]}])
    {{:., m, [{:__aliases__, m, [:Enum]}, :flat_map]}, m, [list, {:fn, m, clauses}]}
  end

  defp for_rest([{:=, m, _} = stmt | rest], body), do: {:__block__, m, [stmt, for_rest(rest, body)]}
  defp for_rest([filter | rest], body), do: {:if, [], [filter, [do: for_rest(rest, body), else: []]]}

  # Statements in a branch or a function, the last of which is the value
  defp block(stmts, sc, leaf) do
    {init, [last]} = Enum.split(stmts, -1)

    {items, inner} =
      Enum.reduce(init, {[], sc}, fn stmt, {items, acc} ->
        case stmt do
          {_, m, _} -> at(m)
          _ -> :ok
        end

        case stmt do
          {:=, _, [pat, rhs]} ->
            if handler_mode?() do
              {js, acc2} = assignment(stmt, acc)
              {items ++ [{:run, js}], acc2}
            else
              no_hooks(rhs)
              {more, acc2} = bind_let(pat, rhs, acc)
              {items ++ more, acc2}
            end

          _ ->
            if handler_mode?() or page_calls(stmt) != [], do: {items ++ [{:run, value(stmt, acc)}], acc}, else: {items, acc}
        end
      end)

    if handler_mode?() do
      # A handler keeps its statements in order, with its own variables
      {:__block__, [], Enum.map(items, fn {:run, js} -> js end) ++ [leaf.(last, inner)]}
    else
      wrap(items, leaf.(last, inner))
    end
  end

  # --- Event handlers --------------------------------------------------------------------------------------------------

  # x = ... in a handler: changes state, or a variable of the handler
  defp assignment({:=, m, [lhs, rhs]}, sc) do
    case lhs do
      {name, _, ctx} when is_atom(name) and is_atom(ctx) ->
        s = Atom.to_string(name)
        changed_twice(s, sc)

        if match?({:state, _}, Map.get(sc, s)) or name == :_ do
          {{:=, m, [lhs, value(rhs, sc)]}, sc}
        else
          js = plain_name(s)
          {{:=, m, [{String.to_atom(js), [], nil}, value(rhs, sc)]}, Map.put(sc, s, {:plain, js})}
        end

      {{:., dm, [target, f]}, fm, args} ->
        {{:=, m, [{{:., dm, [value(target, sc), f]}, fm, args}, value(rhs, sc)]}, sc}

      _ ->
        # {:ok, saved} = save(draft)
        tmp = {:"_t#{fresh()}", [], nil}
        {first, sc1} = assignment({:=, m, [tmp, rhs]}, sc)

        {more, sc2} =
          Enum.map_reduce(pattern_parts(lhs, tmp), sc1, fn {name, src}, acc -> assignment({:=, m, [{String.to_atom(name), [], nil}, src]}, acc) end)

        # {:ok, _} = ... raises when it gets something else
        {:=, _, [var, _]} = first
        read_tmp = Map.put(%{}, Atom.to_string(elem(tmp, 0)), {:plain, Atom.to_string(elem(var, 0))})
        check = if always?(lhs), do: [], else: [{:__lyn_match__, m, [condition(pattern_test(lhs, tmp), Map.merge(sc, read_tmp)), show(lhs)]}]
        {{:__lyn_seq__, m, [[first | check ++ more]]}, sc2}
    end
  end

  # (a parameter of the handler with that name is another variable)
  defp changed_twice(name, sc) do
    meta = Map.get(sc, :computed, %{})[name]

    if meta && not match?({:plain, _}, Map.get(sc, name)) do
      at(meta)

      fail(
        "state variable \"#{name}\" is computed in the component body and also changed in an event handler. " <>
          "Change it in one place: compute it in the body, or let handlers change it and compute a second variable from it"
      )
    end
  end

  defp try_in_handler(meta, blocks, sc) do
    blocks =
      Enum.map(blocks, fn
        {:rescue, clauses} ->
          {:rescue, Enum.map(clauses, &rescue_clause(&1, length(clauses), sc))}

        {k, body} when k in [:do, :after] ->
          {k, value(body, sc)}

        {k, _} ->
          fail("A handler's try can have rescue and after, not #{k}")
      end)

    {:try, meta, [blocks]}
  end

  # rescue e in RpcError -> ...: what a server function raised for the caller is the one kind the browser can tell apart
  defp rescue_clause({:->, m, [[head], body]}, count, sc) do
    at(m)

    {name, kinds} =
      case head do
        {:in, _, [{n, _, c}, kinds]} when is_atom(n) and is_atom(c) -> {n, List.wrap(kinds)}
        {n, _, c} when is_atom(n) and is_atom(c) -> {n, []}
        kinds -> {nil, List.wrap(kinds)}
      end

    rpc? = kinds != [] and Enum.all?(kinds, &match?({:__aliases__, _, [_ | _]}, &1)) and Enum.all?(kinds, &(&1 |> elem(2) |> List.last() == :RpcError))

    if kinds != [] and not rpc? and count > 1 do
      fail("The browser can tell RpcError from other errors, but not #{Enum.map_join(kinds, " or ", &show/1)}. Rescue it as e, and look at Exception.message(e)")
    end

    js = if name in [nil, :_], do: "_err", else: plain_name(Atom.to_string(name))
    inner = if name in [nil, :_], do: sc, else: Map.put(sc, Atom.to_string(name), {:plain, js})
    {:->, m, [[{String.to_atom(js), [], nil}, rpc?], value(body, inner)]}
  end

  @doc "The function that runs on an event, from the code in onClick={...}."
  def handler(ast, sc), do: with_mode(:handler, fn -> handler1(ast, sc) end)

  defp handler1(ast, sc) do
    case ast do
      {:__block__, _, [one]} ->
        handler1(one, sc)

      {:fn, meta, clauses} ->
        {:fn, meta, function(clauses, sc)}

      {:&, _, _} ->
        handler1(capture(ast), sc)

      {name, meta, ctx} when is_atom(name) and is_atom(ctx) ->
        case Map.get(sc, Atom.to_string(name)) do
          {:handler, key} ->
            {f, in_scope} = Map.fetch!(get(:handlers), key)
            handler1(f, in_scope)

          {:src, _, src, in_scope, _} ->
            handler1(src, in_scope)

          {:let, _, _, src, in_scope, _} ->
            handler1(src, in_scope)

          {:local, _} ->
            fail(
              "#{name} is a handler from the component's parent, and the browser renders this element again when state changes, " <>
                "which would lose it. Keep the element in markup that stays, and show or hide it: <button hidden={...} onClick={#{name}}>"
            )

          _ ->
            {:fn, meta, [{:->, meta, [[{:e, [], nil}], value(ast, sc)]}]}
        end

      {kw, meta, args} when kw in [:if, :unless, :cond, :case] and is_list(args) ->
        e = {:e, [], nil}
        inner = Map.put(sc, "e", {:plain, "e"})

        if chooses_function?(ast, sc) do
          {:fn, meta, [{:->, meta, [[e], choice(ast, inner, &run_handler(&1, &2, e))]}]}
        else
          {:fn, meta, [{:->, meta, [[e], value(ast, inner)]}]}
        end

      _ ->
        inner = Map.put(sc, "e", {:plain, "e"})
        {:fn, [], [{:->, [], [[{:e, [], nil}], value(ast, inner)]}]}
    end
  end

  defp run_handler(nil, _sc, _e), do: nil

  defp run_handler(ast, sc, e) do
    case handler1(ast, sc) do
      {:fn, _, [{:->, _, [[], body]}]} -> body
      {:fn, _, [{:->, _, [[{name, _, _}], body]}]} -> {:__block__, [], [{:__lyn_seq__, [], [[{:=, [], [{name, [], nil}, e]}]]}, body]}
      other -> other
    end
  end

  defp chooses_function?(ast, sc) do
    case ast do
      {:__block__, _, stmts} when stmts != [] -> chooses_function?(List.last(stmts), sc)
      {:fn, _, _} -> true
      {:&, _, _} -> true
      {kw, _, [_, blocks]} when kw in [:if, :unless] and is_list(blocks) -> Enum.any?(blocks, fn {_, b} -> chooses_function?(b, sc) end)
      {:cond, _, [[do: cl]]} -> Enum.any?(cl, fn {:->, _, [_, b]} -> chooses_function?(b, sc) end)
      {:case, _, [_, [do: cl]]} -> Enum.any?(cl, fn {:->, _, [_, b]} -> chooses_function?(b, sc) end)
      {name, _, ctx} when is_atom(name) and is_atom(ctx) -> match?({:handler, _}, Map.get(sc, Atom.to_string(name))) or match?({{:fn, _, _}, _}, look(ast, sc))
      _ -> false
    end
  end

  # A function the handlers call: compiled once, on its first use
  defp need_handler(key) do
    if not Map.has_key?(get(:handler_js), key) do
      set(:handler_js, Map.put(get(:handler_js), key, nil))
      line = {get(:line), get(:column)}
      {f, sc} = Map.fetch!(get(:handlers), key)
      v = with_mode(:handler, fn -> {:fn, elem(f, 1), function(elem(f, 2), sc)} end)
      Process.put(:lyn_flow, %{st() | line: elem(line, 0), column: elem(line, 1), handler_js: Map.put(get(:handler_js), key, v)})
    end
  end

  @doc "The functions written in the component that its browser code calls: `[{name, function}]`."
  def used_handlers, do: get(:handler_js) |> Enum.sort()

  @doc """
  Which of the component's functions (`stmts`, as `name = fn ... end` in their order) the server needs: those its own
  code (`asts`) calls, and those that one of these calls in turn.
  """
  def server_functions(stmts, asts) do
    {names, _} =
      stmts
      |> Enum.reverse()
      |> Enum.reduce({MapSet.new(), union(Enum.map(asts, &free/1))}, fn {:=, _, [{var, _, _}, f]}, {names, read} ->
        s = Atom.to_string(var)
        if MapSet.member?(read, s), do: {MapSet.put(names, s), MapSet.union(read, free(f))}, else: {names, read}
      end)

    names
  end

  # --- Conditions ------------------------------------------------------------------------------------------------------

  @doc "The expression where only its truth matters. What reads no state in it is the server's to decide."
  def condition(ast, sc) do
    case ast do
      {_, meta, _} -> at(meta)
      _ -> :ok
    end

    cond do
      ast in [nil, true, false] or is_number(ast) or is_binary(ast) or is_atom(ast) ->
        ast

      static?(ast, sc) ->
        {:__lyn_if__, [line: get(:line)], [decision(ast, sc)]}

      true ->
        case ast do
          {:__block__, _, [one]} ->
            condition(one, sc)

          {:__block__, _, [_ | _] = stmts} ->
            block(stmts, sc, &condition/2)

          {op, meta, [a, b]} when op in [:and, :&&, :or, :||] ->
            {op, meta, [condition(a, sc), condition(b, sc)]}

          {op, meta, [a]} when op in [:not, :!] ->
            {op, meta, [condition(a, sc)]}

          {kw, _, args} when kw in [:if, :unless, :cond, :case, :with] and is_list(args) ->
            choice(ast, sc, &condition/2)

          {:|>, _, [l, r]} ->
            condition(pipe(l, r), sc)

          {{:., _, [{:__aliases__, _, [:Kernel]}, f]}, m, args} when is_list(args) ->
            condition({f, m, args}, sc)

          {{:., _, [f]}, _, args} when is_list(args) ->
            case look(f, sc) do
              {{:fn, _, [{:->, _, [params, body]}]}, in_scope} when length(params) == length(args) ->
                if handler_mode?() do
                  value(ast, sc)
                else
                  inner = Enum.zip(params, args) |> Enum.reduce(in_scope, fn {p, arg}, acc -> bind_pattern(p, arg, sc, acc) end)
                  condition(body, inner)
                end

              _ ->
                value(ast, sc)
            end

          {name, meta, ctx} when is_atom(name) and is_atom(ctx) ->
            case Map.get(sc, Atom.to_string(name)) do
              {:src, uid, src, in_scope, _} ->
                {:__lyn_derived__, meta, [{uid, :if}, once({uid, :if, get(:mode)}, fn -> condition(src, in_scope) end)]}

              {:let, uid, _, src, in_scope, _} ->
                if decides?(src, in_scope), do: {:__lyn_derived__, meta, [{uid, :if}, once({uid, :if, get(:mode)}, fn -> condition(src, in_scope) end)]}, else: value(ast, sc)

              _ ->
                if jsx_of(ast), do: true, else: value(ast, sc)
            end

          {op, meta, [a, b]} when op in [:==, :===, :!=, :!==] ->
            compared(op, meta, a, b, sc)

          {f, _, [obj | _]} when f == :elem or f == {:., [], [Access, :get]} ->
            part_condition(ast, obj, sc)

          {{:., _, [Access, :get]}, _, [obj, _]} ->
            part_condition(ast, obj, sc)

          {{:., _, [obj, f]}, m, []} when is_atom(f) ->
            if Keyword.get(m, :no_parens, false), do: part_condition(ast, obj, sc), else: value(ast, sc)

          _ ->
            value(ast, sc)
        end
    end
  end

  # flags.show, where flags = %{show: admin and n > 0} is written out
  defp part_condition(ast, obj, sc) do
    step =
      case ast do
        {:elem, _, [_, i]} when is_integer(i) -> {:elem, i}
        {{:., _, [Access, :get]}, _, [_, k]} when is_atom(k) or is_binary(k) -> {:key, k}
        {{:., _, [_, f]}, _, []} when f != :get -> {:key, f}
        _ -> nil
      end

    case step && step_into(obj, step, sc) do
      {src, in_scope} -> condition(src, in_scope)
      _ -> value(ast, sc)
    end
  end

  # show == true: for what can only be true or false, the same as show
  defp compared(op, meta, a, b, sc) do
    {x, lit} =
      cond do
        is_boolean(b) -> {a, b}
        is_boolean(a) -> {b, a}
        true -> {nil, nil}
      end

    if lit != nil and yes_or_no?(x, sc) do
      c = condition(x, sc)
      if (op in [:==, :===]) == lit, do: c, else: {:!, meta, [c]}
    else
      {op, meta, [value(a, sc), value(b, sc)]}
    end
  end

  # Whether code can only give true or false
  defp yes_or_no?(ast, sc) do
    case look(ast, sc) do
      {b, _} when is_boolean(b) -> true
      {{op, _, [_, _]}, _} when op in @comparisons or op == :in -> true
      {{op, _, [_]}, _} when op in [:not, :!, :is_nil, :is_binary, :is_integer, :is_number, :is_list, :is_map, :is_boolean] -> true
      {{op, _, [a, b]}, s} when op in [:and, :or, :&&, :||] -> yes_or_no?(a, s) and yes_or_no?(b, s)
      {{kw, _, [_, blocks]}, s} when kw in [:if, :unless] and is_list(blocks) -> Keyword.has_key?(blocks, :else) and Enum.all?(blocks, fn {_, b} -> yes_or_no?(b, s) end)
      {{:cond, _, [[do: cl]]}, s} -> Enum.all?(cl, fn {:->, _, [_, b]} -> yes_or_no?(b, s) end)
      _ -> false
    end
  end

  # Whether code is made of conditions, so that its truth needs less than its value
  defp decides?(ast, sc) do
    case look(ast, sc) do
      {{op, _, args}, _} when op in [:and, :or, :&&, :||, :not, :!, :if, :unless, :cond, :case] and is_list(args) -> true
      {{op, _, [_, _]}, _} when op in @comparisons -> true
      _ -> false
    end
  end

  defp decision(ast, sc), do: ast |> code(sc) |> decision_of()

  defp decision_of(code) do
    case Map.fetch(get(:decision_ids), code) do
      {:ok, id} ->
        id

      :error ->
        id = fresh()
        Process.put(:lyn_flow, %{st() | decisions: [{id, code} | get(:decisions)], decision_ids: Map.put(get(:decision_ids), code, id)})
        id
    end
  end

  # Elixir code that computes ast at the end of the body, whatever its names have come to mean since
  defp code(ast, sc) do
    names =
      for name <- Enum.sort(Enum.filter(free(ast), &is_binary/1)), b = Map.get(sc, name) do
        case b do
          {kind, key} when kind in [:local, :children] ->
            set(:used, MapSet.put(get(:used), key))
            "#{name} = #{server_name(key)}"

          {:src, _, src, in_scope, _} ->
            "#{name} = #{code(src, in_scope)}"

          {:let, _, _, src, in_scope, _} ->
            "#{name} = #{code(src, in_scope)}"

          _ ->
            fail("The browser can't follow #{name} here")
        end
      end

    src = get(:emit).(Macro.prewalk(ast, fn
      {:__lyn_serve__, _, [x]} -> x
      node -> node
    end))

    if names == [], do: "(#{src})", else: "(fn -> #{Enum.join(names, "; ")}\n#{src} end).()"
  end

  @doc "The server's variable that keeps the value sent as `key`."
  def server_name(key), do: "lyn_l_" <> key
  def used?(key), do: MapSet.member?(get(:used), key)

  # --- Markup ----------------------------------------------------------------------------------------------------------

  defp element(%Element{} = el, sc) do
    attributes =
      Enum.map(el.attributes, fn
        %Attribute{kind: :expr, value: %Expr{ast: ast} = e} = a ->
          cond do
            Attribute.event_handler?(a) -> %{a | value: %{e | ast: handler(ast, sc), resolved: true}}
            a.name == "permission" -> permission(a, ast, sc)
            true -> %{a | value: %{e | ast: value(ast, sc), resolved: true}}
          end

        %Attribute{name: "permission", kind: :string, value: perm} = a ->
          permission(a, perm, sc)

        a ->
          a
      end)

    %{el | attributes: attributes, children: children(el.children, sc)}
  end

  defp children(list, sc) do
    Enum.map(list, fn
      %Element{} = c -> jsx_child(c, sc)
      %Expr{ast: ast} = e -> %{e | ast: value(ast, sc), resolved: true}
      text -> text
    end)
  end

  defp jsx_child(%Element{is_component: true} = c, sc), do: %Expr{ast: component(c, sc), resolved: true}
  defp jsx_child(c, sc), do: element(c, sc)

  # permission="x": the server decides
  defp permission(a, perm, sc) do
    test = {:is_allowed, [], [perm]}
    ast = with_mode(:render, fn -> condition(test, sc) end)
    %{a | kind: :expr, value: %Expr{ast: ast, resolved: true}}
  end

  @doc "The decision behind permission={perm}, as a condition."
  def permission_condition(perm, sc), do: condition({:is_allowed, [], [perm]}, sc)

  # A component in markup the browser renders: the browser gets its markup in its place. That works for one of this
  # file that has no state.
  defp component(%Element{tag: tag} = el, sc) do
    at(line: el.line)
    decl = Map.get(get(:components), tag)
    why = "<#{tag}> is in markup the browser renders again when state changes, and "

    cond do
      decl == nil ->
        fail(why <> "it comes from another file. Keep it in markup that stays, with the condition around what changes: <div hidden={...}><#{tag} /></div>")

      decl.stateful or decl.guarded ->
        fail(why <> "it has state or a permission of its own. Keep it in markup that stays, with the condition around what changes: <div hidden={...}><#{tag} /></div>")

      tag in get(:inlining) ->
        fail(why <> "it contains itself")

      true ->
        given =
          Map.new(el.attributes, fn
            %Attribute{kind: :expr, value: %Expr{ast: ast}} = a ->
              {a.name, ast}

            %Attribute{name: n, value: v} ->
              {n, v}
          end)

        inner =
          Enum.reduce(decl.params, %{}, fn p, acc ->
            b =
              cond do
                p.name == "children" and el.children != [] ->
                  kids = %Element{tag: "", is_fragment: true, children: el.children}
                  src = put_jsx(kids)
                  {:src, fresh(), src, sc, info(src, sc)}

                Map.has_key?(given, p.name) ->
                  {:src, fresh(), given[p.name], sc, info(given[p.name], sc)}

                true ->
                  {:src, fresh(), p.default_ast, %{}, info(p.default_ast, %{})}
              end

            Map.put(acc, p.name, b)
          end)

        outer = get(:inlining)
        set(:inlining, [tag | outer])
        ast = value(decl.body, inner)
        set(:inlining, outer)
        ast = keyed(ast, given, sc)

        case given do
          %{"permission" => perm} -> {:if, [], [permission_condition(perm, sc), [do: ast, else: nil]]}
          _ -> ast
        end
    end
  end

  defp keyed({:__lyn_jsx__, m, [%Element{is_fragment: false} = el]}, %{"key" => key}, sc) do
    if Enum.any?(el.attributes, &(&1.name == "key")) do
      {:__lyn_jsx__, m, [el]}
    else
      {:__lyn_jsx__, m, [%{el | attributes: [%Attribute{name: "key", kind: :expr, value: %Expr{ast: value(key, sc), resolved: true}} | el.attributes]}]}
    end
  end

  defp keyed(ast, _, _), do: ast

  defp put_jsx(el) do
    id = 1_000_000 + fresh()
    set(:jsx_nodes, Map.put(get(:jsx_nodes), id, el))
    {:"__LYN_JSX_#{id}__", [], nil}
  end

  # --- Page.title(), Page.head() and Page.redirect() in the body --------------------------------------------------------

  defp page_calls(ast) do
    {_, found} =
      Macro.prewalk(ast, [], fn
        {{:., _, [{:__aliases__, _, mod}, f]}, _, args} = node, acc when mod in [[:Page], [:Lyn, :Page]] and is_list(args) ->
          {node, if(f in (@page_kinds ++ [:meta, :status, :not_found]), do: [f | acc], else: acc)}

        node, acc ->
          {node, acc}
      end)

    found
  end

  @doc """
  What the page's title, head and redirects are in the browser, from the body's statements: `[{kind, expression}]`.
  `before` is the key of the title that applied before the component's own.
  """
  def page(stmts, before) do
    stmts =
      Enum.map(stmts, fn {ast, sc, line} ->
        set(:line, line)
        {ast |> meta_as_head() |> page_choices(), sc, line}
      end)

    {title, dynamic} =
      Enum.reduce(stmts, {@none, false}, fn {ast, sc, line}, {so_far, dyn} ->
        set(:line, line)

        case effect(ast, :title, dynamic?(ast, sc)) do
          {_, 0} -> {so_far, dyn}
          {src, _} -> {replace_none(value(src, sc), so_far), dyn or dynamic?(src, sc)}
          :server_only -> {{:__lyn_local__, [], [before, []]}, dyn}
        end
      end)

    titles = if dynamic, do: [{"title", replace_none(title, {:__lyn_local__, [], [before, []]})}], else: []

    others =
      for {ast, sc, line} <- stmts, dynamic?(ast, sc), kind <- [:head, :redirect], i <- each_call(ast, kind) do
        set(:line, line)
        {src, _} = effect(ast, {kind, i})
        if dynamic?(src, sc), do: [{Atom.to_string(kind), replace_none(value(src, sc), nil)}], else: []
      end

    for {ast, sc, line} <- stmts, f <- Enum.uniq(page_calls(ast)), f in [:status, :not_found], dynamic?(ast, sc) do
      set(:line, line)
      fail("Page.#{f}() is part of the server's answer, so it can't follow state. Decide it from props")
    end

    titles ++ List.flatten(others)
  end

  # Page.meta("description", d) as the Page.head() it is
  defp meta_as_head(ast) do
    Macro.prewalk(ast, fn
      {{:., dm, [{:__aliases__, am, mod}, :meta]}, m, [name, content]} = node when mod in [[:Page], [:Lyn, :Page]] ->
        if is_binary(name) or is_atom(name) do
          key = if Regex.match?(~r/^(?:og|article|book|profile|music|video|fb):/i, to_string(name)), do: "property", else: "name"
          head = "<meta #{key}=\"#{Lyn.Runtime.Html.escape(to_string(name))}\" content=\""
          {{:., dm, [{:__aliases__, am, mod}, :head]}, m, [{:<>, m, [head, {:<>, m, [{:escape_html, m, [{:to_string, m, [content]}]}, "\">"]}]}]}
        else
          node
        end

      node ->
        node
    end)
  end

  # n > 0 && Page.title("x") as an if
  defp page_choices(ast) do
    case ast do
      {op, m, [a, b]} when op in [:and, :&&] -> if page_calls(b) == [], do: ast, else: {:if, m, [a, [do: page_choices(b)]]}
      {op, m, [a, b]} when op in [:or, :||] -> if page_calls(b) == [], do: ast, else: {:if, m, [a, [do: nil, else: page_choices(b)]]}
      _ -> ast
    end
  end

  defp each_call(ast, kind) do
    n = Enum.count(page_calls(ast), &(&1 == kind))
    Enum.take(1..100, n)
  end

  # The statement as the value it gives the page, @none where it gives none, and how many calls were seen
  defp effect(ast, which, followed? \\ true) do
    effect(ast, which, @none, 0)
  catch
    {:unfollowed, kind, other} ->
      if followed?, do: fail("Page.#{kind}() can be inside if, unless, cond and case, not inside #{show(other)}: the browser couldn't follow it")
      :server_only
  end

  defp effect(ast, which, otherwise, n) do
    case page_choices(ast) do
      {{:., _, [{:__aliases__, _, mod}, f]}, _, [arg | _]} when mod in [[:Page], [:Lyn, :Page]] and f in @page_kinds ->
        case which do
          ^f -> {arg, n + 1}
          {^f, i} -> {if(i == n + 1, do: arg, else: otherwise), n + 1}
          _ -> {otherwise, n}
        end

      {:__block__, m, stmts} ->
        {out, value, n} =
          Enum.reduce(stmts, {[], otherwise, n}, fn
            {:=, _, _} = s, {acc, v, n} -> {acc ++ [s], v, n}
            s, {acc, v, n} -> effect(s, which, v, n) |> then(fn {v2, n2} -> {acc, v2, n2} end)
          end)

        {if(out == [], do: value, else: {:__block__, m, out ++ [value]}), n}

      {kw, m, [test, blocks]} when kw in [:if, :unless] and is_list(blocks) ->
        {a, n} = effect(blocks[:do], which, otherwise, n)
        {b, n} = effect(blocks[:else], which, otherwise, n)
        {{kw, m, [test, [do: a, else: b]]}, n}

      {:cond, m, [[do: clauses]]} ->
        {clauses, n} = effect_clauses(clauses, which, otherwise, n)
        {{:cond, m, [[do: clauses ++ [{:->, m, [[true], otherwise]}]]]}, n}

      {:case, m, [subject, [do: clauses]]} ->
        {clauses, n} = effect_clauses(clauses, which, otherwise, n)
        {{:case, m, [subject, [do: clauses]]}, n}

      other ->
        kind = if is_tuple(which), do: elem(which, 0), else: which

        if kind in page_calls(other), do: throw({:unfollowed, kind, other})

        {otherwise, n}
    end
  end

  defp effect_clauses(clauses, which, otherwise, n) do
    Enum.map_reduce(clauses, n, fn {:->, m, [head, body]}, n ->
      {v, n} = effect(body, which, otherwise, n)
      {{:->, m, [head, v]}, n}
    end)
  end

  defp replace_none(ast, with_this) do
    case ast do
      {:__lyn_none__, _, _} -> with_this
      {:__lyn_static__, m, [src, sc, form]} -> {:__lyn_static__, m, [src, sc, form]}
      {f, m, args} when is_list(args) -> {f, m, Enum.map(args, &replace_none(&1, with_this))}
      {a, b} -> {replace_none(a, with_this), replace_none(b, with_this)}
      {:let, js, uid, v} -> {:let, js, uid, v}
      list when is_list(list) -> Enum.map(list, &replace_none(&1, with_this))
      other -> other
    end
  end

  # --- What the browser reads, and when --------------------------------------------------------------------------------

  @doc "A formula for `test` (a condition/2) holding, on top of `guard`."
  def both_hold(guard, test), do: Bdd.f_and(guard, truth(test))
  def fails(guard, test), do: Bdd.f_and(guard, Bdd.f_not(truth(test)))

  @doc "Notes what the browser code `ast` reads, when it is reached under the formula `guard`."
  def read(ast, guard \\ 1)
  def read(_ast, 0), do: :ok

  def read(ast, guard) do
    case part_of_sent(ast, guard) do
      nil -> read1(ast, guard)
      places -> Enum.each(places, fn {key, path, g} -> need({:local, key, path}, Bdd.f_and(g, guard)) end)
    end
  end

  defp read1(ast, guard) do
    case ast do
      {:__lyn_static__, _, [_, _, form]} ->
        read(form, guard)

      {:__lyn_server__, _, [code]} ->
        need({:value, code}, guard)

      {:__lyn_js__, _, [_, uid]} ->
        with {:pair, places} <- Map.get(get(:origins), uid) do
          Enum.each(places, fn {key, path, g} -> need({:local, key, path}, Bdd.f_and(g, guard)) end)
        end

      {:elem, _, [{:__lyn_js__, _, _} = item, 1]} ->
        # (of {row, i}, i is no part of the row)
        if not places?({:elem, [], [item, 0]}), do: read(item, guard)

      {{:., _, [{:__aliases__, _, [:Enum]}, f]}, _, [list | rest]} when f in @each_item or (f in [:count, :empty?] and rest == []) ->
        {list, pair} =
          case bare(list) do
            {{:., _, [{:__aliases__, _, [:Enum]}, :with_index]}, _, [inner]} -> {inner, true}
            _ -> {list, false}
          end

        cond do
          not places?(list) -> Enum.each([list | rest], &read(&1, guard))
          pair -> read_pairs(items(list, guard), rest, guard)
          true -> read_each(f, items(list, guard), rest, guard)
        end

      {:length, _, [list]} ->
        if places?(list), do: items(list, guard), else: read(list, guard)

      {op, _, [a, b]} when op in [:==, :===, :!=, :!==] and (a == [] or b == []) ->
        list = if a == [], do: b, else: a
        if places?(list), do: items(list, guard), else: read(list, guard)

      {:__lyn_if__, _, [id]} ->
        need({:decision, id}, guard)

      {:__lyn_derived__, _, [uid, v]} ->
        first({:derived, uid, guard, get(:mode)}, fn -> read(v, guard) end)

      {:__lyn_let__, _, [_, uid]} ->
        first({:let, uid, guard, get(:mode)}, fn -> read(Map.fetch!(get(:lets), uid), guard) end)

      {:__lyn_do__, _, [items, body]} ->
        # A value is computed on its first use
        Enum.each(items, fn
          {:let, _, 0, v} -> read(v, guard)
          {:let, _, _, _} -> :ok
          {:run, v} -> read(v, guard)
        end)

        read(body, guard)

      {:__lyn_fnref__, _, [key]} ->
        first({:handler, key, guard}, fn -> with_mode(:handler, fn -> read(Map.fetch!(get(:handler_js), key), guard) end) end)

      {:__lyn_jsx__, _, [el]} ->
        read_jsx(el, guard)

      {:if, _, [test, blocks]} ->
        {yes, no} = outcomes(test)
        read(test, guard)
        read(blocks[:do], Bdd.f_and(guard, yes))
        read(blocks[:else], Bdd.f_and(guard, no))

      {op, _, [a, b]} when op in [:and, :&&] ->
        read(a, guard)
        read(b, Bdd.f_and(guard, elem(outcomes(a), 0)))

      {op, _, [a, b]} when op in [:or, :||] ->
        read(a, guard)
        read(b, Bdd.f_and(guard, elem(outcomes(a), 1)))

      {f, _, args} when is_list(args) ->
        if is_tuple(f), do: read(f, guard)
        Enum.each(args, &read(&1, guard))

      {a, b} ->
        read(a, guard)
        read(b, guard)

      list when is_list(list) ->
        Enum.each(list, &read(&1, guard))

      _ ->
        :ok
    end
  end

  # Where in the values the server sends an expression's value comes from: [{key, path, guard}], with "*" in a path for
  # the items of a list, or nil when it is computed. What finds that out reads the rest of the expression on the way
  # (the test of a filter), so of each row only the fields that are read get sent.
  defp part_of_sent(ast, guard) do
    case ast do
      {:__lyn_static__, _, [_, _, form]} ->
        part_of_sent(form, guard)

      {:__lyn_local__, _, [key, path]} ->
        set(:used, MapSet.put(get(:used), key))
        [{key, path, guard}]

      {:__lyn_js__, _, [_, uid]} ->
        case Map.get(get(:origins), uid) do
          {:pair, _} -> nil
          places -> places
        end

      {:__lyn_derived__, _, [_, v]} ->
        if places?(v), do: part_of_sent(v, guard)

      {:__lyn_let__, _, [_, uid]} ->
        v = Map.fetch!(get(:lets), uid)
        if places?(v), do: part_of_sent(v, guard)

      {:elem, _, [{:__lyn_js__, _, [_, uid]}, 0]} ->
        case Map.get(get(:origins), uid) do
          {:pair, places} -> places
          _ -> nil
        end

      {:if, _, [test, blocks]} ->
        if places?(ast) do
          {yes, no} = outcomes(test)
          read(test, guard)
          places_in(blocks[:do], Bdd.f_and(guard, yes)) ++ places_in(blocks[:else], Bdd.f_and(guard, no))
        end

      {op, _, [a, b]} when op in [:or, :||] ->
        if places?(ast), do: places_in(a, guard) ++ places_in(b, Bdd.f_and(guard, elem(outcomes(a), 1)))

      {{:., _, [Access, :get]}, _, [obj, key]} when is_binary(key) or is_atom(key) ->
        if places?(obj), do: obj |> part_of_sent(guard) |> deeper(to_string(key))

      {{:., _, [obj, field]}, _, []} when is_atom(field) ->
        if places?(obj), do: obj |> part_of_sent(guard) |> deeper(Atom.to_string(field))

      {{:., _, [{:__aliases__, _, [:Enum]}, f]}, _, [list | rest]} when f in @same_items ->
        if places?(list) do
          places = items(list, guard)
          read_each(f, places, rest, guard)
          places
        end

      {{:., _, [{:__aliases__, _, [:Enum]}, f]}, _, [list | rest]} when f in @one_item ->
        if places?(list) do
          places = items(list, guard)
          read_each(f, places, rest, guard)
          deeper(places, "*")
        end

      {{:., _, [{:__aliases__, _, [:List]}, f]}, _, [list]} when f in [:first, :last] ->
        if places?(list), do: list |> items(guard) |> deeper("*")

      {:hd, _, [list]} ->
        if places?(list), do: list |> items(guard) |> deeper("*")

      _ ->
        nil
    end
  end

  # Whether part_of_sent/2 would find places, without reading anything
  defp places?(ast) do
    case ast do
      empty when empty in [nil, []] -> true
      {:__lyn_static__, _, [_, _, form]} -> places?(form)
      {:__lyn_local__, _, _} -> true
      {:__lyn_js__, _, [_, uid]} -> is_list(Map.get(get(:origins), uid))
      {:__lyn_derived__, _, [_, v]} -> places?(v)
      {:__lyn_let__, _, [_, uid]} -> places?(Map.fetch!(get(:lets), uid))
      {:elem, _, [{:__lyn_js__, _, [_, uid]}, 0]} -> match?({:pair, _}, Map.get(get(:origins), uid))
      {:if, _, [_, blocks]} -> places?(blocks[:do]) and places?(blocks[:else])
      {op, _, [a, b]} when op in [:or, :||] -> places?(a) and places?(b)
      {{:., _, [Access, :get]}, _, [obj, key]} when is_binary(key) or is_atom(key) -> places?(obj)
      {{:., _, [obj, field]}, _, []} when is_atom(field) -> places?(obj)
      {{:., _, [{:__aliases__, _, [:Enum]}, f]}, _, [list | _]} when f in @same_items or f in @one_item -> places?(list)
      {{:., _, [{:__aliases__, _, [:List]}, f]}, _, [list]} when f in [:first, :last] -> places?(list)
      {:hd, _, [list]} -> places?(list)
      _ -> false
    end
  end

  defp places_in(empty, _guard) when empty in [nil, []], do: []
  defp places_in(ast, guard), do: part_of_sent(ast, guard)

  defp deeper(places, step), do: Enum.map(places, fn {key, path, g} -> {key, path ++ [step], g} end)

  # The places of a list, of which the browser gets as many items as there are, with none of their fields yet
  defp items(list, guard) do
    places = places_in(list, guard)
    Enum.each(places, fn {key, path, g} -> need({:local, key, path ++ ["*", :none]}, Bdd.f_and(g, guard)) end)
    places
  end

  # The other arguments of an Enum function, where a function gets the items of the list
  defp read_each(f, places, args, guard) do
    Enum.each(args, fn
      {:fn, _, [{:->, _, [[{_, [uid: uid], _}], body]}]} when f in @each_item ->
        set(:origins, Map.put(get(:origins), uid, deeper(places, "*")))
        read(body, guard)

      other ->
        # A function that isn't written out here, or a handler's: it may read any field
        if f in @each_item and match?({_, _, _}, other), do: Enum.each(deeper(places, "*"), fn {k, p, g} -> need({:local, k, p}, Bdd.f_and(g, guard)) end)
        read(other, guard)
    end)
  end

  # Enum.map(Enum.with_index(rows), fn {row, i} -> ... end)
  defp read_pairs(places, args, guard) do
    Enum.each(args, fn
      {:fn, _, [{:->, _, [[{_, [uid: uid], _}], body]}]} ->
        set(:origins, Map.put(get(:origins), uid, {:pair, deeper(places, "*")}))
        read(body, guard)

      other ->
        Enum.each(deeper(places, "*"), fn {k, p, g} -> need({:local, k, p}, Bdd.f_and(g, guard)) end)
        read(other, guard)
    end)
  end

  # When a condition can come out true, and when false. Within one render, a condition on state has one answer however
  # often it is asked; an event handler may have changed the state since.
  defp outcomes(test) do
    t = truth(test)
    if handler_mode?(), do: {decided(t), decided(Bdd.f_not(t))}, else: {t, Bdd.f_not(t)}
  end

  @doc "Notes what a handler reads that is on the page under `guard`. It runs later, when state may say otherwise."
  def read_handler(ast, guard), do: with_mode(:handler, fn -> read(ast, decided(guard)) end)

  defp read_jsx(%Element{} = el, guard) do
    guard =
      case Enum.find(el.attributes, &(&1.name == "permission")) do
        %Attribute{value: %Expr{ast: test}} ->
          read(test, guard)
          both_hold(guard, test)

        _ ->
          guard
      end

    Enum.each(el.attributes, fn
      %Attribute{name: "permission"} -> :ok
      %Attribute{kind: :expr, value: %Expr{ast: ast}} = a -> if Attribute.event_handler?(a), do: read_handler(ast, guard), else: read(ast, guard)
      _ -> :ok
    end)

    Enum.each(el.children, fn
      %Element{} = c -> read_jsx(c, guard)
      %Expr{ast: ast} -> read(ast, guard)
      _ -> :ok
    end)
  end

  defp need(what, guard), do: set(:reads, Map.update(get(:reads), what, guard, &Bdd.f_or(&1, guard)))

  defp first(key, fun) do
    if not MapSet.member?(get(:seen), key) do
      set(:seen, MapSet.put(get(:seen), key))
      fun.()
    end

    :ok
  end

  @doc "A name for a value the server sends that has none in the code."
  def value_key(code), do: "=" <> (:crypto.hash(:sha256, code) |> Base.url_encode64(padding: false) |> binary_part(0, 8))

  @doc """
  What the server has to send, and when: `%{nodes:, decisions:, reads:}` as Elixir code for
  `Lyn.Runtime.ComponentContext.send_reads/4`.
  """
  def sends do
    reads = get(:reads) |> Enum.map(fn {what, f} -> {what, decided(f)} end) |> Enum.reject(fn {_, f} -> f == 0 end) |> Enum.sort()
    nodes = reads |> Enum.flat_map(fn {_, f} -> Bdd.reachable(f) end) |> Map.new()
    asked = MapSet.new(Enum.map(nodes, fn {_, {v, _, _}} -> v end) ++ for({{:decision, id}, _} <- reads, do: id))
    decisions = for {id, code} <- Enum.sort(get(:decisions)), id in asked, do: "#{id} => fn -> #{code} end"

    entries =
      Enum.map(reads, fn
        {{:decision, id}, f} -> "{:decision, #{id}, #{f}}"
        {{:value, code}, f} -> "{:value, #{inspect(value_key(code))}, fn -> #{code} end, #{f}}"
        {{:local, key, path}, f} -> "{:local, #{inspect(key)}, #{inspect(path)}, #{server_name(key)}, #{f}}"
      end)

    %{nodes: inspect(nodes, limit: :infinity), decisions: "%{#{Enum.join(decisions, ", ")}}", reads: "[#{Enum.join(entries, ", ")}]"}
  end

  # --- Formulas --------------------------------------------------------------------------------------------------------

  defp decision?(id), do: not Map.has_key?(get(:atom_info), id)

  # What the server's answers must be for f to hold in some state
  defp decided(f) when f < 2, do: f

  defp decided(f) do
    open = f |> Bdd.support() |> Enum.reject(&decision?/1)
    possible = Bdd.f_and(f, consistent(open))
    Bdd.exists(possible, &(not decision?(&1)))
  end

  defp truth(ast) do
    case ast do
      x when x in [nil, false] -> 0
      {:__lyn_static__, _, [src, sc, _]} -> Bdd.var(decision(src, sc))
      {:__lyn_if__, _, [id]} -> Bdd.var(id)
      {:__lyn_derived__, _, [uid, v]} -> truth_once({uid, get(:mode)}, v)
      {:__lyn_let__, _, [_, uid]} -> truth_once({:let, uid}, Map.fetch!(get(:lets), uid))
      {:__lyn_do__, _, [items, body]} -> if Enum.any?(items, &match?({:let, _, 0, _}, &1)), do: atom({:once, fresh()}, nil), else: truth(body)
      {:__lyn_jsx__, _, _} -> 1
      {:__block__, _, [one]} -> truth(one)
      {op, _, [a, b]} when op in [:and, :&&] -> Bdd.f_and(truth(a), truth(b))
      {op, _, [a, b]} when op in [:or, :||] -> Bdd.f_or(truth(a), truth(b))
      {op, _, [a]} when op in [:not, :!] -> Bdd.f_not(truth(a))
      {:if, _, [t, blocks]} -> Bdd.ite(truth(t), truth(blocks[:do]), truth(blocks[:else]))
      {op, _, [a, b]} when op in [:==, :===] -> equal(a, b)
      {op, _, [a, b]} when op in [:!=, :!==] -> Bdd.f_not(equal(a, b))
      {:>, _, [a, b]} -> order(:gt, a, b)
      {:<, _, [a, b]} -> order(:lt, a, b)
      {:<=, _, [a, b]} -> Bdd.f_not(order(:gt, a, b))
      {:>=, _, [a, b]} -> Bdd.f_not(order(:lt, a, b))
      {:is_nil, _, [a]} -> equal(a, nil)
      {:in, _, [a, list]} when is_list(list) -> Enum.reduce(list, 0, fn x, acc -> Bdd.f_or(acc, equal(a, x)) end)
      {{:., _, [{:__aliases__, _, [:Enum]}, :empty?]}, _, [x]} -> equal(call(:Enum, :count, [x]), 0)
      {f, _, _} when f in [:%{}, :{}, :<<>>, :<>, :fn, :+, :-, :*, :/] -> 1
      {_, _} -> 1
      x when is_list(x) or is_number(x) or is_binary(x) or is_atom(x) -> 1
      _ -> atom({:true?, term(ast)}, {term(ast), :true?})
    end
  end

  defp truth_once(key, v) do
    case Map.fetch(get(:truths), key) do
      {:ok, t} ->
        t

      :error ->
        t = truth(v)
        set(:truths, Map.put(get(:truths), key, t))
        t
    end
  end

  defp constant({:__lyn_static__, _, [_, _, form]}), do: constant(form)
  defp constant({:-, _, [n]}) when is_number(n), do: {:ok, -n}
  defp constant(x) when is_number(x) or is_binary(x) or is_atom(x), do: {:ok, x}
  defp constant([]), do: {:ok, []}
  defp constant(_), do: :error

  defp equal(a, b) do
    case {constant(a), constant(b)} do
      {{:ok, x}, {:ok, y}} ->
        cond do
          x == y -> 1
          # An atom and a string with the same letters are the same to the browser, and not to the server
          is_atom(x) and is_binary(y) or is_binary(x) and is_atom(y) -> if to_string(x) == to_string(y), do: atom({:once, fresh()}, nil), else: 0
          true -> 0
        end

      {:error, {:ok, k}} ->
        equal_to(a, k)

      {{:ok, k}, :error} ->
        equal_to(b, k)

      _ ->
        case {tree(a), tree(b)} do
          {{:if, t, x, y}, _} -> Bdd.ite(truth(t), equal(x, b), equal(y, b))
          {_, {:if, t, x, y}} -> Bdd.ite(truth(t), equal(a, x), equal(a, y))
          _ -> atom({:eq, Enum.sort([term(a), term(b)])}, nil)
        end
    end
  end

  # When ast gives the constant k
  defp equal_to(ast, k) do
    case ast do
      {:__lyn_static__, _, [src, sc, _]} ->
        Bdd.var(decision({:==, [], [src, k]}, sc))

      _ ->
        case tree(ast) do
          {:if, t, x, y} -> Bdd.ite(truth(t), equal(x, k), equal(y, k))
          {:and, a, b} -> Bdd.ite(truth(a), equal(b, k), if(k in [false, nil], do: equal(a, k), else: 0))
          {:or, a, b} -> Bdd.ite(truth(a), if(k in [false, nil], do: 0, else: equal(a, k)), equal(b, k))
          {:yes_no, t} -> if k == true, do: truth(t), else: if(k == false, do: Bdd.f_not(truth(t)), else: 0)
          {:decision, id} -> decided_is(id, k)
          nil -> atom({:eq, term(ast), {:is, k}}, {counted(ast), {:eq, k}})
        end
    end
  end

  # A decision is sent as true, or as the nil or false it came out as
  defp decided_is(id, true), do: Bdd.var(id)

  defp decided_is(id, k) when k in [nil, false] do
    {_, code} = List.keyfind(get(:decisions), id, 0)
    Bdd.var(decision_of("((#{code}) == #{inspect(k)})"))
  end

  defp decided_is(_, _), do: 0

  defp tree(ast) do
    case ast do
      {:__lyn_derived__, _, [_, v]} -> tree(v)
      {:__lyn_let__, _, [_, uid]} -> tree(Map.fetch!(get(:lets), uid))
      {:__block__, _, [one]} -> tree(one)
      {:__lyn_if__, _, [id]} -> {:decision, id}
      {:if, _, [t, blocks]} -> {:if, t, blocks[:do], blocks[:else]}
      {op, _, [a, b]} when op in [:and, :&&] -> {:and, a, b}
      {op, _, [a, b]} when op in [:or, :||] -> {:or, a, b}
      {op, _, [_, _]} when op in @comparisons -> {:yes_no, ast}
      {op, _, [_]} when op in [:not, :!, :is_nil] -> {:yes_no, ast}
      _ -> nil
    end
  end

  # length(x), Enum.count(x): the same number
  defp counted({:__lyn_derived__, _, [_, v]}), do: counted(v)
  defp counted({:length, _, [x]}), do: {:count, term(x)}
  defp counted({{:., _, [{:__aliases__, _, [:Enum]}, :count]}, _, [x]}), do: {:count, term(x)}
  defp counted(ast), do: term(ast)

  defp order(op, a, b) do
    case {constant(a), constant(b)} do
      {:error, {:ok, k}} when is_number(k) -> atom({op, counted(a), k}, {counted(a), {op, k}})
      {{:ok, k}, :error} when is_number(k) -> order(if(op == :gt, do: :lt, else: :gt), b, a)
      _ -> if op == :lt, do: order(:gt, b, a), else: atom({:gt, term(a), term(b)}, nil)
    end
  end

  # A question about state: the same one gets the same number. info: {what is asked about, the question}
  defp atom(key, info) do
    key =
      case info do
        {subject, question} -> {subject, question}
        nil -> key
      end

    case Map.fetch(get(:atoms), key) do
      {:ok, v} ->
        Bdd.var(v)

      :error ->
        v = fresh()
        Process.put(:lyn_flow, %{st() | atoms: Map.put(get(:atoms), key, v), atom_info: Map.put(get(:atom_info), v, info)})
        Bdd.var(v)
    end
  end

  # The answers about one subject that go together (n > 5 and n == 0 don't): tried with a value of each kind
  defp consistent(atoms) do
    atoms
    |> Enum.map(&{&1, Map.fetch!(get(:atom_info), &1)})
    |> Enum.reject(fn {_, info} -> info == nil end)
    |> Enum.group_by(fn {_, {subject, _}} -> subject end, fn {v, {_, q}} -> {v, q} end)
    |> Enum.reduce(1, fn
      {_, [_]}, acc ->
        acc

      {subject, qs}, acc ->
        answers = subject |> samples(qs) |> Enum.map(fn sample -> Enum.map(qs, fn {v, q} -> {v, answer(q, sample)} end) end) |> Enum.uniq()

        fits =
          Enum.reduce(answers, 0, fn row, any ->
            Bdd.f_or(any, Enum.reduce(row, 1, fn {v, yes}, all -> Bdd.f_and(all, if(yes, do: Bdd.var(v), else: Bdd.f_not(Bdd.var(v)))) end))
          end)

        Bdd.f_and(acc, fits)
    end)
  end

  defp samples(subject, qs) do
    consts = Enum.flat_map(qs, fn {_, q} -> if is_tuple(q), do: [elem(q, 1)], else: [] end)
    nums = consts |> Enum.filter(&is_number/1) |> Enum.uniq() |> Enum.sort()

    between =
      case nums do
        [] -> [0.123]
        _ -> [hd(nums) - 1, List.last(nums) + 1] ++ (nums |> Enum.zip(tl(nums)) |> Enum.map(fn {a, b} -> (a + b) / 2 end))
      end

    numbers = Enum.map(nums ++ between, &{:number, &1})

    if match?({:count, _}, subject) do
      whole = Enum.flat_map(nums, fn n -> Enum.filter([trunc(n) - 1, trunc(n), trunc(n) + 1], &(&1 >= 0)) end) ++ [0]
      Enum.map(Enum.uniq(whole ++ [1_000_000_007]), &{:number, &1})
    else
      others = Enum.uniq([nil, true, false, {:other, 1}] ++ Enum.reject(consts, &is_number/1))
      # What isn't a number is ordered after numbers by Elixir, and as no number or 0 by the browser
      numbers ++ for(x <- others, as <- [:after, :none, 0], do: {:thing, x, as})
    end
  end

  defp answer(:true?, {:number, _}), do: true
  defp answer(:true?, {:thing, x, _}), do: x not in [nil, false]
  defp answer({:eq, k}, {:number, x}), do: is_number(k) and x == k
  defp answer({:eq, k}, {:thing, x, _}), do: not is_number(k) and x === k
  defp answer({:gt, k}, {:number, x}), do: x > k
  defp answer({:lt, k}, {:number, x}), do: x < k
  defp answer({:gt, _}, {:thing, _, :after}), do: true
  defp answer({:gt, k}, {:thing, _, 0}), do: 0 > k
  defp answer({:lt, k}, {:thing, _, 0}), do: 0 < k
  defp answer(_, {:thing, _, _}), do: false

  # A number for code that computes the same: names don't matter, only what they stand for
  defp term(ast), do: term(ast, %{})

  defp term(ast, names) do
    case ast do
      {:__lyn_derived__, _, [uid, v]} ->
        term_once({uid, get(:mode)}, names, v)

      {:__lyn_let__, _, [_, uid]} ->
        term_once({:let, uid}, names, Map.fetch!(get(:lets), uid))

      {:__lyn_static__, _, [src, sc, _]} ->
        intern({:static, code(src, sc)})

      {:__lyn_js__, _, [_, uid]} ->
        intern({:js, uid})

      {:__lyn_jsx__, _, _} ->
        intern({:jsx, fresh()})

      {:fn, _, [{:->, _, [params, body]}]} ->
        inner = Enum.reduce(params, names, fn {n, _, _}, acc -> Map.put(acc, n, map_size(acc)) end)
        intern({:fn, length(params), map_size(names), term(body, inner)})

      {name, _, ctx} when is_atom(name) and is_atom(ctx) ->
        intern({:name, Map.get(names, name, name)})

      {f, _, args} when is_list(args) ->
        intern({:call, if(is_tuple(f), do: term(f, names), else: f), Enum.map(args, &term(&1, names))})

      {a, b} ->
        intern({:pair, term(a, names), term(b, names)})

      list when is_list(list) ->
        intern({:list, Enum.map(list, &term(&1, names))})

      %_{} ->
        intern({:once, fresh()})

      other ->
        intern({:lit, other})
    end
  end

  defp term_once(key, names, v) when names == %{} do
    case Map.fetch(get(:terms), {:memo, key}) do
      {:ok, t} ->
        t

      :error ->
        t = term(v, names)
        set(:terms, Map.put(get(:terms), {:memo, key}, t))
        t
    end
  end

  defp term_once(_key, names, v), do: term(v, names)

  defp intern(shape) do
    case Map.fetch(get(:terms), shape) do
      {:ok, t} ->
        t

      :error ->
        t = fresh()
        set(:terms, Map.put(get(:terms), shape, t))
        t
    end
  end
end
