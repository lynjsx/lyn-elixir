# Components that choose values or markup with a condition, one per way Elixir has. Each gets `admin`, `user` (nil for a
# guest), `secret` and `start`, and counts `n` up and down.
#
# Two tests use them. test/conditions_test.exs renders each on the server for a guest and an admin and searches the
# whole page for the secret. test/js/test_conditions.mjs clicks through the same pages and compares what the browser
# shows for each n with what the server renders for it.
#
# {name, body, what is shown}, or {name, body} when the body has its own markup. A guest may never read the secret,
# except in those under `shown_to_all`.

defmodule Lyn.Fixtures.Conditions do
  @buttons ~S(<button id="inc" onClick={fn -> n = n + 1 end}>+</button><button id="dec" onClick={fn -> n = n - 1 end}>-</button>)

  def values do
    [
      {"ternary", "", ~S'if n > 0, do: "some", else: "zero"'},
      {"if_local", ~S[label = if n > 0, do: "some", else: "zero"], "label"},
      {"if_block", "label =\n  if n > 1 do\n    \"many\"\n  else\n    if n > 0 do\n      \"some\"\n    else\n      \"zero\"\n    end\n  end", "label"},
      {"if_no_else", ~S[label = if n > 1, do: "many"], "label"},
      {"unless_else", "label =\n  unless n > 0 do\n    \"zero\"\n  else\n    \"some\"\n  end", "label"},
      {"cond", "label =\n  cond do\n    n > 2 -> \"many\"\n    n > 0 -> \"some\"\n    true -> \"zero\"\n  end", "label"},
      {"case_values", "label =\n  case n do\n    0 -> \"zero\"\n    1 -> \"one\"\n    x when x > 2 -> \"many \#{x}\"\n    other -> \"\#{other} of them\"\n  end", "label"},
      {"case_bool", "label =\n  case n > 1 do\n    true -> \"yes\"\n    false -> \"no\"\n  end", "label"},
      {"case_tuple", "label =\n  case {n > 0, rem(n, 2)} do\n    {false, _} -> \"zero\"\n    {true, 0} -> \"even\"\n    {true, r} -> \"odd \#{r}\"\n  end", "label"},
      {"case_tagged", "r = if n > 1, do: {:ok, n * 10}, else: {:error, \"low\"}\nlabel =\n  case r do\n    {:ok, v} -> \"ok \#{v}\"\n    {:error, why} -> \"error \#{why}\"\n  end", "label"},
      {"case_list", "xs = Enum.take([\"a\", \"b\", \"c\"], n)\nlabel =\n  case xs do\n    [] -> \"none\"\n    [x] -> \"just \#{x}\"\n    [h | t] -> \"\#{h} and \#{length(t)}\"\n  end", "label"},
      {"case_map", "m = if n > 1, do: %{\"kind\" => \"big\", \"n\" => n}, else: %{\"kind\" => \"small\"}\nlabel =\n  case m do\n    %{\"kind\" => \"big\", \"n\" => x} -> \"big \#{x}\"\n    %{\"kind\" => k} -> k\n  end", "label"},
      {"case_pin", "two = 2\nlabel =\n  case n do\n    ^two -> \"two\"\n    _ -> \"not two\"\n  end", "label"},
      {"with_else", "label =\n  with true <- n > 0,\n       m = n * 2,\n       true <- m > 3 do\n    \"m \#{m}\"\n  else\n    _ -> \"low\"\n  end", "label"},
      {"rebind", "label = \"a\"\nlabel = if n > 0, do: label <> \"b\", else: label\nlabel = label <> \"!\"", "label"},
      {"state_computed", "label = state(\"zero\")\nlabel = if n > 0, do: \"some\", else: label", "label"},
      {"state_chain", "a = state(\"x\")\na = if n > 1, do: \"y\", else: a\nb = state(a)\nb = b <> a", "b"},
      {"rebind_static", "x = \"one\"\na = if n > 0, do: x, else: \"-\"\nx = \"two\"\nb = if n > 0, do: x, else: \"-\"", "a <> b"},
      {"destructure", "{word, size} = if n > 1, do: {\"many\", n}, else: {\"few\", 0}", "\"\#{word} \#{size}\""},
      {"destructure_map", "%{\"a\" => a} = if n > 1, do: %{\"a\" => \"x\"}, else: %{\"a\" => \"y\"}", "a"},
      {"map_flags", "flags = %{big: n > 1, label: \"n\#{n}\"}", "if flags.big, do: flags.label, else: \"small\""},
      {"map_update", "flags = %{big: false, label: \"base\"}\nflags = %{flags | big: n > 1}", "if flags.big, do: \"big \" <> flags.label, else: flags.label"},
      {"and_value", "", ~S'n > 1 && "many"'},
      {"or_value", "found = if n > 1, do: \"found\"", ~S'found || "nothing"'},
      {"nil_test", "found = if n > 1, do: \"found\"", "if is_nil(found), do: \"nil\", else: found"},
      {"empty_list", "xs = Enum.take([1, 2], n)", "if xs == [], do: \"empty\", else: \"\#{length(xs)}\""},
      {"bang", "", "if !(n > 1), do: \"low\", else: \"high\""},
      {"if_assign", "", "if found = Enum.find([1, 2], fn x -> x == n end) do\n  \"found \#{found}\"\nelse\n  \"none\"\nend"},
      {"block_values", "", "if n > 0 do\n  double = n * 2\n  double = double + 1\n  \"\#{double}\"\nelse\n  \"zero\"\nend"},
      {"local_fn", "shout = fn s -> String.upcase(s) <> \"!\" end", "if n > 0, do: shout.(\"hey \#{n}\"), else: \"quiet\""},
      {"fn_clauses", "name = fn\n  0 -> \"zero\"\n  x when x > 2 -> \"many\"\n  _ -> \"some\"\nend", "Enum.join(Enum.map([n, 0], name), \",\")"},
      {"capture", "", "Enum.join(Enum.map([1, 2], &(&1 + n)), \",\") <> Enum.map_join([\"a\"], \"-\", &String.upcase/1)"},
      {"for_list", "", "Enum.join(for(x <- [1, 2, 3], x > n, do: \"\#{x * 2}\"), \",\")"},
      {"pipe_case", "", "(n > 0) |> case do\n  true -> \"on\"\n  _ -> \"off\"\nend"},
      {"range", "", "Enum.join(Enum.map(1..(n + 1), fn i -> i * i end), \" \")"},
      {"sigil", "", "if \"\#{n}\" in ~w(1 2), do: \"in\", else: \"out\""},
      {"private_static", "", "if n > 0, do: private_label(2), else: \"-\""},
      {"string_prefix", "s = if n > 1, do: \"id:\#{n}\", else: \"none\"\nlabel =\n  case s do\n    \"id:\" <> rest -> rest\n    _ -> \"no id\"\n  end", "label"},
      {"cons", "xs = [0 | Enum.take([1, 2], n)]", "Enum.join([n, 9 | xs], \",\")"},
      {"exact_text", "", "if n > 0, do: \"n\", else: \"1 + 1\""}
    ]
  end

  def markup do
    [
      {"md_local", "label = if n > 0, do: <b>some {n}</b>, else: <i>zero</i>", "label"},
      {"md_plain", "label = <b>{n}</b>", "label"},
      {"md_fn_rows", "row = fn c -> <b key={c}>{c}</b> end\nitems = Enum.take([\"a\", \"b\", \"c\"], n)", "for c <- items, do: row.(c)"},
      {"md_fn_mapped", "row = fn c -> <b key={c}>{c} of {n}</b> end", "Enum.map(Enum.take([\"a\", \"b\", \"c\"], n), row)"},
      {"md_fn_one", "badge = fn t -> <i>{t}</i> end\nrow = fn c -> <b>{badge.(c)}</b> end", "row.(\"n is \#{n}\")"},
      {"md_static_in_branch", "badge = <em>new</em>", "if n > 0, do: badge"},
      {"md_list", "rows = for i <- Enum.take([1, 2, 3], n), do: <li key={i}>{i}</li>", "rows"},
      {"md_button", "reset = <button id=\"x\" onClick={fn -> n = 0 end}>{n}</button>", "reset"},
      {"md_component", "", ~S'if n > 0, do: <Tag text={"t#{n}"} />, else: <Tag text="none" />'},
      {"md_component_rows", "rows = state([%{\"id\" => 1, \"t\" => \"a\"}, %{\"id\" => 2, \"t\" => \"b\"}])", "Enum.map(Enum.take(rows, n), fn r -> <Tag key={r[\"id\"]} text={r[\"t\"]}><i>{n}</i></Tag> end)"},
      {"md_component_prop", "", ~S'<Tag text={if n > 1, do: "many", else: "few"}><i>{n}</i></Tag>'},
      {"md_return_if", "if n > 1 do\n  <main>#{@buttons}<b id=\"out\">many {n}</b></main>\nelse\n  <section>#{@buttons}<i id=\"out\">few</i></section>\nend"},
      {"md_return_cond", "cond do\n  n > 2 -> <main>#{@buttons}<b>many</b></main>\n  n > 0 -> <main>#{@buttons}<i>some</i></main>\n  true -> <main>#{@buttons}zero</main>\nend"},
      {"md_return_case", "case n do\n  1 -> <main>#{@buttons}one</main>\n  _ -> <main>#{@buttons}{n} of them</main>\nend"},
      {"md_return_nil", "if n < 2, do: <main>#{@buttons}{n}</main>"},
      {"md_return_local", "page = if n > 1, do: <main>#{@buttons}<b>many</b></main>, else: <main>#{@buttons}few</main>\npage"},
      {"md_prop_return", "if admin do\n  <main>#{@buttons}<b>admin {n}</b></main>\nelse\n  <main>#{@buttons}<i>guest {n}</i></main>\nend"},
      {"md_prop_return_twice", "unless admin do\n  <main>#{@buttons}<i>guest {n}</i></main>\nelse\n  if n > 1, do: <main>#{@buttons}<b>many</b></main>, else: <main>#{@buttons}<b>few</b></main>\nend"},
      {"md_rpc_in_list", "rows = Enum.map(Enum.take([1, 2, 3], n), fn i -> <li key={i}><button onClick={fn -> msg = can_see(i) end}>{i}</button></li> end)", "rows"},
      {"md_static_child", "", ~S'if admin do
        <p>{n}<Island note="a" /></p>
      else
        <p>guest {n}<Island note="g" /></p>
      end'},
      {"md_attrs", "<main class={if n > 1, do: \"big\", else: \"small\"}>#{@buttons}<input id=\"i\" value={\"v\#{n}\"} disabled={n == 2} />{n}</main>"},
      {"title_if", "if n > 0 do\n  Page.title(\"some \#{n}\")\nelse\n  Page.title(\"zero\")\nend", "n"},
      {"title_over", "Page.title(\"base\")\nif n > 1, do: Page.title(\"many\")", "n"},
      {"title_alone", "if n > 1, do: Page.title(\"many\")", "n"},
      {"title_and", "Page.title(\"base\")\nn > 1 && Page.title(\"many\")", "n"},
      {"title_cond", "cond do\n  n > 1 -> Page.title(\"many\")\n  true -> Page.title(\"few\")\nend", "n"},
      {"title_case_block", "case n do\n  0 -> Page.title(\"zero\")\n  x ->\n    t = \"n is \#{x}\"\n    Page.title(t)\nend", "n"},
      {"title_value", "t = if n > 1, do: \"many\", else: \"few\"\nPage.title(t)", "n"}
    ]
  end

  # v is the secret where the visitor is an admin and n > 0
  def guarded do
    flag = fn name, body -> {"g_" <> name, body <> "\nv = if show, do: secret, else: \"no\"", "v"} end

    [
      {"g_and", "", ~S'if admin and n > 0, do: secret, else: "no"'},
      {"g_and_turned", "", ~S'if n > 0 and admin, do: secret, else: "no"'},
      {"g_ands", "", ~S'if n > 0 && admin && n < 9, do: secret, else: "no"'},
      {"g_ternary", "", ~S'if admin, do: (if n > 0, do: secret, else: "no"), else: "never"'},
      {"g_value_and", "", ~S'(n > 0 && admin && secret) || "no"'},
      {"g_or", "", ~S'if !admin or n == 0, do: "no", else: secret'},
      {"g_not", "", ~S'if not (not admin or n == 0), do: secret, else: "no"'},
      {"g_unless", "", "unless !admin || n == 0 do\n  secret\nelse\n  \"no\"\nend"},
      {"g_cond", "", "cond do\n  not admin -> \"denied\"\n  n > 0 -> secret\n  true -> \"no\"\nend"},
      {"g_cond_mixed", "", "cond do\n  n == 0 -> \"no\"\n  n > 0 and not admin -> \"denied\"\n  n > 0 -> secret\n  true -> \"below\"\nend"},
      {"g_twice", "", ~S'if n > 0 && !admin, do: "denied", else: (if n > 0, do: secret, else: "no")'},
      {"g_twice_turned", "", ~S'if n <= 0, do: "no", else: (if not admin and 0 < n, do: "denied", else: secret)'},
      {"g_linked", "", ~S'if n > 0 and not admin, do: "denied", else: (if n > 1, do: secret, else: "no")'},
      {"g_linked_eq", "", ~S'if n != 2 or admin, do: (if n == 2, do: secret, else: "no"), else: "denied"'},
      {"g_case_tuple", "", "case {admin, n > 0} do\n  {true, true} -> secret\n  {false, true} -> \"denied\"\n  _ -> \"no\"\nend"},
      {"g_case_tuple_local", "pair = {n > 0, admin}", "case pair do\n  {true, true} -> secret\n  _ -> \"no\"\nend"},
      {"g_case_role", "", "case user do\n  %{\"role\" => \"admin\", \"name\" => name} when n > 0 -> secret <> name\n  nil -> \"guest\"\n  _ -> \"no\"\nend"},
      {"g_case_flag", "show = admin and n > 0", "case show do\n  true -> secret\n  false -> \"no\"\nend"},
      {"g_case_guard", "", "case n do\n  x when x > 0 and admin -> \"\#{secret}\#{x}\"\n  _ -> \"no\"\nend"},
      {"g_with", "", "with true <- n > 0, true <- admin do\n  secret\nelse\n  _ -> \"no\"\nend"},
      {"g_branch_local", "label = if admin, do: secret, else: \"guest\"", "if n > 0, do: label, else: \"-\""},
      {"g_state_computed", "label = state(\"guest\")\nlabel = if admin, do: secret, else: label", "if n > 0, do: label, else: \"-\""},
      {"g_nil_user", "", ~S'if n > 0 and user["role"] == "admin", do: secret, else: "no"'},
      {"g_nil_user_first", "", ~S'if user && user["role"] == "admin" && n > 0, do: secret <> user["name"], else: "no"'},
      flag.("assigned", "show = if admin, do: n > 0, else: false"),
      flag.("state", "show = state(false)\nshow = if admin, do: n > 0, else: show"),
      flag.("steps", "show = n > 0\nshow = show && admin"),
      flag.("steps_and", "show = n > 0\nshow = show and admin"),
      flag.("reset", "show = n > 0\nshow = if admin, do: show, else: false"),
      flag.("reset_unless", "show = n > 0\nshow = unless admin, do: false, else: show"),
      flag.("hide", "hide = cond do\n  !admin -> true\n  n == 0 -> true\n  true -> false\nend\nshow = !hide"),
      flag.("through", "a = admin and n > 0\nb = a\nshow = b"),
      flag.("map", "flags = %{show: admin and n > 0, other: 1}\nshow = flags.show"),
      flag.("map_put", "flags = Map.put(%{show: n > 0}, :show, n > 0 and admin)\nshow = flags[:show]"),
      flag.("tuple", "{show, _other} = if admin, do: {n > 0, 1}, else: {false, 2}"),
      flag.("fn", "can = fn -> admin and n > 0 end\nshow = can.()"),
      flag.("fn_arg", "can = fn x -> x and n > 0 end\nshow = can.(admin)"),
      {"g_is_true", "show = admin and n > 0", ~S'if show == true, do: secret, else: "no"'},
      {"g_not_false", "show = admin and n > 0", ~S'if false != show, do: secret, else: "no"'},
      {"g_false_first", "show = admin and n > 0", ~S'if show == false, do: "no", else: secret'},
      {"g_is_nil", "v = if admin and n > 0, do: secret", ~S'if is_nil(v), do: "no", else: v'},
      {"g_tuple_part", "{v, _w} = if n > 0 and admin, do: {secret, 1}, else: {\"no\", 2}", "v"},
      {"g_part_unread", "{_v, w} = if n > 0, do: {secret, \"b\"}, else: {\"no\", \"a\"}", "w"},
      {"g_map_unread", "m = %{\"secret\" => secret, \"n\" => n}", ~S'"#{m["n"]}"'},
      {"g_field", "acct = %{\"name\" => \"Ada\", \"key\" => secret}", ~S'if n > 0, do: acct["name"], else: "-"'},
      {"g_field_atom", "acct = %{name: \"Ada\", key: secret}", "if n > 0, do: acct.name, else: \"-\""},
      {"g_block", "", "if admin do\n  s = secret <> \"!\"\n  if n > 0, do: s, else: \"no\"\nelse\n  \"guest\"\nend"},
      {"g_let_outside", "", "Enum.join(Enum.map([1], fn i ->\n  s = secret\n  if admin and n > i, do: s, else: \"no\"\nend), \"\")"},
      {"g_list", "rows = [%{\"t\" => secret}]", ~S'if admin and n > 0, do: Enum.map(rows, fn r -> <b>{r["t"]}</b> end), else: <i>no</i>'},
      {"g_server_fn", "", ~S'if can_see(user) and n > 0, do: secret, else: "no"'},
      {"g_private_fn", "", ~S'if n > 0 and private_can(user), do: private_secret(secret), else: "no"'},
      {"g_operand", "", ~S'if admin and secret == "x#{n}", do: "match", else: "no match"'},
      {"g_markup", "box = if admin and n > 0, do: <b>{secret}</b>, else: <i>no</i>", "box"},
      {"g_component", "", ~S'if admin and n > 0, do: <Tag text={secret} />, else: <Tag text="no" />'},
      {"g_attr", "<main title={if admin and n > 0, do: secret, else: \"none\"}>#{@buttons}{n}</main>"},
      {"g_return", "cond do\n  not admin -> <main>#{@buttons}<p>denied {n}</p></main>\n  n > 0 -> <main>#{@buttons}<p>{secret}</p></main>\n  true -> <main>#{@buttons}<p>closed</p></main>\nend"},
      {"g_return_mixed", "if n > 0 and not admin do\n  <main>#{@buttons}<p>denied</p></main>\nelse\n  if n > 0, do: <main>#{@buttons}<p>{secret}</p></main>, else: <main>#{@buttons}<p>closed</p></main>\nend"},
      {"g_title", "if admin and n > 0, do: Page.title(secret), else: Page.title(\"no\")", "n"},
      {"g_title_static_if", "if admin do\n  Page.title(\"\#{secret} \#{n}\")\nend", "n"},
      {"g_head", "if admin and n > 0, do: Page.meta(\"description\", secret)", "n"},
      {"g_handler", "", ~S'if admin, do: <button id="x" onClick={fn -> msg = secret end}>{msg}</button>, else: <i>{msg}</i>'},
      {"g_handler_named", "reveal = fn -> msg = secret end", ~S'if admin, do: <button id="x" onClick={reveal}>{msg}</button>, else: <i>{msg}</i>'},
      {"g_handler_inside", "", ~S'<button id="x" onClick={fn -> if admin do msg = secret else msg = "denied" end end}>{msg}</button>'},
      {"g_handler_calls", "reveal = fn s -> msg = s end", ~S'<button id="x" onClick={fn -> if admin, do: reveal.(secret), else: reveal.("denied") end}>{msg}</button>'},
      {"g_handler_choice", "", ~S'<button id="x" onClick={if admin, do: fn -> msg = secret end, else: fn -> msg = "denied" end}>{msg}</button>'},
      {"g_handler_in_state_branch", "", ~S'if n > 0 and admin, do: <button id="x" onClick={fn -> msg = secret end}>{msg}</button>, else: <i>{msg}</i>'},
      {"g_static_markup", "", ~S'if admin do
        <p>{n}: {secret}<button id="x" onClick={fn -> msg = "x" <> secret end}>{msg}</button></p>
      else
        <p>guest {n}{msg}</p>
      end'}
    ]
  end

  # Event handlers: what the page shows after a click on #x, with n = 1. save/1 answers "saved ...", and refuses "bad".
  def handlers do
    code = ~S'''
    tuple = x1
    {a, b} = {"x", n}
    msg = "#{a}#{b}"
    -----
    map = y
    %{"a" => a} = %{"a" => "y", "b" => 1}
    msg = a
    -----
    list = qrs
    [first | rest] = ["q", "r", "s"]
    msg = first <> Enum.join(rest, "")
    -----
    no_match = no match of right hand side value for {:ok, v}
    try do
      {:ok, v} = {:error, n}
      msg = "#{v}"
    rescue
      e -> msg = Exception.message(e)
    end
    -----
    case_statement = saved a
    case n do
      1 -> msg = save("a")
      _ -> nil
    end
    -----
    case_value = saved b
    msg = case n do
      1 -> save("b")
      _ -> "no"
    end
    -----
    case_server = b
    case save("b") do
      "saved " <> what -> msg = what
      _ -> msg = "?"
    end
    -----
    cond_value = saved c
    msg = cond do
      n > 5 -> "no"
      true -> save("c")
    end
    -----
    if_value = saved d
    msg = if n > 0, do: save("d"), else: "no"
    -----
    or = saved e
    msg = nil || save("e")
    -----
    and = saved f
    msg = n > 0 && save("f")
    -----
    each = -saved 1saved 2
    Enum.each(["1", "2"], fn v -> msg = msg <> save(v) end)
    -----
    map_server = saved 1,saved 2
    all = Enum.map(["1", "2"], fn v -> save(v) end)
    msg = Enum.join(all, ",")
    -----
    fn_in_handler = saved g!
    put = fn v -> save(v <> "!") end
    msg = put.("g")
    -----
    block_value = saved h?
    msg = (
      v = save("h")
      v <> "?"
    )
    -----
    with = i
    with "saved " <> what <- save("i"), true <- n > 0 do
      msg = what
    else
      _ -> msg = "no"
    end
    -----
    rescue_in = refused: no bad
    try do
      msg = save("bad")
    rescue
      e in RpcError -> msg = "refused: " <> Exception.message(e)
    end
    -----
    rescue_two = other
    try do
      msg = window.nothing.here
    rescue
      e in RpcError -> msg = "rpc " <> Exception.message(e)
      _ -> msg = "other"
    end
    -----
    sprintf = a-007-z
    msg = sprintf("%s-%03d-%s", ["a", n + 6, "z"])
    -----
    param_names = 3
    add = fn s, p -> s + p end
    msg = add.(n, 2)
    '''

    from_code =
      for part <- String.split(code, "-----\n") do
        [head, body] = part |> String.trim_leading() |> String.split("\n", parts: 2)
        [name, want] = String.split(head, " = ", parts: 2)
        {"h_" <> name, "", click(body, "msg"), want}
      end

    own = ~S'''
    check = fn v ->
      if v == "" do
        "Required"
      else
        "ok #{v}"
      end
    end
    '''

    runner = ~S|{data, _s, _e, _l, run, _p} = call(fn v -> save(v) end, lazy: true, initial: "none")|
    rows = ~S|rows = for i <- [1], do: <li key={i}><button id="x" onClick={fn -> msg = save("r#{i}#{n}") end}>{msg}</button></li>|

    from_code ++
      [
        {"h_own_fn", "keep = fn v -> save(v) end", click("case n do\n  1 -> msg = keep.(\"j\")\n  _ -> nil\nend", "msg"), "saved j"},
        {"h_own_fn_value", own, click(~S|msg = check.("") <> " " <> check.("k")|, "msg"), "Required ok k"},
        {"h_runner", runner, click("case n do\n  1 -> run.(\"m\")\n  _ -> nil\nend", "data"), "saved m"},
        {"h_in_rows", rows, "rows", "saved r11"}
      ]
  end

  defp click(code, out), do: "<button id=\"x\" onClick={fn ->\n#{indent(code)}\nend}>{#{out}}</button>"

  # The guest's own page can come to show the value: it has to be there
  def shown_to_all do
    [
      {"s_plain", "", ~S'if n > 0, do: secret, else: "no"'},
      {"s_or", "", ~S'if admin or n > 1, do: secret, else: "no"'},
      {"s_handler_resets", "", ~S'if n > 0, do: <button id="x" onClick={fn -> if n < 0, do: msg = secret end}>{msg}</button>, else: "no"'},
      {"s_linked", "", ~S'if n > 2 and not admin, do: "denied", else: (if n > 1, do: secret, else: "no")'}
    ]
  end

  def all do
    plain = for {name, body, out, _} <- handlers(), do: {name, body, out}

    for {group, cases} <- [values: values(), markup: markup(), guarded: guarded(), shown_to_all: shown_to_all(), handlers: plain], c <- cases do
      {group, elem(c, 0), source(c)}
    end
  end

  def source({name, body, out}), do: source({name, body <> "\n<main>#{@buttons}<p id=\"out\">{#{out}}</p></main>"})

  def source({name, body}) do
    private = fn name, code -> if body =~ name, do: code <> "\n", else: "" end

    """
    def can_see(user), do: user != nil and user["role"] == "admin"
    #{private.("private_can", ~S|defp private_can(user), do: user != nil and user["role"] == "admin"|)}
    #{private.("private_secret", "defp private_secret(s), do: s")}
    #{private.("private_label", ~S|defp private_label(x), do: "private #{x}"|)}

    def save(what) do
      if what == "bad", do: raise(RpcError, "no bad"), else: "saved " <> what
    end

    def Tag(text, children) do
      loud = String.upcase(text)
      <span class={if loud == "NONE", do: "none", else: "tag"}>{text}{children}</span>
    end

    def Island(note) do
      hits = state(1)
      <button class="isl" onClick={fn -> hits = hits + 1 end}>{note}{hits}</button>
    end

    def C#{Macro.camelize(name)}(admin, user, secret, start) do
      n = state(start)
      msg = state("-")
      _ = {msg, secret, user, admin}
    #{indent(body)}
    end

    def #{Macro.camelize(name)}(admin :: boolean \\\\ false, start :: integer \\\\ 0) do
      secret = Enum.join(["S3C", "RET"])
      user = if admin, do: %{"role" => "admin", "name" => "Ada"}
      <article><C#{Macro.camelize(name)} admin={admin} user={user} secret={secret} start={start} /></article>
    end
    """
  end

  defp indent(s), do: s |> String.split("\n") |> Enum.map_join("\n", &("  " <> &1))

  def path(name), do: name |> String.replace("_", "-") |> then(&"/#{&1}/#{&1}")

  @doc "Writes a page per case into an app folder, each in a folder of its own, as they share the names of their helpers."
  def write_app(dir, groups \\ [:values, :markup, :guarded, :shown_to_all, :handlers]) do
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "App.Ui"}, "cache": ".lyn-cache", "navigation": "ssr"}))

    for {group, name, src} <- all(), group in groups do
      page = Path.join(dir, "ui/pages/#{name}")
      File.mkdir_p!(page)
      File.write!(Path.join(page, "#{name}.lynx"), src)
    end

    :ok
  end
end
