defmodule Lyn.Db.Query do
  @moduledoc """
  Immutable, SQL-injection-hardened fluent query builder with automatic Live read
  tracking and table mutation notifications.
  """

  alias Lyn.Db

  @allowed_ops ["=", "!=", "<>", "<", "<=", ">", ">=", "LIKE", "NOT LIKE", "ILIKE", "NOT ILIKE"]
  @allowed_joins ["INNER", "LEFT", "RIGHT", "CROSS"]

  defstruct table: nil,
            connection: "default",
            columns: ["*"],
            distinct: false,
            wheres: [],
            joins: [],
            groups: [],
            orders: [],
            limit_val: nil,
            offset_val: nil,
            lock_mode: nil,
            eq_wheres: %{},
            has_or: false

  def new(table, connection \\ "default") when is_binary(table) do
    _ = Db.quote_identifier!(table, connection)
    %__MODULE__{table: table, connection: to_string(connection)}
  end

  def select(%__MODULE__{} = q, cols) when is_list(cols) do
    %{q | columns: Enum.map(cols, &to_string/1)}
  end

  def select(%__MODULE__{} = q, col) when is_binary(col) or is_atom(col) do
    %{q | columns: [to_string(col)]}
  end

  def distinct(%__MODULE__{} = q), do: %{q | distinct: true}

  def where(%__MODULE__{} = q, fun) when is_function(fun, 1) do
    where_nested(q, fun, "AND")
  end

  def where(%__MODULE__{} = q, col, val) do
    where(q, col, "=", val, "AND")
  end

  def where(%__MODULE__{} = q, col, op, val, boolean \\ "AND") do
    col_s = to_string(col)
    op_up = op |> to_string() |> String.trim() |> String.upcase()
    bool_up = normalize_bool!(boolean)

    if op_up not in @allowed_ops do
      raise ArgumentError, "Invalid SQL operator: #{inspect(op)}"
    end

    if is_list(val) or is_map(val) do
      raise ArgumentError, "where() value cannot be a list or map; use where_in()"
    end

    clause =
      cond do
        is_nil(val) and op_up == "=" ->
          {:null, bool_up, col_s, false}

        is_nil(val) and op_up in ["!=", "<>"] ->
          {:null, bool_up, col_s, true}

        true ->
          {:basic, bool_up, col_s, op_up, val}
      end

    {eq_wheres, has_or} =
      cond do
        bool_up == "OR" ->
          {%{}, true}

        q.has_or ->
          {%{}, true}

        op_up == "=" and (is_integer(val) or is_binary(val)) ->
          unqual = col_s |> String.split(".") |> List.last()
          {Map.put(q.eq_wheres, unqual, val), false}

        true ->
          {q.eq_wheres, false}
      end

    %{q | wheres: q.wheres ++ [clause], eq_wheres: eq_wheres, has_or: has_or}
  end

  def or_where(%__MODULE__{} = q, fun) when is_function(fun, 1), do: where_nested(q, fun, "OR")
  def or_where(%__MODULE__{} = q, col, val), do: where(q, col, "=", val, "OR")
  def or_where(%__MODULE__{} = q, col, op, val), do: where(q, col, op, val, "OR")

  defp where_nested(%__MODULE__{} = q, fun, boolean) do
    bool_up = normalize_bool!(boolean)
    sub = fun.(%__MODULE__{table: q.table, connection: q.connection})

    if sub.wheres == [] do
      q
    else
      has_or = q.has_or or bool_up == "OR" or sub.has_or
      eq = if has_or, do: %{}, else: Map.merge(q.eq_wheres, sub.eq_wheres)
      %{q | wheres: q.wheres ++ [{:nested, bool_up, sub}], eq_wheres: eq, has_or: has_or}
    end
  end

  def where_in(%__MODULE__{} = q, col, values, opts \\ []) when is_list(values) do
    bool_up = normalize_bool!(Keyword.get(opts, :boolean, "AND"))
    not? = Keyword.get(opts, :not, false)
    has_or = q.has_or or bool_up == "OR"
    eq = if has_or, do: %{}, else: q.eq_wheres
    %{q | wheres: q.wheres ++ [{:in, bool_up, to_string(col), values, not?}], eq_wheres: eq, has_or: has_or}
  end

  def where_not_in(%__MODULE__{} = q, col, values, boolean \\ "AND") do
    where_in(q, col, values, boolean: boolean, not: true)
  end

  def where_null(%__MODULE__{} = q, col, opts \\ []) do
    bool_up = normalize_bool!(Keyword.get(opts, :boolean, "AND"))
    not? = Keyword.get(opts, :not, false)
    has_or = q.has_or or bool_up == "OR"
    eq = if has_or, do: %{}, else: q.eq_wheres
    %{q | wheres: q.wheres ++ [{:null, bool_up, to_string(col), not?}], eq_wheres: eq, has_or: has_or}
  end

  def where_not_null(%__MODULE__{} = q, col, boolean \\ "AND") do
    where_null(q, col, boolean: boolean, not: true)
  end

  def join(%__MODULE__{} = q, table, first, op, second, type \\ "INNER") do
    type_up = type |> to_string() |> String.trim() |> String.upcase()
    op_up = op |> to_string() |> String.trim() |> String.upcase()

    if type_up not in @allowed_joins, do: raise(ArgumentError, "Invalid JOIN type: #{inspect(type)}")
    if op_up not in @allowed_ops, do: raise(ArgumentError, "Invalid JOIN operator: #{inspect(op)}")

    %{q | joins: q.joins ++ [{type_up, to_string(table), to_string(first), op_up, to_string(second)}]}
  end

  def left_join(%__MODULE__{} = q, table, first, op, second) do
    join(q, table, first, op, second, "LEFT")
  end

  def group_by(%__MODULE__{} = q, cols) when is_list(cols) do
    %{q | groups: q.groups ++ Enum.map(cols, &to_string/1)}
  end

  def group_by(%__MODULE__{} = q, col), do: group_by(q, [col])

  def order_by(%__MODULE__{} = q, col, direction \\ "ASC") do
    dir = direction |> to_string() |> String.trim() |> String.upcase()

    if dir not in ["ASC", "DESC"] do
      raise ArgumentError, "ORDER BY direction must be ASC or DESC, got #{inspect(direction)}"
    end

    %{q | orders: q.orders ++ [{to_string(col), dir}]}
  end

  def limit(%__MODULE__{} = q, n) when is_integer(n) and n >= 0, do: %{q | limit_val: n}
  def limit(%__MODULE__{}, n), do: raise(ArgumentError, "limit must be a non-negative integer, got #{inspect(n)}")

  def offset(%__MODULE__{} = q, n) when is_integer(n) and n >= 0, do: %{q | offset_val: n}
  def offset(%__MODULE__{}, n), do: raise(ArgumentError, "offset must be a non-negative integer, got #{inspect(n)}")

  def lock_for_update(%__MODULE__{} = q), do: %{q | lock_mode: :update}
  def shared_lock(%__MODULE__{} = q), do: %{q | lock_mode: :share}

  def tracked_wheres(%__MODULE__{has_or: true}), do: %{}
  def tracked_wheres(%__MODULE__{eq_wheres: eq}), do: eq

  def to_sql(%__MODULE__{} = q) do
    drv = Db.driver(q.connection)
    cols = Enum.map_join(q.columns, ", ", &Db.quote_identifier!(&1, q.connection))
    distinct_sql = if q.distinct, do: "DISTINCT ", else: ""
    table_q = Db.quote_identifier!(q.table, q.connection)

    sqlsrv_lock =
      if drv == "sqlsrv" do
        case q.lock_mode do
          :update -> " WITH (UPDLOCK, ROWLOCK)"
          :share -> " WITH (HOLDLOCK, ROWLOCK)"
          nil -> ""
        end
      else
        ""
      end

    top_sql =
      if drv == "sqlsrv" and is_integer(q.limit_val) and is_nil(q.offset_val) do
        "TOP #{q.limit_val} "
      else
        ""
      end

    joins_sql =
      Enum.map_join(q.joins, "", fn {type, tbl, first, op, second} ->
        " #{type} JOIN #{Db.quote_identifier!(tbl, q.connection)} ON #{Db.quote_identifier!(first, q.connection)} #{op} #{Db.quote_identifier!(second, q.connection)}"
      end)

    {where_sql, bindings} = compile_wheres(q.wheres, q.connection)

    group_sql =
      if q.groups != [] do
        " GROUP BY " <> Enum.map_join(q.groups, ", ", &Db.quote_identifier!(&1, q.connection))
      else
        ""
      end

    order_sql =
      if q.orders != [] do
        " ORDER BY " <>
          Enum.map_join(q.orders, ", ", fn {col, dir} ->
            "#{Db.quote_identifier!(col, q.connection)} #{dir}"
          end)
      else
        ""
      end

    limit_offset_sql =
      cond do
        drv == "sqlsrv" and is_integer(q.offset_val) ->
          ord = if order_sql == "", do: " ORDER BY (SELECT NULL)", else: ""
          fetch = if is_integer(q.limit_val), do: " FETCH NEXT #{q.limit_val} ROWS ONLY", else: ""
          "#{ord} OFFSET #{q.offset_val} ROWS#{fetch}"

        drv == "sqlsrv" ->
          ""

        is_integer(q.limit_val) and is_integer(q.offset_val) ->
          " LIMIT #{q.limit_val} OFFSET #{q.offset_val}"

        is_integer(q.limit_val) ->
          " LIMIT #{q.limit_val}"

        is_integer(q.offset_val) ->
          " LIMIT -1 OFFSET #{q.offset_val}"

        true ->
          ""
      end

    tail_lock =
      case {drv, q.lock_mode} do
        {"pgsql", :update} -> " FOR UPDATE"
        {"mysql", :update} -> " FOR UPDATE"
        {"pgsql", :share} -> " FOR SHARE"
        {"mysql", :share} -> " LOCK IN SHARE MODE"
        _ -> ""
      end

    sql =
      "SELECT #{distinct_sql}#{top_sql}#{cols} FROM #{table_q}#{sqlsrv_lock}#{joins_sql}#{where_sql}#{group_sql}#{order_sql}#{limit_offset_sql}#{tail_lock}"

    {sql, bindings}
  end

  def get(%__MODULE__{} = q) do
    maybe_record_live_read(q)
    {sql, bindings} = to_sql(q)
    Db.select(sql, bindings, q.connection)
  end

  def first(%__MODULE__{} = q) do
    q |> limit(1) |> get() |> List.first()
  end

  def find(%__MODULE__{} = q, id, primary_key \\ "id") do
    q |> where(primary_key, id) |> first()
  end

  def value(%__MODULE__{} = q, column) do
    col = to_string(column)

    case q |> select([col]) |> first() do
      nil -> nil
      row -> Map.get(row, col)
    end
  end

  def pluck(%__MODULE__{} = q, column, key_column \\ nil) do
    col = to_string(column)

    if is_nil(key_column) do
      q |> select([col]) |> get() |> Enum.map(&Map.get(&1, col))
    else
      kcol = to_string(key_column)

      q
      |> select([kcol, col])
      |> get()
      |> Map.new(fn row -> {Map.get(row, kcol), Map.get(row, col)} end)
    end
  end

  def count(%__MODULE__{} = q, column \\ "*") do
    maybe_record_live_read(q)

    if q.distinct or q.groups != [] do
      sub_q =
        if q.groups != [] and q.columns == ["*"] do
          %{q | columns: q.groups, orders: [], limit_val: nil, offset_val: nil, lock_mode: nil}
        else
          %{q | orders: [], limit_val: nil, offset_val: nil, lock_mode: nil}
        end

      {sub_sql, bindings} = to_sql(sub_q)
      row = Db.select_one("SELECT COUNT(*) AS _lyn_count FROM (#{sub_sql}) AS _lyn_sub", bindings, q.connection)
      to_int(row && row["_lyn_count"])
    else
      col_sql = Db.quote_identifier!(to_string(column), q.connection)
      table_q = Db.quote_identifier!(q.table, q.connection)

      joins_sql =
        Enum.map_join(q.joins, "", fn {type, tbl, first, op, second} ->
          " #{type} JOIN #{Db.quote_identifier!(tbl, q.connection)} ON #{Db.quote_identifier!(first, q.connection)} #{op} #{Db.quote_identifier!(second, q.connection)}"
        end)

      {where_sql, bindings} = compile_wheres(q.wheres, q.connection)
      row = Db.select_one("SELECT COUNT(#{col_sql}) AS _lyn_count FROM #{table_q}#{joins_sql}#{where_sql}", bindings, q.connection)
      to_int(row && row["_lyn_count"])
    end
  end

  def exists?(%__MODULE__{} = q), do: count(q) > 0

  def paginate(%__MODULE__{} = q, per_page \\ 15, page \\ 1) do
    pp = min(1000, max(1, trunc(per_page)))
    pg = max(1, trunc(page))
    total = count(q)
    last_page = max(1, div(total + pp - 1, pp))
    items = q |> limit(pp) |> offset((pg - 1) * pp) |> get()

    %{
      "items" => items,
      "total" => total,
      "page" => pg,
      "perPage" => pp,
      "lastPage" => last_page,
      "hasMore" => pg < last_page
    }
  end

  def insert(%__MODULE__{} = q, data) when is_map(data), do: insert(q, [data])

  def insert(%__MODULE__{} = q, rows) when is_list(rows) do
    if rows == [] do
      0
    else
      cols = rows |> hd() |> Map.keys() |> Enum.map(&to_string/1)
      cols_sql = Enum.map_join(cols, ", ", &Db.quote_identifier!(&1, q.connection))
      table_q = Db.quote_identifier!(q.table, q.connection)
      placeholder_row = "(" <> Enum.map_join(cols, ", ", fn _ -> "?" end) <> ")"
      values_sql = Enum.map_join(rows, ", ", fn _ -> placeholder_row end)

      bindings =
        Enum.flat_map(rows, fn row ->
          str_row = Map.new(row, fn {k, v} -> {to_string(k), v} end)
          Enum.map(cols, &Map.get(str_row, &1))
        end)

      affected = Db.statement("INSERT INTO #{table_q} (#{cols_sql}) VALUES #{values_sql}", bindings, q.connection)

      if affected > 0 do
        maybe_notify_live(q, "insert", %{"rows" => affected})
      end

      affected
    end
  end

  def insert_get_id(%__MODULE__{} = q, data) when is_map(data) do
    str_row = Map.new(data, fn {k, v} -> {to_string(k), v} end)
    cols = Map.keys(str_row)
    cols_sql = Enum.map_join(cols, ", ", &Db.quote_identifier!(&1, q.connection))
    placeholders = Enum.map_join(cols, ", ", fn _ -> "?" end)
    table_q = Db.quote_identifier!(q.table, q.connection)
    bindings = Enum.map(cols, &Map.get(str_row, &1))

    id = Db.insert("INSERT INTO #{table_q} (#{cols_sql}) VALUES (#{placeholders})", bindings, q.connection)
    maybe_notify_live(q, "insert", %{"id" => id})
    id
  end

  def update(%__MODULE__{} = q, data) when is_map(data) do
    only_wheres!(q, "update")

    if map_size(data) == 0 do
      0
    else
      str_row = Map.new(data, fn {k, v} -> {to_string(k), v} end)
      cols = Map.keys(str_row)
      set_sql = Enum.map_join(cols, ", ", fn c -> "#{Db.quote_identifier!(c, q.connection)} = ?" end)
      set_bindings = Enum.map(cols, &Map.get(str_row, &1))
      {where_sql, where_bindings} = compile_wheres(q.wheres, q.connection)
      table_q = Db.quote_identifier!(q.table, q.connection)

      affected =
        Db.statement("UPDATE #{table_q} SET #{set_sql}#{where_sql}", set_bindings ++ where_bindings, q.connection)

      if affected > 0 do
        maybe_notify_live(q, "update", %{"rows" => affected, "where" => tracked_wheres(q)})
      end

      affected
    end
  end

  def increment(%__MODULE__{} = q, column, amount \\ 1) when is_number(amount) do
    only_wheres!(q, "increment")
    col_q = Db.quote_identifier!(to_string(column), q.connection)
    table_q = Db.quote_identifier!(q.table, q.connection)
    {where_sql, where_bindings} = compile_wheres(q.wheres, q.connection)

    affected =
      Db.statement(
        "UPDATE #{table_q} SET #{col_q} = #{col_q} + ?#{where_sql}",
        [amount | where_bindings],
        q.connection
      )

    if affected > 0 do
      maybe_notify_live(q, "update", %{"rows" => affected, "where" => tracked_wheres(q)})
    end

    affected
  end

  def decrement(%__MODULE__{} = q, column, amount \\ 1) when is_number(amount) do
    only_wheres!(q, "decrement")
    increment(q, column, -amount)
  end

  def delete(%__MODULE__{} = q) do
    only_wheres!(q, "delete")
    table_q = Db.quote_identifier!(q.table, q.connection)
    {where_sql, where_bindings} = compile_wheres(q.wheres, q.connection)
    affected = Db.statement("DELETE FROM #{table_q}#{where_sql}", where_bindings, q.connection)

    if affected > 0 do
      maybe_notify_live(q, "delete", %{"rows" => affected, "where" => tracked_wheres(q)})
    end

    affected
  end

  def upsert(%__MODULE__{} = q, data, unique_by, update_columns \\ nil) do
    rows = if is_map(data), do: [data], else: data
    if rows == [], do: 0, else: do_upsert(q, rows, Enum.map(unique_by, &to_string/1), update_columns)
  end

  defp do_upsert(q, rows, unique_by, update_columns) do
    cols = rows |> hd() |> Map.keys() |> Enum.map(&to_string/1)
    upd_cols =
      case update_columns do
        nil -> Enum.reject(cols, &(&1 in unique_by))
        list -> Enum.map(list, &to_string/1)
      end

    cols_sql = Enum.map_join(cols, ", ", &Db.quote_identifier!(&1, q.connection))
    uniq_sql = Enum.map_join(unique_by, ", ", &Db.quote_identifier!(&1, q.connection))
    table_q = Db.quote_identifier!(q.table, q.connection)
    placeholder_row = "(" <> Enum.map_join(cols, ", ", fn _ -> "?" end) <> ")"
    values_sql = Enum.map_join(rows, ", ", fn _ -> placeholder_row end)

    bindings =
      Enum.flat_map(rows, fn row ->
        str_row = Map.new(row, fn {k, v} -> {to_string(k), v} end)
        Enum.map(cols, &Map.get(str_row, &1))
      end)

    conflict_sql =
      if upd_cols == [] do
        " ON CONFLICT (#{uniq_sql}) DO NOTHING"
      else
        sets =
          Enum.map_join(upd_cols, ", ", fn c ->
            cq = Db.quote_identifier!(c, q.connection)
            "#{cq} = excluded.#{cq}"
          end)

        " ON CONFLICT (#{uniq_sql}) DO UPDATE SET #{sets}"
      end

    Db.statement("INSERT INTO #{table_q} (#{cols_sql}) VALUES #{values_sql}#{conflict_sql}", bindings, q.connection)
  end

  # An UPDATE or DELETE has only the where conditions: a limit, offset, join or group left out without a word would
  # change every matching row
  defp only_wheres!(q, name) do
    part =
      cond do
        q.joins != [] -> "join"
        q.groups != [] -> "group_by"
        q.limit_val != nil -> "limit"
        q.offset_val != nil -> "offset"
        true -> nil
      end

    if part do
      raise ArgumentError,
            "#{name} can't follow #{part}, which it would leave out: pick the rows first, for example " <>
              "ids = Query.pluck(q, \"id\"), then Query.where_in(\"id\", ids) |> Query.#{name}"
    end
  end

  defp compile_wheres([], _conn), do: {"", []}

  defp compile_wheres(wheres, conn) do
    {parts, bindings} =
      wheres
      |> Enum.with_index()
      |> Enum.reduce({[], []}, fn {clause, idx}, {sql_acc, bind_acc} ->
        {bool, fragment, b} = compile_clause(clause, conn)
        prefix = if idx == 0, do: "", else: " #{bool} "
        {sql_acc ++ [prefix <> fragment], bind_acc ++ b}
      end)

    {" WHERE " <> Enum.join(parts, ""), bindings}
  end

  defp compile_clause({:basic, bool, col, op, val}, conn) do
    {bool, "#{Db.quote_identifier!(col, conn)} #{op} ?", [val]}
  end

  defp compile_clause({:null, bool, col, not?}, conn) do
    kw = if not?, do: "IS NOT NULL", else: "IS NULL"
    {bool, "#{Db.quote_identifier!(col, conn)} #{kw}", []}
  end

  defp compile_clause({:in, bool, col, values, not?}, conn) do
    cond do
      values == [] ->
        {bool, if(not?, do: "1 = 1", else: "1 = 0"), []}

      true ->
        placeholders = Enum.map_join(values, ", ", fn _ -> "?" end)
        kw = if not?, do: "NOT IN", else: "IN"
        {bool, "#{Db.quote_identifier!(col, conn)} #{kw} (#{placeholders})", values}
    end
  end

  defp compile_clause({:nested, bool, sub}, conn) do
    {sub_sql, b} = compile_wheres(sub.wheres, conn)
    stripped = String.replace_prefix(sub_sql, " WHERE ", "")
    {bool, "(#{stripped})", b}
  end

  defp normalize_bool!(b) do
    up = b |> to_string() |> String.trim() |> String.upcase()
    if up in ["AND", "OR"], do: up, else: raise(ArgumentError, "Invalid boolean operator: #{inspect(b)}")
  end

  defp to_int(nil), do: 0
  defp to_int(i) when is_integer(i), do: i
  defp to_int(s) when is_binary(s), do: String.to_integer(s)

  defp maybe_record_live_read(q) do
    if Code.ensure_loaded?(Lyn.Live) and Lyn.Live.tracking_reads?() do
      Lyn.Live.record_read(q.table, tracked_wheres(q))
    end
  end

  defp maybe_notify_live(q, action, context) do
    if Code.ensure_loaded?(Lyn.Live) and Lyn.Live.has_watchers?() do
      Lyn.Live.notify_table(q.table, action, context, q.connection)
    end
  end
end
