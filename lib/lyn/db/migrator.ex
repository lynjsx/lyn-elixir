defmodule Lyn.Db.Migrator do
  @moduledoc """
  Database migration runner tracking `_lyn_migrations` batches for `.exs` and `.sql` files.
  """

  alias Lyn.Db
  alias Lyn.Db.{Query, Schema, Table}

  @table "_lyn_migrations"

  def table_name, do: @table

  defstruct directory: nil, connection: "default"

  def new(directory, connection \\ "default") do
    %__MODULE__{directory: directory, connection: to_string(connection)}
  end

  def ensure_table(%__MODULE__{connection: conn}) do
    Db.enable_wal(conn)

    Schema.create(
      @table,
      fn t ->
        t
        |> Table.id()
        |> Table.string("migration")
        |> Table.unique_col()
        |> Table.integer("batch")
        |> Table.timestamp("ran_at")
        |> Table.default_current()
      end,
      if_not_exists: true,
      connection: conn
    )
  end

  @doc """
  Whether the migrations can run on this connection. Those written in Elixir name the default one wherever they name none
  (`Schema.create("users", ...)`), so on another connection only a folder with `.sql` files alone can run.
  """
  def runnable?(%__MODULE__{connection: "default"}), do: true
  def runnable?(%__MODULE__{} = m), do: m.directory |> migration_files() |> Enum.all?(&String.ends_with?(&1, ".sql"))

  @doc "Runs what hasn't run yet, and gives the names. Somebody who asks for the same at the same time waits, and finds nothing to do."
  def migrate(%__MODULE__{} = m), do: alone(m, fn -> run_pending(m) end)

  defp run_pending(m) do
    ensure_table(m)
    ran = ran_map(m)
    files = migration_files(m.directory)
    next_batch = last_batch(m) + 1

    Enum.reduce(files, [], fn file, executed ->
      name = Path.basename(file)
      validate_name!(name)

      if Map.has_key?(ran, name) do
        executed
      else
        run_migration_file(file, :up, m.connection)

        Db.table(@table, m.connection)
        |> Query.insert(%{"migration" => name, "batch" => next_batch})

        executed ++ [name]
      end
    end)
  end

  @doc "Undoes the last batch, or the last `steps` batches, and gives the names."
  def rollback(%__MODULE__{} = m, steps \\ 1), do: alone(m, fn -> undo_batches(m, steps) end)

  defp alone(m, fun), do: :global.trans({{__MODULE__, m.connection}, self()}, fun, [node()])

  defp undo_batches(m, steps) do
    ensure_table(m)
    steps = max(1, trunc(steps))

    batches =
      Db.select("SELECT DISTINCT batch FROM #{Db.quote_identifier!(@table, m.connection)} ORDER BY batch DESC LIMIT ?", [steps], m.connection)
      |> Enum.map(& &1["batch"])

    if batches == [] do
      []
    else
      rows =
        Db.table(@table, m.connection)
        |> Query.where_in("batch", batches)
        |> Query.order_by("batch", "DESC")
        |> Query.order_by("id", "DESC")
        |> Query.get()

      Enum.map(rows, fn row ->
        name = row["migration"]
        validate_name!(name)
        file = Path.join(m.directory, name)

        if File.regular?(file) do
          run_migration_file(file, :down, m.connection)
        end

        Db.table(@table, m.connection) |> Query.where("id", row["id"]) |> Query.delete()
        name
      end)
    end
  end

  @doc "Every migration and whether it has run. Only looks: where nothing has run yet, no table is made for it."
  def status(%__MODULE__{} = m) do
    ran = if Schema.has_table?(@table, m.connection), do: ran_map(m), else: %{}
    files = migration_files(m.directory) |> Enum.map(&Path.basename/1)
    all_names = (files ++ Map.keys(ran)) |> Enum.uniq() |> Enum.sort()

    Enum.map(all_names, fn name ->
      case Map.get(ran, name) do
        nil ->
          %{"migration" => name, "status" => "pending", "batch" => nil, "ran_at" => nil}

        row ->
          %{"migration" => name, "status" => "ran", "batch" => row["batch"], "ran_at" => row["ran_at"]}
      end
    end)
  end

  defp ran_map(%__MODULE__{connection: conn}) do
    Db.table(@table, conn)
    |> Query.get()
    |> Map.new(fn row -> {row["migration"], row} end)
  end

  defp last_batch(%__MODULE__{connection: conn}) do
    row = Db.select_one("SELECT MAX(batch) AS b FROM #{Db.quote_identifier!(@table, conn)}", [], conn)
    (row && row["b"]) || 0
  end

  defp migration_files(dir) do
    if File.dir?(dir) do
      dir
      |> File.ls!()
      |> Enum.filter(&(String.ends_with?(&1, ".exs") or String.ends_with?(&1, ".sql")))
      |> Enum.sort()
      |> Enum.map(&Path.join(dir, &1))
    else
      []
    end
  end

  defp validate_name!(name) do
    if String.contains?(name, ["/", "\\", "..", <<0>>]) do
      raise ArgumentError, "Invalid migration filename: #{inspect(name)}"
    end
  end

  # What goes wrong in a migration names its file. It may take as long as it needs: a large table's index does
  defp run_migration_file(file, direction, connection) do
    Db.without_time_limit(fn -> run_file(file, direction, connection) end)
  rescue
    e ->
      message = "Migration #{Path.basename(file)} failed: #{Exception.message(e)}"
      # (of its own kind where that has a message to change: who asks for a database's error gets one)
      reraise if(is_map_key(e, :message), do: Map.put(e, :message, message), else: RuntimeError.exception(message)), __STACKTRACE__
  end

  defp run_file(file, direction, connection) do
    cond do
      String.ends_with?(file, ".sql") ->
        content = File.read!(file)
        [up_sql | rest] = Regex.split(~r/^--\s*down\s*$/im, content, parts: 2)
        down_sql = List.first(rest) || ""
        sql = if direction == :up, do: String.trim(up_sql), else: String.trim(down_sql)
        if sql != "", do: Db.exec_raw(sql, connection)

      String.ends_with?(file, ".exs") ->
        {spec, _} = Code.eval_file(file)
        fun = if is_map(spec), do: Map.get(spec, direction) || Map.get(spec, to_string(direction)), else: nil

        cond do
          is_function(fun, 0) -> fun.()
          is_function(fun, 1) -> fun.(connection)
          not is_map(spec) -> raise ArgumentError, "it has to end with a map: %{up: fn -> ... end, down: fn -> ... end}"
          true -> raise ArgumentError, "it has no function `#{direction}`"
        end
    end
  end
end
