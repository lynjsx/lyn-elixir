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
  alias Lyn.Testing.{AppTester, TestResponse}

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

  # What Elixir can say in a value: a name, the lines before it, and what is shown as the last line
  def language do
    code = ~S"""
    lists
    [h | t] = [n, 7, 8]
    [a, b] = Enum.map([n, 5], fn x -> x + 1 end)
    json_encode([h, tl([1, n, 3]), a, b, [n, 1, 2] -- [1], [1] ++ [n], length(t)])
    -----
    nested_pattern
    %{"a" => %{"b" => [x, y]}, "c" => {p, q}} = if n > 1, do: %{"a" => %{"b" => [1, n]}, "c" => {3, 4}}, else: %{"a" => %{"b" => [5, 6]}, "c" => {n, 8}}
    "#{x} #{y} #{p} #{q}"
    -----
    case_whole
    m = if n > 1, do: %{"k" => "big", "n" => n}, else: %{"k" => "small", "n" => -1}
    case m do
      %{"n" => -1} = all -> "minus #{all["k"]}"
      %{"k" => k, "n" => x} = all when x in [2, 3] -> "#{k} #{all["n"]}"
      _ -> "?"
    end
    -----
    case_deep
    r = cond do
      n == 0 -> {:ok, [1]}
      n == 1 -> {:ok, [1, 2, 3]}
      n == 2 -> {:error, %{why: "two"}}
      true -> :none
    end
    case r do
      {:ok, [x]} -> "one #{x}"
      {:ok, [x, _ | more]} -> "#{x} and #{length(more)} more"
      {:error, %{why: why}} -> why
      :none -> "nothing"
    end
    -----
    case_pin_tuple
    two = 2
    case {n, "x"} do
      {^two, x} -> "two #{x}"
      {_, "y"} -> "y"
      {m, _} when is_integer(m) and m < 2 -> "less #{m}"
      _ -> "more"
    end
    -----
    case_prefix
    s = Enum.at(["id:7", "name:x", "", "id:"], n)
    case s do
      "id:" <> "" -> "empty id"
      "id:" <> id -> "id #{id}"
      "" -> "empty"
      other -> String.upcase(other)
    end
    -----
    case_nil
    v = Enum.at([nil, false, true, "x"], n)
    case v do
      nil -> "nil"
      false -> "false"
      true -> "true"
      _ -> "text"
    end
    -----
    case_float
    case n / 2 + 0.25 do
      0.75 -> "half"
      x when x >= 1.0 -> "one or more: #{x}"
      _ -> "less"
    end
    -----
    fn_two
    size = fn
      0, _ -> "zero"
      x, y when x > y -> "over"
      x, x -> "same"
      _, y -> "under #{y}"
    end
    size.(n, 2)
    -----
    fn_tuples
    name = fn
      {:ok, v} -> "ok #{v}"
      {:error, _} -> "error"
      nil -> "nil"
    end
    Enum.map_join([{:ok, n}, {:error, 1}, nil], ",", name)
    -----
    fn_pairs
    Enum.map_join(Enum.with_index(["a", "b"], n), " ", fn {x, i} -> "#{x}#{i}" end)
    -----
    fn_maps
    rows = [%{"id" => 1, "t" => "a"}, %{"id" => 2, "t" => "b"}]
    Enum.map_join(rows, " ", fn %{"id" => id, "t" => t} -> "#{id + n}#{t}" end)
    -----
    fn_chosen
    f = if n > 1, do: fn x -> x * 2 end, else: fn x -> x + 1 end
    "#{f.(n)} #{Enum.join(Enum.map([1, 2], f), ",")}"
    -----
    fn_of_fn
    add = fn a -> fn b -> a + b end end
    "#{add.(n).(3)}"
    -----
    fn_closure
    base = n * 10
    plus = fn x -> x + base end
    base = 1
    "#{plus.(1)} #{base}"
    -----
    fn_block
    f = fn x ->
      y = x + n
      z = y * 2
      if z > 4, do: "big #{z}", else: "small #{z}"
    end
    f.(1) <> f.(2)
    -----
    captures
    Enum.reduce(["a", "b"], "#{n}", &(&2 <> &1)) <> Enum.map_join([1, 2], "", &"#{&1 + n};") <> Enum.join(Enum.map(["x", "y"], &String.pad_leading(&1, n + 1, ".")), "")
    -----
    captures_kernel
    json_encode([Enum.map([n, "a"], &to_string/1), Enum.filter([1, nil, n], &is_nil/1), Enum.map([[1], []], &length/1), Enum.map([n], &[&1, 1]), Enum.sort_by([1, 2, 3], &rem(&1 + n, 3))])
    -----
    capture_own
    shout = fn s -> s <> "!" end
    Enum.join(Enum.map(["a#{n}", "b"], &shout.(&1)), "")
    -----
    for_two
    Enum.join(for(x <- [1, 2, 3], y <- [n, 1], x > y, z = x * 10 + y, do: "#{z}"), ",")
    -----
    for_pattern
    pairs = [{:ok, 1}, {:error, 2}, {:ok, n}]
    Enum.join(for({:ok, v} <- pairs, v < 3, do: v), ",")
    -----
    for_maps
    rows = [%{"id" => 1}, %{"id" => 2}]
    Enum.join(for(%{"id" => id} when id > n <- rows, do: id), ",")
    -----
    pipes
    n |> Kernel.+(1) |> to_string() |> String.pad_leading(3, "0") |> String.duplicate(2) |> String.reverse
    -----
    pipe_fn
    twice = fn x -> x * 2 end
    [n, 4] |> Enum.map(twice) |> Enum.sum() |> twice.() |> to_string()
    -----
    pipe_if
    n > 1 |> if(do: "many", else: "few")
    -----
    pipe_access
    m = %{a: [n, 9], b: %{"c" => "x#{n}"}}
    "#{m.a |> List.last()} #{m[:b]["c"]} #{hd(m.a)} #{m |> Map.get(:b) |> is_nil()}"
    -----
    maps_built
    k = "k#{n}"
    m = %{k => 1, "x" => 2}
    m = %{m | "x" => n}
    m = Map.merge(m, %{"y" => [n]})
    json_encode([m[k], m["x"], m["y"], map_size(m), Map.has_key?(m, "k1"), m |> Map.delete("x") |> Map.keys() |> length()])
    -----
    map_parts
    m = cond do
      n > 2 -> %{a: 1, b: {n, "x"}}
      n > 0 -> %{a: 2, b: {0, "y"}}
      true -> %{a: 3, b: {0, "z"}}
    end
    {i, s} = m.b
    "#{m.a} #{i} #{s} #{elem(m.b, 1)}"
    -----
    map_parts_case
    m = case n do
      0 -> %{a: "none", on: false}
      _ -> %{a: "some", on: n > 1}
    end
    if m.on, do: m.a <> " on", else: m.a <> " off"
    -----
    map_parts_block
    m = if n > 1 do
      x = n * 2
      %{v: x, w: "even"}
    else
      %{v: n, w: "?"}
    end
    m = %{m | w: m.w <> "!"}
    "#{m.v}#{m.w}"
    -----
    map_put_all
    m = %{a: 1} |> Map.put(:b, n) |> Map.update(:b, 0, fn x -> x + 1 end) |> Map.drop([:a])
    json_encode([m[:b], m[:a], Map.get(m, :c, "none"), Map.values(m), Map.take(%{"p" => 1, "q" => n}, ["q"])])
    -----
    tuple_three
    {a, b, c} = if n > 1, do: {1, n, "x"}, else: {n, 0, "y"}
    t = {a, b, c}
    "#{elem(t, 0)}#{elem(t, 1)}#{elem(t, 2)}"
    -----
    keywords
    opts = [size: n, "with space": 1]
    "#{opts[:size]} #{opts[:none] || "none"} #{length(opts)}"
    -----
    equal
    a = [1, %{"x" => n}]
    json_encode([a == [1, %{"x" => 1}], a != [1, %{"x" => 1}], n === 1, n !== 1, {n, 1} == {1, 1}, n == 1.0, (n > 1) == (n < 3), nil == false])
    -----
    ordered
    json_encode([n < 2, n <= 2, n >= 2, "b" > "a", -n, +n, -(n - 2), 7 / 2, n + 0.5, div(7, 2), rem(-7, 3), abs(1 - n), min(n, 1), max(n, 2)])
    -----
    truth
    v = Enum.at([nil, false, 0, ""], n)
    json_encode([if(v, do: "yes", else: "no"), v || "or", v && "and", !v, is_nil(v), !!v])
    -----
    truth_words
    a = n > 0
    b = n < 2
    json_encode([a and b, a or b, not a, a and not b, (a or b) and not (a and b), a == b, a != b])
    -----
    unless_plain
    json_encode([unless(n > 1, do: "low"), unless(n > 1, do: "low", else: "high")])
    -----
    if_pattern
    if a = Enum.find([1, 2], fn i -> i == max(n, 1) and i < 3 end), do: "found #{a}", else: "none"
    -----
    if_nested
    if n > 0 do
      if n > 1 do
        if n > 2, do: "three", else: "two"
      else
        "one"
      end
    else
      "zero"
    end
    -----
    block
    (
      a = n + 1
      b = a * 2
      "#{a}#{b}"
    )
    -----
    cond_values
    cond do
      x = Enum.find([2, 3], fn x -> x == n end) -> "found #{x}"
      n == 0 || n == 9 -> "zero"
      true -> "one"
    end
    -----
    cond_in_cond
    cond do
      n > 1 -> cond do
        n > 2 -> "c"
        true -> "b"
      end
      true -> "a"
    end
    -----
    with_plain
    m = %{"a" => %{"b" => n}}
    with %{"a" => a} <- m, %{"b" => b} when b > 1 <- a, c = b + 1 do
      "deep #{c}"
    else
      _ -> "shallow"
    end
    -----
    with_values
    with {:ok, a} <- (if n > 0, do: {:ok, n}, else: {:error, "none"}), {:ok, b} <- (if a > 1, do: {:ok, a * 2}, else: :low) do
      "#{a} #{b}"
    else
      {:error, why} -> why
      :low -> "low"
    end
    -----
    sigils
    json_encode([~w(a b)a == [:a, :b],  ~s(it's), ~S(#{n}), ~w(x y z) |> Enum.at(n), ?a + n])
    -----
    text_joined
    "a#{n}" <> "b" <> to_string(nil) <> to_string(:ok) <> to_string(1.5) <> "#{nil}#{true}"
    -----
    heredocs
    s = "line #{n}\n  two\ttab \\ \"q\" é 😀"
    "#{String.length(s)} #{s}"
    -----
    strings
    s = Enum.at(["  Ab c ", "éa,b", "", "x-y-z"], n)
    json_encode([String.trim(s), String.trim_leading(s), String.trim_trailing(s), String.upcase(s), String.downcase(s), String.capitalize(s), String.length(s), String.contains?(s, "b"), String.starts_with?(s, ["é", "x"]), String.ends_with?(s, "z"), String.replace(s, "-", "+"), String.reverse(s), String.first(s), String.last(s), String.at(s, 1), String.at(s, -1)])
    -----
    strings_cut
    s = Enum.at(["abcdef", "a b  c", "x,y,,z", "żółć"], n)
    json_encode([String.slice(s, 1, 2), String.slice(s, 1..-1//1), String.slice(s, 0..1), String.split(s), String.split(s, ","), String.split(s, ",", trim: true), String.split(s, ",", parts: 2), String.pad_leading(s, 8), String.pad_trailing(s, 8, "*"), String.duplicate(s, n)])
    -----
    numbers
    json_encode([String.to_integer("#{n}7"), String.to_float("#{n}.5"), round(n + 0.5), trunc(n + 0.9), floor(-n - 0.5), ceil(n + 0.1), Integer.to_string(n), Float.round((n + 0.5) / 3, 2), to_string(n + 0.5), number_format(1234.5 * n, 1)])
    -----
    lists_more
    xs = [3, 1, n, 1]
    json_encode([Enum.sort(xs), Enum.sort(xs, :desc), Enum.uniq(xs), Enum.reverse(xs), Enum.sum(xs), Enum.min(xs), Enum.max(xs), Enum.count(xs), Enum.count(xs, fn x -> x == 1 end), Enum.member?(xs, 2), Enum.empty?(xs), Enum.take(xs, 2), Enum.drop(xs, 2), Enum.take(xs, -1), Enum.slice(xs, 1, 2), Enum.slice(xs, -2..-1//1), Enum.slice(xs, 0..n), Enum.at(xs, 9), Enum.at(xs, 9, "d"), Enum.concat(xs, [n])])
    -----
    lists_by
    xs = [%{"g" => "a", "v" => n}, %{"g" => "b", "v" => 1}, %{"g" => "a", "v" => 2}]
    json_encode([Enum.sort_by(xs, fn x -> x["v"] end), Enum.group_by(xs, fn x -> x["g"] end), Enum.uniq_by(xs, & &1["g"]), Enum.find_index(xs, &(&1["v"] == 2)), Enum.any?(xs, &(&1["v"] > 2)), Enum.all?(xs, &(&1["v"] > 0)), Enum.reject(xs, &(&1["g"] == "a")), Enum.flat_map(xs, &[&1["v"], 0]), Enum.reduce(xs, 0, fn x, sum -> sum + x["v"] end), Enum.chunk_every([1, 2, n], 2), Enum.frequencies(["a", "b", "a"])])
    -----
    lists_own
    xs = [1, [2, [n]], nil]
    json_encode([List.first(xs), List.last([n]), List.flatten(xs), List.insert_at([1, 2], 1, n), List.delete_at([1, 2, 3], n), List.replace_at([1, 2, 3], n, "x"), List.wrap(nil), List.wrap(n), List.wrap([n])])
    -----
    ranges
    json_encode([Enum.to_list(1..3), Enum.map(n..3, & &1), Enum.sum(1..(n + 1)), n in 1..2, Enum.count(0..n)])
    -----
    kinds
    v = Enum.at([1, 1.5, "x", [1]], n)
    json_encode([is_integer(v), is_float(v), is_number(v), is_binary(v), is_list(v), is_map(v), is_boolean(v)])
    -----
    escaped
    json_encode([escape_html("<b>#{n}</b>"), slugify("Hello Wörld #{n}"), humanize("first_name"), sprintf("%05.1f|%-4s|%x", [n / 2, "a", 255]), URI.encode_www_form("a b&c=#{n}")])
    -----
    map_keys_order
    m = %{"z" => n, "a" => 1}
    json_encode([Enum.map(m, fn {k, v} -> "#{k}#{v}" end) |> Enum.sort(), Enum.count(m), Enum.empty?(%{})])
    """

    for part <- String.split(code, "-----\n") do
      [name | lines] = part |> String.trim() |> String.split("\n")
      # A value of one line is shown as it is, and one of several lines is given a name first
      starts = Enum.find_index(Enum.reverse(lines), &(&1 =~ ~r/\A(if|cond|case|with|\()\b|\A\(\z/)) || 0
      {before, value} = Enum.split(lines, length(lines) - 1 - starts)
      {"l_" <> name, Enum.join(before ++ ["shown = " <> Enum.join(value, "\n")], "\n"), "shown"}
    end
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
      {"g_nil_user", "", ~S'if n > 0 and user["role"] == "admin", do: secret, else: "no"'},
      {"g_nil_user_first", "", ~S'if user && user["role"] == "admin" && n > 0, do: secret <> user["name"], else: "no"'},
      flag.("assigned", "show = if admin, do: n > 0, else: false"),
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

    for {group, cases} <- [values: values(), language: language(), markup: markup(), guarded: guarded(), shown_to_all: shown_to_all(), handlers: plain], c <- cases do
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

  defp app(dir, cases) do
    write(dir, cases)
    proj = Lyn.Project.from_dir(dir)
    errors = Lyn.Project.boot(proj).errors
    if errors != [], do: raise(Enum.map_join(errors, "\n", &"#{Path.basename(&1.file)}:#{&1.line}: #{&1.message}"))
    AppTester.new(Lyn.Http.App.new(proj))
  end

  @doc "Writes a page per case into an app folder, each in a folder of its own, as they share the names of their helpers."
  def write_app(dir, groups), do: write(dir, for({group, _, _} = c <- all(), group in groups, do: c))

  defp write(dir, cases) do
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "App.Ui"}, "cache": ".lyn-cache", "navigation": "ssr"}))

    for {_, name, src} <- cases do
      page = Path.join(dir, "ui/pages/#{name}")
      File.mkdir_p!(page)
      File.write!(Path.join(page, "#{name}.lynx"), src)
    end

    :ok
  end

  @doc "Writes the pages into a folder and gives each page as the server renders it, for a guest and an admin with n from 0 to 3."
  def rendered(dir, only \\ []) do
    clicks = for {name, _, _, want} <- handlers(), into: %{}, do: {name, want}
    cases = for {_, name, _} = c <- all(), only == [] or name in only, do: c

    # Several small apps, as an app looks at all its files for each page
    for {cases, i} <- cases |> Enum.chunk_every(20) |> Enum.with_index(), t = app(Path.join(dir, "#{i}"), cases), {group, name, _} <- cases do
      page = &(t |> AppTester.get("#{path(name)}?admin=#{&1}&start=#{&2}") |> TestResponse.assert_ok!() |> TestResponse.body())
      %{name: name, group: group, guest: Enum.map(0..3, &page.(false, &1)), admin: Enum.map(0..3, &page.(true, &1)), click: clicks[name]}
    end
  end
end
