defmodule Lyn.JobsAndConnectionsTest do
  @moduledoc "Jobs that are looked at, cleared and owned, transactions that are tried again, and columns for each kind of database."
  use ExUnit.Case, async: false

  alias Lyn.{Db, Queue}
  alias Lyn.Db.{ColumnDef, Query}
  alias Lyn.Test.DevApp

  setup do
    DevApp.reset()
    dir = Path.join(System.tmp_dir!(), "lyn_jobs_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      DevApp.reset()
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  describe "jobs" do
    test "one can be looked at before, while and after it runs, by the one it belongs to" do
      assert Queue.progress(1) == nil
      assert Queue.owner_of(1) == nil
      assert Queue.clear() == 0
      Db.connect("sqlite::memory:")
      assert Queue.progress(1) == nil

      plain = Queue.dispatch("mail", %{"a" => 1})
      mine = Queue.dispatch("mail", %{}, owner: 7)
      assert %{"status" => "pending", "progress" => 0, "name" => "mail"} = Queue.progress(plain)
      assert %{"status" => "pending"} = Queue.progress(mine)
      assert Queue.owner_of(mine) == "7"
      assert Queue.owner_of(plain) == nil
      assert Queue.owner_of(999) == nil

      guard = Queue.job_guard()
      assert guard.(%{"id" => 7}, to_string(mine))
      refute guard.(%{"id" => 8}, to_string(mine))
      refute guard.(%{"id" => 7}, to_string(plain))
      refute guard.(%{}, to_string(mine))
      refute guard.(nil, to_string(mine))
      for id <- ["0", "1x", "-1", mine, ""], do: refute(guard.(%{"id" => 7}, id))

      assert %Queue.Job{name: "mail"} = Queue.reserve()
      assert %{"status" => "running"} = Queue.progress(plain)
    end

    test "clearing a queue leaves the others, and frees the names of its jobs" do
      Db.connect("sqlite::memory:")
      first = Queue.dispatch("a", %{}, queue: "one", unique_key: "k")
      assert Queue.dispatch("a", %{}, queue: "one", unique_key: "k") == first
      Queue.dispatch("b", %{}, queue: "two")
      assert Queue.clear("one") == 1
      again = Queue.dispatch("a", %{}, queue: "one", unique_key: "k")
      assert %{"status" => "pending"} = Queue.progress(again)
      # A job that was removed another way doesn't keep its name either
      Db.table("_lyn_jobs") |> Query.where("id", again) |> Query.delete()
      newest = Queue.dispatch("a", %{}, queue: "one", unique_key: "k")
      assert %{"name" => "a"} = Queue.progress(newest)
      assert Queue.clear() == 2
    end

    test "a worker takes the queues in their order, and waits when there is nothing" do
      Db.connect("sqlite::memory:")
      me = self()
      Queue.register("note", fn payload, job -> send(me, {job.queue, payload["n"]}) end)
      Queue.dispatch("note", %{"n" => 1}, queue: "low")
      Queue.dispatch("note", %{"n" => 2}, queue: "high")
      assert Queue.work("high, low", stop_when_empty: true) == 2
      assert {:messages, [{"high", 2}, {"low", 1}]} = Process.info(self(), :messages)

      Queue.dispatch("note", %{"n" => 3}, delay: 1)
      assert Queue.work(["default"], max_jobs: 1, sleep_ms: 50) == 1
      assert_received {"default", 3}

      nobody = Queue.dispatch("unknown", %{}, max_attempts: 1)
      assert Queue.work_next() == :failed
      assert Queue.progress(nobody) == nil
      assert [%{"error" => error}] = Db.table("_lyn_failed_jobs") |> Query.get() |> Enum.map(&%{"error" => &1["error"] || &1["message"] || inspect(&1)})
      assert error =~ "No queue handler registered for job 'unknown'"
      assert Queue.flush_failed() == 1
      assert_raise ArgumentError, ~r/exceeds maximum size/, fn -> Queue.dispatch("note", %{"x" => String.duplicate("x", 5_000_000)}) end
    end
  end

  describe "transactions" do
    test "one that finds the database busy is tried again, as often as asked" do
      Db.connect("sqlite::memory:")
      Db.statement("CREATE TABLE t (n INTEGER)")

      busy = fn times ->
        fn ->
          tries = Process.get(:tries, 0) + 1
          Process.put(:tries, tries)
          Db.table("t") |> Query.insert(%{"n" => tries})
          if tries <= times, do: raise(Db.Error, message: "database is locked", code: 5)
          tries
        end
      end

      assert Db.transaction(busy.(2)) == 3
      assert Db.table("t") |> Query.get() == [%{"n" => 3}]
      Process.delete(:tries)
      assert_raise Db.Error, ~r/locked/, fn -> Db.transaction(busy.(9), attempts: 2) end
      assert Process.get(:tries) == 2
      assert Db.table("t") |> Query.count() == 1
    end

    test "what was asked for after the commit runs in order, also when one of it fails" do
      Db.connect("sqlite::memory:")
      me = self()

      assert_raise RuntimeError, "first", fn ->
        Db.transaction(fn ->
          Db.after_commit(fn -> send(me, 1) end)

          Db.transaction(fn ->
            Db.after_commit(fn -> raise "first" end)
            Db.after_commit(fn -> send(me, 2) end)
          end)

          Db.after_commit(fn -> raise "second" end)
          send(me, 0)
        end)
      end

      assert {:messages, [0, 1, 2]} = Process.info(self(), :messages)
    end
  end

  describe "values and names" do
    test "only what a column can hold is bound, and only names are names" do
      Db.connect("sqlite::memory:")
      assert Db.select("SELECT ? AS a, ? AS b, ? AS c, ? AS d, ? AS e", [true, false, :x, nil, 1.5]) == [%{"a" => 1, "b" => 0, "c" => "x", "d" => nil, "e" => 1.5}]

      for {value, message} <- [{[1], ~r/cannot be a list or map/}, {%{}, ~r/cannot be a list or map/}, {self(), ~r/Unsupported SQL binding/}, {"a\0b", ~r/NUL/}, {Integer.pow(2, 63), ~r/too large/}] do
        assert_raise ArgumentError, message, fn -> Db.select("SELECT ?", [value]) end
      end

      assert Db.quote_identifier!("a.b") == ~s("a"."b")
      assert Db.quote_identifier!("a.*") == ~s("a".*)
      for name <- ["a.b.c", "a b", "a\"", "", "1a", "a\n", "*.a"], do: assert_raise(ArgumentError, fn -> Db.quote_identifier!(name) end)
    end

    test "a connection that isn't there is named", %{dir: dir} do
      assert_raise RuntimeError, "No database connection registered for 'reports'", fn -> Db.select("SELECT 1", [], "reports") end
      assert Db.dsn("reports") == nil
      Db.register("mysql://u:p@db.example/x", name: "reports")
      assert {Db.driver("reports"), Db.is_connected?("reports")} == {"mysql", false}
      assert_raise RuntimeError, ~r/requires an external adapter/, fn -> Db.select("SELECT 1", [], "reports") end

      Db.connect("sqlite:#{Path.join(dir, "a.db")}")
      assert Db.is_connected?()
      assert Db.dsn() =~ "a.db"
      Db.enable_wal()
      assert [%{"journal_mode" => "wal"}] = Db.select("PRAGMA journal_mode")
      assert Db.enable_wal("nobody") == :ok
    end

    test "a column is written for each kind of database" do
      for driver <- ~w(mysql pgsql sqlsrv), do: Db.register("#{driver}://u@h/d", name: driver)
      column = fn type, change -> change.(%ColumnDef{name: "c", type: type}) end
      same = & &1

      for {type, change, mysql, pgsql, sqlsrv, sqlite} <- [
            {:id, same, "BIGINT UNSIGNED AUTO_INCREMENT PRIMARY KEY", "BIGSERIAL PRIMARY KEY", "BIGINT IDENTITY(1,1) PRIMARY KEY", "INTEGER PRIMARY KEY AUTOINCREMENT"},
            {:string, &ColumnDef.default(&1, "it's"), "VARCHAR(255) NOT NULL DEFAULT 'it''s'", "VARCHAR(255) NOT NULL DEFAULT 'it''s'", "NVARCHAR(255) NOT NULL DEFAULT 'it''s'", "TEXT NOT NULL DEFAULT 'it''s'"},
            {:text, &ColumnDef.nullable/1, "TEXT", "TEXT", "TEXT", "TEXT"},
            {:integer, &ColumnDef.unique/1, "INTEGER NOT NULL UNIQUE", "INTEGER NOT NULL UNIQUE", "INTEGER NOT NULL UNIQUE", "INTEGER NOT NULL UNIQUE"},
            {:float, &ColumnDef.default(&1, 1.5), "REAL NOT NULL DEFAULT 1.5", "DOUBLE PRECISION NOT NULL DEFAULT 1.5", "FLOAT NOT NULL DEFAULT 1.5", "REAL NOT NULL DEFAULT 1.5"},
            {:boolean, &ColumnDef.default(&1, true), "INTEGER NOT NULL DEFAULT 1", "BOOLEAN NOT NULL DEFAULT TRUE", "BIT NOT NULL DEFAULT 1", "INTEGER NOT NULL DEFAULT 1"},
            {:boolean, &ColumnDef.default(&1, false), "INTEGER NOT NULL DEFAULT 0", "BOOLEAN NOT NULL DEFAULT FALSE", "BIT NOT NULL DEFAULT 0", "INTEGER NOT NULL DEFAULT 0"},
            {:timestamp, &ColumnDef.default_current/1, "TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP", "TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP", "DATETIME2 NOT NULL DEFAULT CURRENT_TIMESTAMP", "TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP"},
            {:json, &(&1 |> ColumnDef.nullable() |> ColumnDef.default(nil)), "JSON DEFAULT NULL", "JSONB DEFAULT NULL", "NVARCHAR(MAX) DEFAULT NULL", "TEXT DEFAULT NULL"}
          ] do
        c = column.(type, change)
        assert {type, ColumnDef.to_sql(c, "mysql", "mysql")} == {type, "`c` " <> mysql}
        assert {type, ColumnDef.to_sql(c, "pgsql", "pgsql")} == {type, ~s("c" ) <> pgsql}
        assert {type, ColumnDef.to_sql(c, "sqlsrv", "sqlsrv")} == {type, "[c] " <> sqlsrv}
        assert {type, ColumnDef.to_sql(c, "sqlite", "default")} == {type, ~s("c" ) <> sqlite}
      end

      assert ColumnDef.to_sql(%ColumnDef{name: "c", type: :integer}, "mysql", "mysql", true) == "`c` BIGINT UNSIGNED NOT NULL"
    end
  end
end
