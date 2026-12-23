defmodule Lyn.StudioConnectionsTest do
  @moduledoc """
  The app's other database connections in Studio: each action on the one it was asked for, and never on the default one in its
  place, nor the other way round.
  """
  use ExUnit.Case, async: false

  import Lyn.Test.FullApp

  alias Lyn.Db
  alias Lyn.Db.Migrator

  @sql %{
    "database/migrations/001_a.sql" => "CREATE TABLE a (id INTEGER);\n-- down\nDROP TABLE a;\n",
    "database/migrations/002_b.sql" => "CREATE TABLE b (id INTEGER);\n-- down\nDROP TABLE b;\n"
  }

  defp app(files \\ %{}) do
    {dir, app, client} = make(Map.merge(%{"lyn.json" => ~s({"database": "app.sqlite", "sources": {"ui": "Connections.Ui"}}), "ui/pages/index.lynx" => "def Index(), do: <p>Hi</p>\n"}, files))
    studio(client, "db/connections")
    Db.register("sqlite:" <> Path.join(dir, "reports.sqlite"), name: "reports")
    Db.exec_raw("CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT); INSERT INTO people VALUES (1, 'default')")

    Db.exec_raw(
      "CREATE TABLE sales (year INTEGER, shop TEXT, sum REAL, PRIMARY KEY (year, shop)) WITHOUT ROWID; INSERT INTO sales VALUES (2026, 'A', 1.5), (2026, 'B', 2)",
      "reports"
    )

    %{dir: dir, app: app, client: client}
  end

  # Everything in a database
  defp all(connection) do
    for %{"name" => name} <- Db.select("SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name", [], connection), do: {name, Db.select("SELECT * FROM \"#{name}\"", [], connection)}
  end

  defp names(connection), do: Enum.map(all(connection), &elem(&1, 0))

  # Each of the six actions on a connection of this name
  defp ask(client, name) do
    query = URI.encode_www_form(name)

    [
      refused(client, :studio, "db/tables?connection=" <> query),
      refused(client, :studio, "db/rows?table=people&connection=" <> query),
      refused(client, :studio, "migrations?connection=" <> query),
      refused(client, :studio, "db/query", %{"sql" => "SELECT 1", "connection" => name}),
      refused(client, :studio, "migrations/run", %{"connection" => name}),
      refused(client, :studio, "migrations/rollback", %{"connection" => name})
    ]
  end

  test "the default one first, then as registered; without a default one the others are there" do
    %{client: client, dir: dir} = app()
    for name <- ["b c", "a/b", :list], do: Db.register("sqlite:" <> Path.join(dir, "x.sqlite"), name: name)
    # (registered again, it keeps its place)
    Db.register("sqlite:" <> Path.join(dir, "reports.sqlite"), name: "reports")
    assert %{"default" => "default", "connections" => connections} = studio(client, "db/connections")
    assert Enum.map(connections, & &1["name"]) == ["default", "reports", "b c", "a/b", "list"]
    assert Enum.uniq(Enum.map(connections, & &1["driver"])) == ["sqlite"]
    assert Db.connections() |> hd() == {"default", "sqlite"}
    # Asking opened none of them
    refute File.exists?(Path.join(dir, "x.sqlite"))
    assert %{"connected" => true, "tables" => []} = studio(client, "db/tables?connection=a%2Fb")

    {_, _, client} = make(%{"lyn.json" => "{}"})
    assert %{"default" => nil, "connections" => []} = studio(client, "db/connections")
    Db.register("sqlite::memory:", name: "only")
    assert %{"default" => nil, "connections" => [%{"name" => "only"}]} = studio(client, "db/connections")
    assert %{"connected" => false} = studio(client, "db/tables")
    assert %{"connected" => false} = studio(client, "migrations")
    assert %{"connected" => true} = studio(client, "db/tables?connection=only")
  end

  test "an unknown name, and one that isn't text, on all six actions; the names become no atoms" do
    %{client: client} = app(@sql)
    before = {all("default"), all("reports")}
    ask(client, "the first one loads modules")
    atoms = :erlang.system_info(:atom_count)

    for name <- ["nobody_made_this_one", "Reports", "reports ", "../app", "default "], answer <- ask(client, name) do
      assert {404, "No connection is called \"#{name}\""} == answer
    end

    assert :erlang.system_info(:atom_count) == atoms
    for {status, message} <- ask(client, String.duplicate("n", 500)), do: assert({404, true} == {status, String.length(message) < 150})
    # The connection comes before everything else that may be wrong
    assert {404, _} = refused(client, :studio, "db/query", %{"sql" => "", "connection" => "nobody"})

    for action <- ["db/query", "migrations/run", "migrations/rollback"], value <- [["reports"], %{}, true, 7] do
      assert {422, "\"connection\" must be text"} == refused(client, :studio, action, %{"sql" => "SELECT 1", "connection" => value})
    end

    assert {all("default"), all("reports")} == before
    # Empty or null is the default one, and it has a name too
    for value <- [nil, "", "default"] do
      assert %{"rows" => [%{"name" => "default"}]} = studio(client, "db/query", %{"sql" => "SELECT name FROM people", "connection" => value})
    end
  end

  test "its tables and rows, not the default's, and no rows are counted for the list" do
    %{client: client} = app()
    Db.enable_query_log()
    Db.flush_query_log()
    assert %{"tables" => [%{"name" => "sales", "rows" => nil, "columns" => columns}]} = studio(client, "db/tables?connection=reports")
    assert Enum.map(columns, &{&1["name"], &1["pk"]}) == [{"year", true}, {"shop", true}, {"sum", false}]
    assert %{"tables" => [%{"name" => "people", "rows" => 1}]} = studio(client, "db/tables")
    assert %{"total" => 2, "items" => [%{"shop" => "A"}, %{"shop" => "B"}]} = studio(client, "db/rows?connection=reports&table=sales")
    assert {404, "Unknown table"} == refused(client, :studio, "db/rows?connection=reports&table=people")
    assert {404, "Unknown table"} == refused(client, :studio, "db/rows?table=sales")

    # Written only when that is asked for, and there
    assert %{"rows" => [%{"n" => 2}], "count" => 1} = studio(client, "db/query", %{"connection" => "reports", "sql" => "SELECT COUNT(*) AS n FROM sales"})
    delete = %{"connection" => "reports", "sql" => "DELETE FROM sales WHERE shop = 'A'"}
    assert {403, "Not run, because " <> _} = refused(client, :studio, "db/query", delete)
    assert {500, "no such table: people"} = refused(client, :studio, "db/query", %{"connection" => "reports", "sql" => "SELECT * FROM people"})
    assert length(Db.select("SELECT * FROM sales", [], "reports")) == 2
    assert %{"affected" => 1} = studio(client, "db/query", Map.put(delete, "allowWrite", true))
    assert [%{"shop" => "B"}] = Db.select("SELECT shop FROM sales", [], "reports")
    assert [_] = Db.select("SELECT * FROM people")
  end

  test "a write that is stopped, fails or begins a transaction leaves none open for the app" do
    %{client: client, dir: dir} = app()
    # Another connection to the same file, as another process has it
    {:ok, other} = Lyn.Db.SqlitePort.start_link(path: Path.join(dir, "app.sqlite"))
    seen = fn id -> elem(Lyn.Db.SqlitePort.query(other, "SELECT name FROM people WHERE id = ?", [id]), 1).rows end
    typed = fn sql -> refused(client, :studio, "db/query", %{"sql" => sql, "allowWrite" => true}) end

    cases = [
      {"BEGIN", 422, "was rolled back"},
      {"BEGIN; INSERT INTO people VALUES (50, 'lost')", 422, "was rolled back"},
      {"SAVEPOINT s; INSERT INTO people VALUES (50, 'lost')", 422, "was rolled back"},
      {"BEGIN; INSERT INTO people VALUES (50, 'lost'); INSERT INTO people VALUES (1, 'twice')", 500, "UNIQUE"},
      {"INSERT INTO people VALUES (1, 'twice')", 500, "UNIQUE"}
    ]

    for {{sql, status, why}, number} <- Enum.with_index(cases, 100) do
      assert {^status, said} = typed.(sql)
      assert said =~ why, sql
      Db.statement("INSERT INTO people VALUES (?, 'after')", [number])
      assert seen.(number) == [%{"name" => "after"}], sql
    end

    endless = "INSERT INTO people WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT i, 'x' FROM n WHERE i < 0"

    for {sql, number} <- [{endless, 200}, {"BEGIN; " <> endless, 201}] do
      assert_raise Db.Error, "Stopped: it ran longer than 0.2 second(s)", fn -> Db.typed(sql, timeout: 200) end
      Db.statement("INSERT INTO people VALUES (?, 'after')", [number])
      assert seen.(number) == [%{"name" => "after"}], sql
    end

    # Several statements with their COMMIT are kept, and in a transaction of the app's own nothing is taken back
    assert %{"affected" => 1} = studio(client, "db/query", %{"sql" => "BEGIN; INSERT INTO people VALUES (300, 'kept'); COMMIT", "allowWrite" => true})
    Db.transaction(fn -> assert Db.typed("INSERT INTO people VALUES (301, 'kept')") == 1 end)
    assert {seen.(300), seen.(301), seen.(50)} == {[%{"name" => "kept"}], [%{"name" => "kept"}], []}
    Lyn.Db.SqlitePort.close(other)
  end

  test "a statement of the app is stopped when it takes too long, a migration never: an index of a large table takes its time" do
    %{dir: dir} = app()
    slow = "INSERT INTO people WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 3000000) SELECT max(i), 'slow' FROM n"
    folder = Path.join(dir, "slow")
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "001_sql.sql"), slow <> ";\n-- down\nDELETE FROM people WHERE name = 'slow';")
    File.write!(Path.join(folder, "002_code.exs"), "%{up: fn -> Lyn.Db.statement(#{inspect(String.replace(slow, "max(i)", "max(i) + 1"))}) end, down: fn -> :ok end}")
    File.write!(Path.join(folder, "003_wrong.exs"), "%{up: fn -> raise \"wrong\" end}")
    Process.put(:lyn_db_statement_ms, 20)
    too_long = "Stopped: it ran longer than 0.02 second(s)"

    assert_raise Db.Error, too_long, fn -> Db.statement(slow) end
    assert_raise Db.Error, too_long, fn -> Db.exec_raw(slow) end
    assert_raise RuntimeError, ~r/003_wrong/, fn -> folder |> Lyn.Db.Migrator.new() |> Lyn.Db.Migrator.migrate() end
    assert Db.select("SELECT id FROM people WHERE name = 'slow' ORDER BY id") == [%{"id" => 3_000_000}, %{"id" => 3_000_001}]
    assert_raise Db.Error, too_long, fn -> Db.statement(slow) end
  end

  test "migrations in SQL run where they are asked for, and the other database stays as it is" do
    %{client: client} = app(@sql)
    on = %{"connection" => "reports"}
    default = all("default")
    assert %{"runnable" => true, "migrations" => [%{"status" => "pending"}, %{"status" => "pending"}]} = studio(client, "migrations?connection=reports")
    assert names("reports") == ["sales"]
    assert %{"applied" => ["001_a.sql", "002_b.sql"]} = studio(client, "migrations/run", on)
    assert %{"applied" => []} = studio(client, "migrations/run", on)
    assert all("default") == default
    assert %{"migrations" => [%{"status" => "pending"} | _]} = studio(client, "migrations")
    assert %{"migrations" => [%{"status" => "ran", "batch" => 1} | _]} = studio(client, "migrations?connection=reports")
    # The default one's own
    assert %{"applied" => [_, _]} = studio(client, "migrations/run", %{})
    ran = all("default")
    assert %{"rolledBack" => ["002_b.sql", "001_a.sql"]} = studio(client, "migrations/rollback", on)
    assert all("default") == ran
    assert %{"rolledBack" => []} = studio(client, "migrations/rollback", on)
    assert Enum.filter(names("reports"), &(&1 in ["a", "b"])) == []
  end

  test "one that is written in Elixir calls Lyn.Db itself: nothing runs on another connection then" do
    elixir = "%{up: fn -> Lyn.Db.statement(\"CREATE TABLE c (id INTEGER)\") end, down: fn -> Lyn.Db.statement(\"DROP TABLE c\") end}\n"
    %{client: client, app: app} = app(Map.put(@sql, "database/migrations/003_c.exs", elixir))
    before = {all("default"), all("reports")}
    assert %{"runnable" => false, "migrations" => [_, _, _]} = studio(client, "migrations?connection=reports")

    for action <- ["migrations/run", "migrations/rollback"] do
      assert {422, "This app's migrations run on the default connection only"} == refused(client, :studio, action, %{"connection" => "reports"})
    end

    assert {all("default"), all("reports")} == before
    assert %{"runnable" => true} = studio(client, "migrations")
    assert %{"applied" => [_, _, _]} = studio(client, "migrations/run", %{})
    assert all("reports") == elem(before, 1)
    refute Migrator.runnable?(Migrator.new(app.project.migrations_dir, "reports"))
    # (a folder that isn't there has nothing to run)
    assert Migrator.runnable?(Migrator.new("/nowhere", "reports"))
  end

  test "at once, each on its own: none sees the other's rows, or stays in the other's transaction" do
    %{client: client} = app(@sql)

    ask = fn n ->
      {connection, table, want} = if rem(n, 2) == 0, do: {"reports", "sales", 2}, else: {"default", "people", 1}
      assert %{"total" => ^want} = studio(client, "db/rows?table=#{table}&connection=#{connection}")
    end

    # (the default connection doesn't wait for a transaction on the other one)
    me = self()

    holds =
      Task.async(fn ->
        assert_raise RuntimeError, "undone", fn ->
          Db.transaction(
            fn ->
              Db.statement("DELETE FROM sales", [], "reports")
              send(me, :holds)
              receive do: (:go -> :ok)
              raise "undone"
            end,
            connection: "reports"
          )
        end
      end)

    assert_receive :holds, 5000
    ask.(1)
    send(holds.pid, :go)
    Task.await(holds)

    reads = for n <- 1..40, do: Task.async(fn -> ask.(n) end)
    runs = for name <- ["reports", "default", "reports", "default"], do: Task.async(fn -> studio(client, "migrations/run", %{"connection" => name}) end)
    Task.await_many(reads ++ runs, 30_000)
    for name <- ["default", "reports"], do: assert(Enum.map(Db.select("SELECT migration FROM _lyn_migrations ORDER BY id", [], name), & &1["migration"]) == ["001_a.sql", "002_b.sql"])

    # A process that dies in a transaction on it leaves neither the transaction nor the connection behind
    {pid, monitor} =
      spawn_monitor(fn ->
        Db.transaction(
          fn ->
            Db.statement("DELETE FROM sales", [], "reports")
            Process.exit(self(), :kill)
            Process.sleep(1000)
          end,
          connection: "reports"
        )
      end)

    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}, 5000
    ask.(2)
  end

  test "a database that can't be read says why, on its connection; the default one works" do
    %{client: client, dir: dir} = app()
    File.write!(Path.join(dir, "broken.sqlite"), String.duplicate("not a database ", 300))
    Db.register("sqlite:" <> Path.join(dir, "broken.sqlite"), name: "broken")
    for {status, message} <- ask(client, "broken") -- [{200, nil}], do: assert({status, message} in [{500, "file is not a database"}, {404, "Unknown table"}])
    assert {500, "file is not a database"} == refused(client, :studio, "db/tables?connection=broken")
    assert %{"tables" => [%{"rows" => 1}]} = studio(client, "db/tables")
  end
end
