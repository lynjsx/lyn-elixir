defmodule Lyn.LiveEventsTest do
  @moduledoc """
  That no page misses a change: whichever database it was written to, in or outside a transaction, while the page's first
  values were read, and after the store of the events began anew.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Lyn.{Db, Live, Queue, State}
  alias Lyn.Db.Query
  alias Lyn.Http.{App, Request}
  alias Lyn.Live.MercureTransport
  alias Lyn.Queue.Job
  alias Lyn.Runtime.ComponentRegistry
  alias Lyn.Test.{DevApp, FakeRedis}

  setup do
    DevApp.reset()
    dir = DevApp.folder()
    for name <- ["default", "second"], do: add(name, Path.join(dir, "#{name}.sqlite"))
    Live.channel("tasks", fn _ -> true end)
    Live.watch(["tasks"])
    {:ok, dir: dir}
  end

  defp add(name, file) do
    Db.connect("sqlite:#{file}", name: name)
    Db.statement("CREATE TABLE tasks (id INTEGER PRIMARY KEY, title TEXT)", [], name)
  end

  defp insert(title, connection \\ "default"), do: Db.table("tasks", connection) |> Query.insert(%{"title" => title})
  defp news(since, channel \\ "tasks"), do: Live.since([channel], since)["events"]
  defp stored(connection), do: if(Db.select("SELECT 1 FROM sqlite_master WHERE name = '_lyn_live_events'", [], connection) == [], do: 0, else: length(Db.select("SELECT id FROM _lyn_live_events", [], connection)))

  test "a page that was open goes on when the database is a new one", %{dir: dir} do
    before = for n <- 1..3, do: Live.publish("tasks", n)
    assert before == Enum.sort(before) and before == Enum.uniq(before)
    seen = Live.latest_cursor()
    assert seen == List.last(before)

    Db.reset()
    add("default", Path.join(dir, "new.sqlite"))
    Process.sleep(2)
    insert("first of the new one")
    assert [%{"id" => id}] = news(seen)
    assert id > seen
  end

  test "...also when the clock is behind the last number" do
    Live.ensure_table()
    ahead = System.system_time(:millisecond) + 60_000
    Db.statement("INSERT INTO _lyn_live_events (id, channel, event, created_at) VALUES (?, 'tasks', 'change', 1)", [ahead])
    assert Live.publish("tasks") == ahead + 1
    # (removed by age: the number isn't given twice)
    Db.statement("DELETE FROM _lyn_live_events", [])
    assert Live.publish("tasks") == ahead + 2
  end

  test "...and when Redis was emptied" do
    redis = FakeRedis.start()
    Live.use_redis(redis.url)
    seen = Live.publish("tasks", 1)
    FakeRedis.stop(redis)
    emptied = FakeRedis.start()
    on_exit(fn -> FakeRedis.stop(emptied) end)
    Live.use_redis(emptied.url)
    Process.sleep(2)
    Live.publish("tasks", 2)
    assert [%{"payload" => 2}] = news(seen)
  end

  describe "a change while a page's values are read" do
    defp page(dir, source) do
      DevApp.write(dir, %{"lyn.json" => ~s({"sources": {"ui": "Le.Ui"}}), "ui/pages/index.lynx" => source})
      app = DevApp.hot(dir)
      body = App.handle(app, Request.new(uri: "/")).body |> to_string()
      [_, since] = Regex.run(~r/(?:&quot;|")cursor(?:&quot;|"):(\d+)/, body)
      {body, String.to_integer(since)}
    end

    test "reaches the page, for a live value with a channel", %{dir: dir} do
      insert("one")

      {_, since} =
        page(dir, """
        def list() do
          rows = db("tasks") |> Query.count()
          db("tasks") |> Query.insert(%{"title" => "written by somebody else"})
          rows
        end
        def Index() do
          rows = live("tasks", list())
          <p>{rows}</p>
        end
        """)

      assert [%{"event" => "insert"}] = news(since)
    end

    test "...for one that finds its tables itself, and for a value read in a parameter", %{dir: dir} do
      insert("one")

      {_, since} =
        page(dir, """
        def list() do
          rows = db("tasks") |> Query.count()
          db("tasks") |> Query.insert(%{"title" => "written by somebody else"})
          rows
        end
        def Index() do
          first = list()
          rows = live(list())
          <p>{first}{rows}</p>
        end
        """)

      assert length(news(since)) == 2
    end

    test "a page without live values asks nothing, and one whose events can't be read is shown", %{dir: dir} do
      DevApp.write(dir, %{"lyn.json" => ~s({"sources": {"ui": "Le.Ui"}}), "ui/pages/index.lynx" => "def Index(), do: <p>Hello</p>\n"})
      redis = FakeRedis.start()
      Live.use_redis(redis.url)
      get = fn -> App.handle(DevApp.hot(dir), Request.new(uri: "/")) end
      assert to_string(get.().body) =~ "Hello"
      assert FakeRedis.commands(redis) == []

      FakeRedis.stop(redis)
      DevApp.write(dir, %{"ui/pages/index.lynx" => "def rows(), do: 41 + 1\ndef Index() do\n  n = live(\"tasks\", rows())\n  <p>{n}</p>\nend\n"})
      assert %{status: 200, body: body} = get.()
      assert to_string(body) =~ "42"
    end

    test "each page has its own number" do
      ComponentRegistry.register("Le.Ask", %{name: "Ask", render_fn: fn _, _, _ -> to_string(Live.page_cursor()) end})
      ask = fn -> ~r/\d+/ |> Regex.run(to_string(ComponentRegistry.render("Le.Ask", %{}))) |> hd() |> String.to_integer() end
      first = ask.()
      Live.publish("tasks")
      assert ask.() > first
      assert State.pget(:lyn_live_cursor) == nil
    end

    test "a table of events that can't be read is one line in the log, and number 0" do
      Db.statement("CREATE TABLE _lyn_live_events (other TEXT)")
      log = capture_log(fn -> assert Live.page_cursor() == 0 and Live.page_cursor() == 0 end)
      assert length(String.split(log, "the events can't be read")) == 2
      State.pdelete(:lyn_live_cursor)
    end
  end

  describe "writes on another connection" do
    test "reach the page, when they are committed" do
      since = Live.publish("tasks", "start")
      insert("a", "second")
      assert [%{"event" => "insert"}] = news(since)

      Db.transaction(
        fn ->
          insert("b", "second")
          assert length(news(since)) == 1
        end,
        connection: "second"
      )

      assert length(news(since)) == 2

      assert_raise RuntimeError, fn ->
        Db.transaction(fn -> insert("c", "second") && raise("no") end, connection: "second")
      end

      assert length(news(since)) == 2
      assert stored("second") == 0
    end

    test "the other way round: the events have a connection of their own" do
      Live.use_connection("second")
      assert Live.connection() == "second"
      since = Live.publish("tasks", "start")
      insert("a")
      assert_raise RuntimeError, fn -> Db.transaction(fn -> insert("b") && raise("no") end) end
      assert [%{"event" => "insert"}] = news(since)
      assert stored("default") == 0
      assert %{"driver" => "database"} = Live.overview() |> Map.put_new("driver", "database")
    end

    test "aren't lost with a transaction of the events' connection, nor seen before it ends" do
      since = Live.publish("tasks", "start")

      # The write on the other one is there for all to read, whatever becomes of this
      assert_raise RuntimeError, fn ->
        Db.transaction(fn ->
          insert("a", "second")
          raise "undone"
        end)
      end

      assert [%{"event" => "insert"}] = news(since)

      Db.transaction(fn ->
        insert("b", "second")
        assert length(news(since)) == 1
      end)

      assert length(news(since)) == 2

      # Neither with one that ends by a throw, nor twice
      catch_throw(Db.transaction(fn -> insert("c", "second") && throw(:out) end))
      Db.transaction(fn -> :ok end)
      assert length(news(since)) == 3
    end

    test "a write in the events' own transaction goes with it" do
      since = Live.publish("tasks", "start")
      assert_raise RuntimeError, fn -> Db.transaction(fn -> insert("a") && raise("no") end) end
      assert news(since) == []
      Db.transaction(fn -> insert("a") end)
      assert length(news(since)) == 1
    end

    test "a transaction that the app began by hand holds the event too" do
      since = Live.publish("tasks", "start")
      Db.statement("BEGIN")
      insert("a")
      Db.statement("COMMIT")
      assert length(news(since)) == 1
      Db.statement("BEGIN")
      insert("b")
      Db.statement("ROLLBACK")
      assert length(news(since)) == 1
    end

    test "the progress of jobs that are kept in another database" do
      Queue.use_connection("second")
      Queue.register("paint", fn _, job -> Job.progress(job, 40, "half") end)
      id = Queue.dispatch("paint")
      assert Queue.work_next() == :processed
      assert [%{"payload" => %{"progress" => 40}}, %{"payload" => %{"status" => "completed"}}] = news(0, "job:#{id}")
      assert stored("second") == 0
    end
  end

  describe "a write is never failed by its event" do
    test "one that can't be stored is logged" do
      Db.statement("CREATE TABLE _lyn_live_events (other TEXT)")
      log = capture_log(fn -> insert("a") end)
      assert log =~ "publishing to 'tasks' failed; the write itself went through"
      assert Db.table("tasks") |> Query.count() == 1

      redis = FakeRedis.start()
      Live.use_redis(redis.url)
      FakeRedis.stop(redis)
      log = capture_log(fn -> Db.transaction(fn -> insert("b") end) end)
      assert log =~ "Can't connect to Redis"
      assert Db.table("tasks") |> Query.count() == 2
    end

    test "nor by the removal of old ones" do
      Live.ensure_table()
      Db.statement("CREATE TRIGGER keep BEFORE DELETE ON _lyn_live_events BEGIN SELECT RAISE(ABORT, 'kept for the auditor'); END")
      Db.statement("INSERT INTO _lyn_live_events (channel, event, created_at) VALUES ('tasks', 'change', 1)")
      log = capture_log(fn -> assert is_integer(Live.publish("tasks")) end)
      assert log =~ "kept for the auditor"
      assert length(news(0)) == 2
    end
  end

  describe "Mercure" do
    @hub "https://hub.example/.well-known/mercure"

    setup do
      me = self()

      sender = fn _ ->
        send(me, {:asked, self()})
        receive do: ({:answer, answer} -> answer)
      end

      Live.use_mercure(@hub, "a-publisher-key-of-32-characters!", http_sender: sender)
      {:ok, publish: fn n -> Task.async(fn -> Live.publish("tasks", n) end) end}
    end

    defp hub_asks do
      assert_receive {:asked, pid}, 2000
      pid
    end

    test "nobody passes over an event that the hub hasn't got yet", %{publish: publish} do
      ok = {:ok, %{status: 200, headers: [], body: "id"}}
      start = System.system_time(:millisecond)
      first = publish.(1)
      one = hub_asks()
      second = publish.(2)
      two = hub_asks()
      send(two, {:answer, ok})
      later = Task.await(second)
      # The second is there, the first may still come
      assert %{"cursor" => 0, "events" => []} = Live.since(["tasks"], 0)
      assert Live.latest_cursor() == 0
      send(one, {:answer, ok})
      earlier = Task.await(first)
      assert start <= earlier and earlier < later
      assert [%{"payload" => 1}, %{"payload" => 2}] = news(0)
      assert Live.latest_cursor() == later
    end

    test "one that the hub refuses is given up", %{publish: publish} do
      Process.flag(:trap_exit, true)

      for answer <- [{:ok, %{status: 500, headers: [], body: ""}}, {:error, :timeout}] do
        task = publish.(1)
        send(hub_asks(), {:answer, answer})
        assert {%RuntimeError{message: "Mercure publish " <> _}, _} = catch_exit(Task.await(task)) |> elem(0)
      end

      task = publish.(2)
      send(hub_asks(), {:answer, {:ok, %{status: 200, headers: [], body: "id"}}})
      Task.await(task)
      assert [%{"payload" => 2}] = news(0)
    end

    test "one whose process died is waited for a minute, not for good", %{publish: publish} do
      long_ago = System.system_time(:millisecond) - 61_000
      State.put_global(:mercure_ring, @hub, [%{"id" => long_ago, "since" => long_ago}])
      task = publish.(3)
      send(hub_asks(), {:answer, {:ok, %{status: 200, headers: [], body: "id"}}})
      Task.await(task)
      assert [%{"payload" => 3}] = MercureTransport.newest(State.get_global(:live, :transport))
    end
  end
end
