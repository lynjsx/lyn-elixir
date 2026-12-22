defmodule Lyn.Db.ColumnDef do
  @moduledoc "Column definition builder for `Lyn.Db.Table`."

  alias Lyn.Db

  defstruct name: nil,
            type: :string,
            length: 255,
            nullable: false,
            unique: false,
            has_default: false,
            default_val: nil,
            default_current: false

  def nullable(%__MODULE__{} = c, flag \\ true), do: %{c | nullable: !!flag}
  def unique(%__MODULE__{} = c, flag \\ true), do: %{c | unique: !!flag}
  def default(%__MODULE__{} = c, val), do: %{c | has_default: true, default_val: val, default_current: false}
  def default_current(%__MODULE__{} = c), do: %{c | default_current: true, has_default: false}

  def to_sql(%__MODULE__{} = c, driver, connection, references_id \\ false) do
    col_q = Db.quote_identifier!(c.name, connection)

    type_sql =
      case {c.type, driver} do
        {:id, "sqlite"} -> "INTEGER PRIMARY KEY AUTOINCREMENT"
        {:id, "mysql"} -> "BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY"
        {:id, "pgsql"} -> "BIGSERIAL PRIMARY KEY"
        {:id, "sqlsrv"} -> "BIGINT IDENTITY(1,1) PRIMARY KEY"
        {:string, "sqlite"} -> "TEXT"
        {:string, "sqlsrv"} -> "NVARCHAR(#{c.length})"
        {:string, _} -> "VARCHAR(#{c.length})"
        {:text, _} -> "TEXT"
        {:integer, "mysql"} when references_id -> "BIGINT UNSIGNED"
        {:integer, _} -> "INTEGER"
        {:float, "pgsql"} -> "DOUBLE PRECISION"
        {:float, "sqlsrv"} -> "FLOAT"
        {:float, _} -> "REAL"
        {:boolean, "pgsql"} -> "BOOLEAN"
        {:boolean, "sqlsrv"} -> "BIT"
        {:boolean, _} -> "INTEGER"
        {:timestamp, "sqlite"} -> "TEXT"
        {:timestamp, "sqlsrv"} -> "DATETIME2"
        {:timestamp, _} -> "TIMESTAMP"
        {:json, "pgsql"} -> "JSONB"
        {:json, "mysql"} -> "JSON"
        {:json, "sqlsrv"} -> "NVARCHAR(MAX)"
        {:json, _} -> "TEXT"
      end

    if c.type == :id do
      "#{col_q} #{type_sql}"
    else
      null_sql = if c.nullable, do: "", else: " NOT NULL"
      uniq_sql = if c.unique, do: " UNIQUE", else: ""

      def_sql =
        cond do
          c.default_current ->
            " DEFAULT CURRENT_TIMESTAMP"

          c.has_default ->
            " DEFAULT #{format_default(c.default_val, c.type, driver)}"

          true ->
            ""
        end

      "#{col_q} #{type_sql}#{null_sql}#{uniq_sql}#{def_sql}"
    end
  end

  defp format_default(nil, _type, _driver), do: "NULL"
  defp format_default(true, :boolean, "pgsql"), do: "TRUE"
  defp format_default(false, :boolean, "pgsql"), do: "FALSE"
  defp format_default(true, _type, _driver), do: "1"
  defp format_default(false, _type, _driver), do: "0"
  defp format_default(n, _type, _driver) when is_integer(n) or is_float(n), do: to_string(n)

  defp format_default(s, _type, _driver) when is_binary(s) do
    "'" <> String.replace(s, "'", "''") <> "'"
  end
end

defmodule Lyn.Db.Table do
  @moduledoc "Fluent DDL table blueprint for `Lyn.Db.Schema.create/3`."

  alias Lyn.Db
  alias Lyn.Db.ColumnDef

  @fk_actions ["CASCADE", "SET NULL", "RESTRICT", "NO ACTION"]

  defstruct name: nil,
            columns: [],
            indexes: [],
            foreigns: []

  def new(name) when is_binary(name), do: %__MODULE__{name: name}

  def id(%__MODULE__{} = t, col \\ "id"), do: add_col(t, %ColumnDef{name: to_string(col), type: :id})
  def string(%__MODULE__{} = t, col, len \\ 255), do: add_col(t, %ColumnDef{name: to_string(col), type: :string, length: len})
  def text(%__MODULE__{} = t, col), do: add_col(t, %ColumnDef{name: to_string(col), type: :text})
  def integer(%__MODULE__{} = t, col), do: add_col(t, %ColumnDef{name: to_string(col), type: :integer})
  def float(%__MODULE__{} = t, col), do: add_col(t, %ColumnDef{name: to_string(col), type: :float})
  def boolean(%__MODULE__{} = t, col), do: add_col(t, %ColumnDef{name: to_string(col), type: :boolean})
  def timestamp(%__MODULE__{} = t, col), do: add_col(t, %ColumnDef{name: to_string(col), type: :timestamp})
  def json(%__MODULE__{} = t, col), do: add_col(t, %ColumnDef{name: to_string(col), type: :json})

  def nullable(%__MODULE__{} = t, flag \\ true), do: update_last_col(t, &ColumnDef.nullable(&1, flag))
  def unique_col(%__MODULE__{} = t, flag \\ true), do: update_last_col(t, &ColumnDef.unique(&1, flag))
  def default(%__MODULE__{} = t, val), do: update_last_col(t, &ColumnDef.default(&1, val))
  def default_current(%__MODULE__{} = t), do: update_last_col(t, &ColumnDef.default_current(&1))

  def timestamps(%__MODULE__{} = t) do
    t
    |> timestamp("created_at")
    |> default_current()
    |> timestamp("updated_at")
    |> nullable()
  end

  def index(%__MODULE__{} = t, cols, name \\ nil) do
    col_list = cols |> List.wrap() |> Enum.map(&to_string/1)
    idx_name = name || "#{t.name}_#{Enum.join(col_list, "_")}_idx"
    %{t | indexes: t.indexes ++ [{:index, idx_name, col_list}]}
  end

  def unique(%__MODULE__{} = t, cols, name \\ nil) do
    col_list = cols |> List.wrap() |> Enum.map(&to_string/1)
    idx_name = name || "#{t.name}_#{Enum.join(col_list, "_")}_uniq"
    %{t | indexes: t.indexes ++ [{:unique, idx_name, col_list}]}
  end

  def foreign(%__MODULE__{} = t, col, ref_table, ref_col \\ "id", on_delete \\ "CASCADE") do
    action = on_delete |> to_string() |> String.trim() |> String.upcase()
    if action not in @fk_actions, do: raise(ArgumentError, "Invalid ON DELETE action: #{inspect(on_delete)}")
    %{t | foreigns: t.foreigns ++ [{to_string(col), to_string(ref_table), to_string(ref_col), action}]}
  end

  def to_statements(%__MODULE__{} = t, driver, connection, if_not_exists \\ false) do
    table_q = Db.quote_identifier!(t.name, connection)
    ref_ids = MapSet.new(for {c, _rt, "id", _act} <- t.foreigns, do: c)

    col_defs =
      Enum.map(t.columns, fn col ->
        ColumnDef.to_sql(col, driver, connection, MapSet.member?(ref_ids, col.name))
      end)

    fk_defs =
      Enum.map(t.foreigns, fn {col, rt, rc, action} ->
        "FOREIGN KEY (#{Db.quote_identifier!(col, connection)}) REFERENCES #{Db.quote_identifier!(rt, connection)} (#{Db.quote_identifier!(rc, connection)}) ON DELETE #{action}"
      end)

    {inline_idxs, separate_idxs} =
      if driver == "mysql" do
        inlines =
          Enum.map(t.indexes, fn {kind, idx_name, cols} ->
            kw = if kind == :unique, do: "UNIQUE INDEX", else: "INDEX"
            cs = Enum.map_join(cols, ", ", &Db.quote_identifier!(&1, connection))
            "#{kw} #{Db.quote_identifier!(idx_name, connection)} (#{cs})"
          end)

        {inlines, []}
      else
        sep =
          Enum.map(t.indexes, fn {kind, idx_name, cols} ->
            kw = if kind == :unique, do: "CREATE UNIQUE INDEX IF NOT EXISTS", else: "CREATE INDEX IF NOT EXISTS"
            cs = Enum.map_join(cols, ", ", &Db.quote_identifier!(&1, connection))
            "#{kw} #{Db.quote_identifier!(idx_name, connection)} ON #{table_q} (#{cs})"
          end)

        {[], sep}
      end

    ine = if if_not_exists, do: "IF NOT EXISTS ", else: ""
    body = Enum.join(col_defs ++ fk_defs ++ inline_idxs, ", ")
    ["CREATE TABLE #{ine}#{table_q} (#{body})" | separate_idxs]
  end

  defp add_col(%__MODULE__{} = t, col), do: %{t | columns: t.columns ++ [col]}

  defp update_last_col(%__MODULE__{columns: []} = t, _fun), do: t

  defp update_last_col(%__MODULE__{columns: cols} = t, fun) do
    {init, [last]} = Enum.split(cols, -1)
    %{t | columns: init ++ [fun.(last)]}
  end
end

defmodule Lyn.Db.Schema do
  @moduledoc "Cross-dialect DDL Schema builder (`create`, `drop_if_exists`, `has_table?`, `tables`, `columns`)."

  alias Lyn.Db
  alias Lyn.Db.Table

  def create(table_name, definition_fn, opts \\ []) when is_binary(table_name) and is_function(definition_fn, 1) do
    if_not_exists = Keyword.get(opts, :if_not_exists, false)
    connection = Keyword.get(opts, :connection, "default") |> to_string()
    driver = Db.driver(connection)

    blueprint = definition_fn.(Table.new(table_name))
    stmts = Table.to_statements(blueprint, driver, connection, if_not_exists)

    Enum.each(stmts, fn sql ->
      Db.statement(sql, [], connection)
    end)

    :ok
  end

  def drop_if_exists(table_name, connection \\ "default") when is_binary(table_name) do
    table_q = Db.quote_identifier!(table_name, connection)
    Db.statement("DROP TABLE IF EXISTS #{table_q}", [], connection)
    :ok
  end

  def has_table?(table_name, connection \\ "default") when is_binary(table_name) do
    table_name in tables(connection)
  end

  def tables(connection \\ "default") do
    case Db.driver(connection) do
      "sqlite" ->
        Db.select(
          "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite\\_%' ESCAPE '\\' ORDER BY name",
          [],
          connection
        )
        |> Enum.map(& &1["name"])

      "pgsql" ->
        Db.select("SELECT tablename AS name FROM pg_tables WHERE schemaname = current_schema() ORDER BY tablename", [], connection)
        |> Enum.map(& &1["name"])

      "mysql" ->
        Db.select("SHOW TABLES", [], connection)
        |> Enum.map(fn row -> row |> Map.values() |> hd() end)
        |> Enum.sort()

      "sqlsrv" ->
        Db.select("SELECT TABLE_NAME AS name FROM INFORMATION_SCHEMA.TABLES WHERE TABLE_TYPE = 'BASE TABLE' ORDER BY TABLE_NAME", [], connection)
        |> Enum.map(& &1["name"])
    end
  end

  def columns(table_name, connection \\ "default") when is_binary(table_name) do
    table_q = Db.quote_identifier!(table_name, connection)

    case Db.driver(connection) do
      "sqlite" ->
        Db.select("PRAGMA table_info(#{table_q})", [], connection)
        |> Enum.map(fn row ->
          %{
            "name" => row["name"],
            "type" => row["type"] || "",
            "nullable" => row["notnull"] == 0,
            "default" => row["dflt_value"],
            "pk" => (row["pk"] || 0) > 0
          }
        end)

      _ ->
        []
    end
  end
end
