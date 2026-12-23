defmodule Lyn.DbTransactionsTest do
  @moduledoc "A transaction has the connection for itself, and always ends."
  use ExUnit.Case, async: false

  alias Lyn.{Db, State}
  alias Lyn.Db.{Query, Schema, Table}

  setup do
    State.reset_request_state()
    path = Path.join(System.tmp_dir!(), "lyn_tx_#{System.unique_integer([:positive])}.sqlite")
    Db.connect("sqlite:" <> path, wal: true)
    Schema.create("t", fn t -> t |> Table.id() |> Table.string("v") end)

    on_exit(fn ->
      State.reset_request_state()
      Db.reset()
      for suffix <- ["", "-wal", "-shm"], do: File.rm(path <> suffix)
    end)

    :ok
  end

  defp add(v), do: Db.table("t") |> Query.insert(%{"v" => v})
  defp values, do: Db.table("t") |> Query.order_by("id") |> Query.pluck("v")

  # Runs fun in a process of its own inside a transaction, and tells when it is in
  defp holding(fun) do
    me = self()

    {pid, _ref} =
      spawn_monitor(fn ->
        Db.transaction(fn ->
          add("held")
          send(me, :inside)
          fun.()
        end)
      end)

    assert_receive :inside, 2000
    pid
  end

  test "what others write isn't part of it, and isn't undone with it" do
    holding(fn -> Process.sleep(150); raise "undo" end)
    assert add("from another request") == 1
    assert values() == ["from another request"]
    assert_receive {:DOWN, _, _, _, _}
  end

  test "others don't see what isn't committed" do
    holding(fn -> Process.sleep(150); raise "undo" end)
    assert Db.table("t") |> Query.count() == 0
  end

  test "transactions that start at the same time run one after the other" do
    Db.statement("CREATE TABLE stock (n INTEGER)")
    Db.statement("INSERT INTO stock VALUES (0)")

    1..20
    |> Enum.map(fn _ ->
      Task.async(fn ->
        Db.transaction(fn ->
          n = Db.select_one("SELECT n FROM stock")["n"]
          Process.sleep(2)
          Db.statement("UPDATE stock SET n = ?", [n + 1])
        end)
      end)
    end)
    |> Task.await_many(20_000)

    assert Db.select_one("SELECT n FROM stock")["n"] == 20
  end

  test "a throw undoes it and goes on to the caller" do
    assert catch_throw(Db.transaction(fn -> add("a"); throw(:ball) end)) == :ball
    assert Db.transaction_level() == 0
    assert values() == []
    assert Db.transaction(fn -> add("b"); :done end) == :done
    assert values() == ["b"]
  end

  test "an exit undoes it and goes on to the caller" do
    assert catch_exit(Db.transaction(fn -> add("a"); exit(:gone) end)) == :gone
    assert Db.transaction_level() == 0
    assert values() == []
  end

  test "a throw out of an inner one leaves the outer one usable" do
    Db.transaction(fn ->
      add("outer")
      catch_throw(Db.transaction(fn -> add("inner"); throw(:x) end))
      add("outer again")
    end)

    assert values() == ["outer", "outer again"]
  end

  test "the death of its process undoes it" do
    pid = holding(fn -> Process.sleep(:infinity) end)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, _, _, _, :killed}, 2000
    assert add("after") == 1
    assert values() == ["after"]
  end

  test "a task works inside the transaction of the process that started it" do
    Db.transaction(fn ->
      add("parent")
      assert Task.await(Task.async(fn -> values() end), 2000) == ["parent"]
      Task.await(Task.async(fn -> add("task") end), 2000)
    end)

    assert values() == ["parent", "task"]
  end

  test "after_commit runs once the connection is free again" do
    Db.transaction(fn ->
      add("a")
      Db.after_commit(fn -> assert Task.await(Task.async(fn -> add("b") end), 2000) == 1 end)
    end)

    assert values() == ["a", "b"]
  end

  describe "when the program that has the database is gone" do
    # (out of memory, or stopped by somebody)
    defp program do
      %{port: port} = :sys.get_state(State.get_global(:db, {:conn, "default"}).pid)
      {:os_pid, id} = Port.info(port, :os_pid)
      id
    end

    defp kill, do: System.cmd("kill", ["-9", to_string(program())])
    defp why(fun), do: (try do fun.() rescue e in Db.Error -> Exception.message(e) end)

    test "the next statement gets another one, or fails and the one after it does" do
      add("before")
      id = program()
      kill()
      results = for n <- 1..3, do: why(fn -> add("#{n}") end)
      assert List.last(results) == 1, inspect(results)
      assert Enum.all?(results, &(&1 == 1 or &1 =~ ~r/closed|exited/)), inspect(results)
      assert program() != id
      assert "before" in values()
    end

    test "a statement that runs says so, without its values" do
      long = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n) SELECT COUNT(*) FROM n WHERE i = ?"
      running = Task.async(fn -> why(fn -> Db.select(long, ["S3cret"]) end) end)
      Process.sleep(100)
      reading = Task.async(fn -> why(fn -> Db.read("SELECT 1") end) end)
      # (while the server waits for the answer it says nothing about itself)
      {:links, links} = Process.info(State.get_global(:db, {:conn, "default"}).pid, :links)
      port = Enum.find(links, &is_port/1)
      Process.sleep(100)
      {:os_pid, id} = Port.info(port, :os_pid)
      System.cmd("kill", ["-9", to_string(id)])
      for answer <- Task.await_many([running, reading], 5000), do: assert(is_binary(answer) and answer =~ ~r/closed|exited/ and not (answer =~ "S3cret"), inspect(answer))
      assert add("after") == 1
    end

    test "the rest of a transaction isn't written without its beginning" do
      add("before")

      message =
        why(fn ->
          Db.transaction(fn ->
            add("first half")
            kill()
            for _ <- 1..3, do: why(fn -> add("second half") end)
            # (somebody else has opened the database again meanwhile)
            spawn_monitor(fn -> add("another's") end)
            assert_receive {:DOWN, _, _, _, :normal}, 5000
            add("second half")
          end)
        end)

      assert message == "The connection to the database was closed in the middle of a transaction"
      refute Db.in_transaction?()
      assert values() == ["before", "another's"]
      assert Db.transaction(fn -> add("next") end) == 1
    end

    test "those who wait for a transaction are told, and nothing waits for ever" do
      pid = holding(fn -> receive do: (:go -> add("more")) end)
      waiting = for n <- 1..3, do: Task.async(fn -> why(fn -> add("#{n}") end) end)
      Process.sleep(100)
      kill()
      send(pid, :go)
      assert_receive {:DOWN, _, _, ^pid, _}, 5000
      for answer <- Task.await_many(waiting, 5000), do: assert(answer == 1 or answer =~ ~r/closed|exited/, inspect(answer))
      assert add("after") == 1
      refute "held" in values()
      refute Db.in_transaction?()
    end
  end
end
