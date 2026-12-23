defmodule Lyn.Dev.SqlColumns do
  @moduledoc """
  Tells which columns the placeholders of a statement belong to: those that a value is stored in or compared with. The
  profiler hides the values of the sensitive ones (`Lyn.Dev.Redact`). It reads the statement's words, not its grammar:
  where it can't tell, it says so (`:unknown`), and the value is hidden when it is a text.
  """

  # Longer statements aren't read (a request mustn't wait for its profile), nor those with more brackets in one another
  @longest 200_000
  @deepest 500
  # Placeholders in one expression that nothing was said of yet: each name after them is told to all
  @waiting 100

  defmodule Frame do
    @moduledoc false
    # An open bracket (or CASE), and the expression in it that is read just now:
    #   is       :paren, :bracket, :case, :function or :base
    #   outer    what its values belong to whatever is said in it: `:unknown`, or names
    #   list     the columns of a row of values, by position; or :unknown; or nil
    #   names    the names of this expression, `column` those it is compared with, `waiting` the placeholders that none
    #            came before (`? = token`)
    #   items    the names of the items before, `(a, token) IN ((?, ?))`, and `tuple` what such a bracket was
    #   selected the names of what a query in brackets gives: `(SELECT token FROM t) = ?`
    #   operand  the names and placeholders after CASE, for each WHEN: `CASE token WHEN ? THEN`
    defstruct is: :paren, outer: [], list: nil, item: 0, names: [], column: [], waiting: [], between: false, items: [], tuple: nil, selected: [], operand: nil
  end

  # `into`: the columns of the INSERT that is open, and how deep it stands
  defstruct stack: [], depth: 1, into: nil, last: 0, named: %{}, found: %{}

  @doc "`%{number of a placeholder => its columns}`; `:unknown` for a statement that isn't read."
  def of_placeholders(sql) when byte_size(sql) > @longest, do: :unknown

  def of_placeholders(sql) do
    read(tokens(sql), nil, %__MODULE__{stack: [%Frame{is: :base}]}).found
  catch
    :not_read -> :unknown
  end

  # --- Words --------------------------------------------------------------------------------------------------------------
  # {:word, "UPPER", "as written"}, {:name, n} in quotes, {:text, t}, {:param, :next | n | {:named, n}}, :compare, and one
  # sign: ?( ?) ?[ ?] ?, ?. ?; or :other

  defp tokens(<<c, r::binary>>) when c <= ?\s, do: tokens(r)
  defp tokens("--" <> r), do: tokens(after_the(r, "\n"))
  defp tokens("/*" <> r), do: tokens(after_the(r, "*/"))
  defp tokens("'" <> r), do: quoted(r, "'", :text, 0)
  defp tokens("\"" <> r), do: quoted(r, "\"", :name, 0)
  defp tokens("`" <> r), do: quoted(r, "`", :name, 0)

  # A name in brackets, or an array
  defp tokens("[" <> r) do
    with {at, 1} when at > 0 <- :binary.match(r, "]", scope: {0, min(512, byte_size(r))}),
         name = binary_part(r, 0, at),
         :nomatch <- :binary.match(name, ["?", ":", "'", ",", "@", "$"]) do
      [{:name, name} | tokens(from(r, at + 1))]
    else
      _ -> [?[ | tokens(r)]
    end
  end

  defp tokens("::" <> r), do: [:other | tokens(r)]

  defp tokens("?" <> r) do
    case digits(r, 0) do
      0 -> [{:param, :next} | tokens(r)]
      n -> [{:param, r |> binary_part(0, min(n, 9)) |> String.to_integer()} | tokens(from(r, n))]
    end
  end

  defp tokens(<<c, r::binary>>) when c in [?:, ?@, ?$] do
    case word_length(r, 0) do
      0 -> [:other | tokens(r)]
      n -> [{:param, {:named, <<c, binary_part(r, 0, n)::binary>>}} | tokens(from(r, n))]
    end
  end

  defp tokens("->>" <> r), do: [:other | tokens(r)]
  defp tokens("->" <> r), do: [:other | tokens(r)]
  defp tokens("*" <> r), do: [:star | tokens(r)]
  defp tokens(<<c, r::binary>>) when c in [?=, ?<, ?>, ?!], do: [:compare | tokens(r)]
  defp tokens(<<c, r::binary>>) when c in [?(, ?), ?], ?,, ?., ?;], do: [c | tokens(r)]
  defp tokens(""), do: []

  defp tokens(<<c, r::binary>> = sql) do
    case word_length(sql, 0) do
      0 ->
        [:other | tokens(r)]

      # (a number)
      n when c in ?0..?9 ->
        [:other | tokens(from(sql, n))]

      n ->
        word = binary_part(sql, 0, n)
        [{:word, String.upcase(word, :ascii), word} | tokens(from(sql, n))]
    end
  end

  defp from(text, at), do: binary_part(text, at, byte_size(text) - at)

  defp after_the(text, ending) do
    case :binary.match(text, ending) do
      {at, length} -> from(text, at + length)
      :nomatch -> ""
    end
  end

  # ('' in a text and "" in a name are the quote itself)
  defp quoted(text, quote, kind, from) do
    case :binary.match(text, quote, scope: {from, byte_size(text) - from}) do
      :nomatch ->
        throw(:not_read)

      {at, 1} ->
        rest = from(text, at + 1)

        if String.starts_with?(rest, quote),
          do: quoted(text, quote, kind, at + 2),
          else: [{kind, text |> binary_part(0, at) |> :binary.replace(quote <> quote, quote, [:global])} | tokens(rest)]
    end
  end

  defp digits(text, n) when n < byte_size(text), do: if(:binary.at(text, n) in ?0..?9, do: digits(text, n + 1), else: n)
  defp digits(_, n), do: n

  defp word_length(text, n) when n < byte_size(text) do
    c = :binary.at(text, n)
    if c in ?a..?z or c in ?A..?Z or c in ?0..?9 or c == ?_ or c >= 128 or (c == ?$ and n > 0), do: word_length(text, n + 1), else: n
  end

  defp word_length(_, n), do: n

  # --- Reading them. `before` is the word or sign before this one ---------------------------------------------------------

  defp read([], _, s), do: s
  defp read([{:param, p} | r], _, s), do: read(r, :param, placeholder(p, s))
  defp read([:compare | r], _, s), do: read(r, :compare, compare(s))
  defp read([?( | r], before, s), do: read(r, ?(, push(opened(before, s), s))
  defp read([?[ | r], _, %{stack: [f | _]} = s), do: read(r, ?[, push(%Frame{is: :bracket, outer: columns(f)}, s))
  defp read([?) | r], _, s), do: read(r, ?), pop(close_case(s)))
  defp read([?] | r], _, %{stack: [%{is: :bracket} | _]} = s), do: read(r, ?], pop(s))
  # (from one row to the next)
  defp read([?, | r], _, %{stack: [%{column: [{:row, _}]} | _]} = s), do: read(r, ?,, s)

  defp read([?, | r], _, %{stack: [f | up]} = s),
    do: read(r, ?,, %{s | stack: [%{cleared(f) | item: f.item + 1, items: [f.names | f.items]} | up]})

  defp read([?; | r], _, s), do: read(r, ?;, %{s | stack: [%Frame{is: :base}], depth: 1, into: nil})
  defp read([{:name, name} | r], _, s), do: read(r, :name, named(name, s))
  defp read([?. | r], _, s), do: read(r, ?., s)
  # SELECT *, or u.*: any column, and how many isn't known. (Not a * b, or COUNT(*))
  defp read([:star | r], before, s) when before in [:keyword, ?,, ?.] do
    %{stack: [f | up]} = s = named(:unknown, s)
    read(r, :other, %{s | stack: [%{f | list: f.list && :unknown} | up]})
  end

  # (a key of JSON: data->>'token')
  defp read([{:text, text} | r], _, s) when byte_size(text) <= 64, do: read(r, :text, named(text, s))
  defp read([{:word, word, given} | r], before, s), do: word(word, given, r, before, s)
  defp read([_ | r], _, s), do: read(r, :other, s)

  # (not replace(...), the function)
  defp word(w, _, [next | _] = r, _, s) when next != ?( and w in ["INSERT", "REPLACE"], do: insert(r, s)
  defp word("VALUES", _, r, _, s), do: values(r, s)
  defp word("VALUE", _, [?( | _] = r, _, %{into: {_, _}} = s), do: values(r, s)

  defp word("SELECT", _, r, _, %{into: {columns, depth}, depth: depth, stack: [f | up]} = s),
    do: read(r, :keyword, %{s | stack: [%{cleared(f) | list: columns, item: 0} | up]})

  defp word("CASE", _, r, _, %{stack: [f | _]} = s), do: read(r, :keyword, push(%Frame{is: :case, outer: columns(f)}, s))
  defp word("END", _, r, _, %{stack: [%{is: :case} | _]} = s), do: read(r, :keyword, pop(s))

  # What is after CASE is compared with what is after each WHEN
  defp word("WHEN", _, r, _, %{stack: [%{is: :case} = f | up]} = s) do
    {names, waiting} = operand = f.operand || {Enum.filter(f.names, &column?/1), f.waiting}
    read(r, :keyword, %{s | stack: [%{cleared(f) | operand: operand, column: names, waiting: waiting} | up]})
  end

  defp word("BETWEEN", _, r, _, s) do
    %{stack: [f | up]} = s = compare(s)
    read(r, :keyword, %{s | stack: [%{f | between: true} | up]})
  end

  defp word("AND", _, r, _, %{stack: [%{between: true} = f | up]} = s), do: read(r, :keyword, %{s | stack: [%{f | between: false} | up]})

  defp word(w, given, r, _, s) do
    case does(w) do
      :compare ->
        read(r, :compare, compare(s))

      :skip ->
        read(r, :keyword, s)

      :ends ->
        %{stack: [f | up]} = s
        # The rows of an INSERT, or what it selects, end here
        list = if w in ~w(FROM WHERE UNION ON RETURNING INTERSECT EXCEPT), do: nil, else: f.list

        into =
          case {w, r} do
            {"ON", [{:word, next, _} | _]} when next in ["CONFLICT", "DUPLICATE"] -> nil
            {"RETURNING", _} -> nil
            _ -> s.into
          end

        selected = if w == "FROM", do: Enum.filter(Enum.concat([f.names | f.items]), &column?/1) ++ f.selected, else: f.selected
        read(r, :keyword, %{s | stack: [%{cleared(f) | list: list, selected: selected} | up], into: into})

      :name ->
        if match?([?( | _], r), do: read(r, :function, s), else: read(r, :name, named(given, s))
    end
  end

  defp does(w) when w in ~w(IN LIKE ILIKE GLOB MATCH REGEXP IS), do: :compare
  defp does(w) when w in ~w(NOT AS NULL DISTINCT ALL ANY EXISTS ESCAPE COLLATE ROW ARRAY TRUE FALSE INTO), do: :skip

  defp does(w)
       when w in ~w(AND OR WHERE SET ON WHEN THEN ELSE HAVING GROUP ORDER BY LIMIT OFFSET FROM JOIN SELECT UNION INTERSECT EXCEPT USING
                    RETURNING DO UPDATE DELETE WITH DEFAULT),
       do: :ends

  defp does(_), do: :name

  # INSERT OR REPLACE INTO schema.table AS t (columns): what follows them is read as a row for these
  defp insert(tokens, %{depth: depth, stack: [f | up]} = s) do
    s = %{s | stack: [cleared(f) | up]}
    table = Enum.drop_while(tokens, &match?({:word, w, _} when w in ~w(OR REPLACE IGNORE ROLLBACK ABORT FAIL INTO), &1))

    case table |> table() |> renamed() do
      [?( | more] ->
        case names(more, [], []) do
          # (INSERT INTO t (SELECT ...))
          :query -> read([?( | more], :keyword, %{s | into: {:unknown, depth + 1}})
          # (INSERT INTO t (a, b) (SELECT ...))
          {columns, [?(, {:word, w, _} | _] = rest} when w in ["SELECT", "WITH"] -> read(rest, :keyword, %{s | into: {columns, depth + 1}})
          {columns, rest} -> read(rest, :keyword, %{s | into: {columns, depth}})
        end

      rest ->
        read(rest, :keyword, %{s | into: {:unknown, depth}})
    end
  end

  defp table([_, ?. | r]), do: table(r)
  defp table([_ | r]), do: r
  defp table([]), do: []

  defp renamed([{:word, "AS", _}, _ | r]), do: r
  defp renamed(r), do: r

  defp names([?) | r], names, all), do: {Enum.reverse([names | all]), r}
  defp names([?, | r], names, all), do: names(r, [], [names | all])
  defp names([{:name, n} | r], names, all), do: names(r, [n | names], all)
  defp names([{:word, w, _} | _], [], []) when w in ["SELECT", "WITH", "VALUES"], do: :query
  defp names([{:word, _, n} | r], names, all), do: names(r, [n | names], all)
  defp names([_ | r], names, all), do: names(r, names, all)
  defp names([], _, _), do: {[], []}

  # The rows after VALUES: each bracket is one. Those that aren't an INSERT's have no names here
  defp values(tokens, %{depth: depth, stack: [f | up]} = s) do
    columns = with {columns, ^depth} <- s.into, do: columns, else: (_ -> :unknown)
    read(tokens, :values, %{s | stack: [%{cleared(f) | tuple: nil, list: nil, column: [{:row, columns}]} | up]})
  end

  # A new bracket, by what is before it
  defp opened(:function, %{stack: [f | _]}), do: %Frame{is: :function, outer: columns(f)}
  defp opened(_, %{stack: [%{column: [{:row, columns}]} | _]}), do: %Frame{list: columns}
  defp opened(_, %{stack: [%{column: [{:tuple, names}]} | _]}), do: %Frame{list: names, tuple: names}
  # (one row of several: (a, b) IN ((?, ?), (?, ?)))
  defp opened(before, %{stack: [%{tuple: [_ | _] = names} | _]}) when before in [?(, ?,], do: %Frame{list: names, tuple: names}
  defp opened(_, %{stack: [f | _]}), do: %Frame{outer: columns(f)}

  defp push(frame, %{stack: stack, depth: depth} = s) do
    if depth >= @deepest, do: throw(:not_read)
    %{s | stack: [frame | stack], depth: depth + 1}
  end

  defp close_case(%{stack: [%{is: :case} | _]} = s), do: s |> pop() |> close_case()
  defp close_case(s), do: s

  defp pop(%{stack: [_]} = s), do: s

  defp pop(%{stack: [f, up | rest], depth: depth} = s) do
    inside = [f.selected, f.names | f.items] |> Enum.concat() |> Enum.uniq()

    {up, found} =
      case {f.is, up} do
        # A row of values is done: the next one is for the same columns
        {_, %{column: [{:row, _}]}} -> {up, s.found}
        {_, %{column: [{:tuple, _}]}} -> {up, s.found}
        {:paren, %{names: [], column: [], waiting: []}} when f.items != [] and f.selected == [] -> {%{up | names: [{:tuple, Enum.reverse([f.names | f.items])}]}, s.found}
        _ -> {%{up | names: inside ++ up.names, waiting: f.waiting ++ up.waiting}, told(up.waiting, Enum.filter(inside, &column?/1), s.found)}
      end

    into = with {_, at} when at > depth - 1 <- s.into, do: nil
    %{s | stack: [up | rest], depth: depth - 1, into: into, found: found}
  end

  # `? = token`: those that nothing was said of yet
  defp told([], _, found), do: found
  defp told(waiting, names, found), do: Enum.reduce(waiting, found, fn n, found -> Map.update!(found, n, &Enum.uniq(names ++ &1)) end)

  defp cleared(f), do: %{f | names: [], column: [], waiting: [], between: false}

  # What was named so far is what the rest is compared with
  defp compare(%{stack: [%{names: []} | _]} = s), do: s
  defp compare(%{stack: [%{names: [{:tuple, _} = tuple | _]} = f | up]} = s), do: %{s | stack: [%{f | names: [], column: [tuple]} | up]}
  defp compare(%{stack: [f | up]} = s), do: %{s | stack: [%{f | names: [], column: Enum.filter(f.names, &column?/1)} | up]}

  defp column?(name), do: is_binary(name) or name == :unknown

  defp named(name, %{stack: [f | up]} = s) do
    %{s | stack: [%{f | names: [name | f.names]} | up], found: told(f.waiting, [name], s.found)}
  end

  # Everything this place in the statement belongs to
  defp columns(%Frame{} = f) do
    of =
      case f.list do
        nil -> []
        :unknown -> [:unknown]
        list -> Enum.at(list, f.item) || [:unknown]
      end

    compared =
      Enum.flat_map(f.column, fn
        {:tuple, names} -> Enum.concat(names)
        {:row, _} -> []
        name -> [name]
      end)

    (of ++ f.outer ++ compared) |> Enum.filter(&(is_binary(&1) or &1 == :unknown)) |> Enum.uniq()
  end

  defp placeholder(p, %{stack: [f | up]} = s) do
    n =
      case p do
        :next -> s.last + 1
        {:named, name} -> Map.get(s.named, name, s.last + 1)
        n -> n
      end

    columns = columns(f)
    if length(f.waiting) >= @waiting, do: throw(:not_read)
    f = if columns == [], do: %{f | waiting: [n | f.waiting]}, else: f
    named = with {:named, name} <- p, do: Map.put(s.named, name, n), else: (_ -> s.named)
    %{s | stack: [f | up], last: max(n, s.last), named: named, found: Map.update(s.found, n, columns, &Enum.uniq(columns ++ &1))}
  end
end
