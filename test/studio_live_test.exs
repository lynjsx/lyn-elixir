defmodule Lyn.StudioLiveTest do
  @moduledoc """
  Studio's Activity tab over HTTP: events of every transport and those sent by hand, who may ask, and what each action says
  while the database or Redis is down.
  """
  use ExUnit.Case, async: false

  import Lyn.Test.FullApp

  alias Lyn.{Cache, Db, Live, Queue}
  alias Lyn.Dev.{Activity, Redact}
  alias Lyn.Http.Request
  alias Lyn.Live.Push
  alias Lyn.Test.FakeRedis
  alias Lyn.Testing.{AppTester, TestResponse}

  setup do
    {dir, app, client} = make(%{"lyn.json" => ~s({"database": "app.sqlite", "sources": {"ui": "StudioLive.Ui"}}), "ui/pages/index.lynx" => "def Index(), do: <p>Hi</p>\n"})
    {:ok, dir: dir, app: app, client: client}
  end

  defp send_event(client, channel, payload), do: studio(client, "live/send", %{"channel" => channel, "payload" => payload})
  defp newest(client), do: hd(studio(client, "live")["events"])
  defp schema, do: Db.select("SELECT type, name, sql FROM sqlite_master ORDER BY name")

  describe "an event sent by hand" do
    test "comes back exactly, as a page that follows its channel gets it", %{client: client} do
      Live.channel("orders:*", fn _ -> true end)
      assert %{"registered" => true} = send_event(client, "orders:7", ~s({"n": 9007199254740993}))
      assert %{"channel" => "orders:7", "payload" => ~s({"n":9007199254740993}), "event" => "change", "createdAt" => at} = newest(client)
      assert abs(at - System.system_time(:second)) < 30

      for payload <- [~s("</script><!--"), ~S("a\u0000b"), ~s("🎉"), "[]", "0", "false", "null", ~s( {"a": [1.5, {}]} ), ~s([1e400])] do
        case refused(client, :studio, "live/send", %{"channel" => "orders:7", "payload" => payload}) do
          {200, nil} -> assert JSON.decode!(payload) == JSON.decode!(newest(client)["payload"])
          {422, "\"payload\" isn't valid JSON"} -> assert payload == "[1e400]"
        end
      end

      # Nothing at all is null, and blanks around a name aren't of it
      send_event(client, " orders:8 ", " ")
      assert %{"channel" => "orders:8", "payload" => "null"} = newest(client)
      studio(client, "live/send", %{"channel" => "orders:9"})
      assert %{"channel" => "orders:9", "payload" => "null"} = newest(client)

      # A channel that no page may follow: sent, and said
      assert %{"registered" => false} = send_event(client, "nowhere", "1")
      assert %{"channel" => "nowhere"} = newest(client)
    end

    test "is shown in part when it is long, and refused when it is longer than 64 KiB", %{client: client} do
      send_event(client, "long", JSON.encode!(String.duplicate("é", 4608)))
      %{"payload" => cut} = newest(client)
      assert byte_size(cut) <= 8192 + 3 and String.valid?(cut) and String.ends_with?(cut, "é…")
      text = fn bytes -> "\"" <> String.duplicate("x", bytes - 2) <> "\"" end
      send_event(client, "long", text.(65_536))
      assert {422, "\"payload\" is longer than 64 KiB"} = refused(client, :studio, "live/send", %{"channel" => "long", "payload" => text.(65_537)})
      assert length(studio(client, "live")["events"]) == 2
    end

    test "that can't be one is refused, and nothing is sent", %{client: client} do
      Live.channel("orders:{id}", fn _ -> true end)
      send_event(client, "first", "1")
      deep = String.duplicate("[", 65) <> String.duplicate("]", 65)

      for payload <- ["{", "{'a': 1}", "undefined", "1 2", "NaN", deep, <<34, 255, 34>>] do
        body = if String.valid?(payload), do: %{"channel" => "orders:7", "payload" => payload}, else: ~s({"channel": "orders:7", "payload": "\\"\\ud800\\""})
        assert {status, "" <> _} = refused(client, :studio, "live/send", body)
        assert {payload, true} == {payload, status in [400, 422]}
      end

      for name <- ["orders:{id}", "orders:*"], do: assert({422, "\"#{name}\" stands for many channels: write the name of one"} == refused(client, :studio, "live/send", %{"channel" => name, "payload" => "1"}))
      for body <- [%{}, %{"channel" => " "}, %{"channel" => nil}], do: assert({400, "A channel is required"} == refused(client, :studio, "live/send", body))
      for body <- [%{"channel" => ["a"]}, %{"channel" => "a", "payload" => %{"a" => 1}}, %{"channel" => "a", "payload" => 1}, %{"channel" => "a\0b", "payload" => "1"}], do: assert({422, _} = refused(client, :studio, "live/send", body))
      assert [%{"channel" => "first"}] = studio(client, "live")["events"]
    end
  end

  test "of 60 events the newest 50, and the channels: the app's own first, then those with events or a page that follows", %{client: client} do
    assert %{"events" => [], "channels" => [], "error" => nil} = studio(client, "live")
    Live.channel("orders:{id}", fn _ -> true end)
    Live.channel("orders:{id}", fn _ -> false end)
    for n <- 1..60, do: Live.publish("orders:#{rem(n, 3)}", n)
    live = studio(client, "live")
    assert Enum.map(live["events"], & &1["payload"]) == Enum.map(60..11//-1, &to_string/1)
    assert Enum.map(live["channels"], & &1["name"]) == ["orders:{id}", "orders:0", "orders:2", "orders:1"]

    # Answers that are kept open
    me = self()

    follower =
      spawn_link(fn ->
        send(me, :follows)
        Push.stream(fn _ -> :ok end, Request.new(path: "/_lyn/live"), ["orders:1", "quiet"], 0)
      end)

    assert_receive :follows
    counts = fn -> Map.new(studio(client, "live")["channels"], &{&1["name"], &1["subscribers"]}) end
    wait = fn wait, n -> if n > 0 and counts.()["quiet"] != 1, do: Process.sleep(20) && wait.(wait, n - 1), else: counts.() end
    assert %{"orders:{id}" => 1, "orders:1" => 1, "orders:2" => 0, "quiet" => 1} = wait.(wait, 100)
    Process.unlink(follower)
    Process.exit(follower, :kill)

    # At most 200 channels
    for n <- 1..250, do: Live.publish("many:#{n}", n)
    assert length(studio(client, "live")["channels"]) == 200
  end

  describe "Redis" do
    test "events of all channels, and none of the password when it is down", %{client: client} do
      redis = FakeRedis.start(password: "S3cr/et@1")
      Live.use_redis(redis.url)
      assert %{"transport" => "redis", "scope" => "shared", "events" => [], "error" => nil} = studio(client, "live")
      send_event(client, "orders:7", ~s({"b":1,"a":[]}))
      Live.publish("news", "é", "posted")
      assert %{"events" => [%{"channel" => "news", "event" => "posted", "payload" => ~s("é")}, %{"channel" => "orders:7", "payload" => payload}], "channels" => channels} = studio(client, "live")
      assert JSON.decode!(payload) == %{"a" => [], "b" => 1}
      assert Enum.map(channels, & &1["name"]) == ["news", "orders:7"]

      FakeRedis.stop(redis)
      for url <- [redis.url, "redis://app:S3cr/et@1@127.0.0.1:#{redis.port}/0"] do
        Live.use_redis(url, timeout: 500)
        assert %{"events" => nil, "error" => "" <> error, "channels" => []} = studio(client, "live")
        assert {status, "" <> why} = refused(client, :studio, "live/send", %{"channel" => "orders:7", "payload" => "1"})
        assert status == 500
        for text <- [error, why], do: refute(text =~ ~r/S3cr|et@1|et%401/)
      end
    end

    test "more channels than can be listed", %{client: client} do
      redis = FakeRedis.start()
      Live.use_redis(redis.url)
      for n <- 1..1001, do: Lyn.Redis.command(redis.url, ["SET", "lyn:live:ch:c#{n}", "x"])
      assert %{"events" => nil, "error" => "More than 1000 channels: too many to list"} = studio(client, "live")
    end

    test "queue and cache messages say no password either", %{client: client} do
      Cache.use_redis("redis://app:S3cr/et@1@127.0.0.1:1/0")
      assert %{"error" => "" <> error, "entries" => []} = studio(client, "cache")
      refute error =~ ~r/S3cr|et@1/

      for {action, body} <- [{"cache/forget", %{"key" => "x"}}, {"cache/flush", %{}}] do
        assert {_, why} = refused(client, :studio, action, body)
        refute to_string(why) =~ ~r/S3cr|et@1/
      end

      Queue.register("down", fn _, _ -> raise "can't reach redis://app:S3cr/et@1@cache.example:6379" end)
      Queue.dispatch("down", %{}, max_attempts: 1)
      Queue.dispatch("down", %{}, max_attempts: 5)
      studio(client, "queue/work", %{})
      queue = studio(client, "queue")
      assert %{"failed" => [%{"error_message" => message, "trace" => "" <> _}], "jobs" => [%{"lastError" => last}]} = queue
      assert message == "can't reach redis://#{Redact.mask()}@cache.example:6379" and last =~ Redact.mask()
      refute JSON.encode!(queue) =~ ~r/S3cr|et@1/
    end
  end

  test "Mercure: what this process sent itself", %{client: client} do
    Live.use_mercure("http://127.0.0.1:1/.well-known/mercure", "a-publisher-key-of-32-characters!")
    assert %{"transport" => "mercure", "scope" => "process", "events" => [], "error" => nil} = studio(client, "live")
    assert {status, why} = refused(client, :studio, "live/send", %{"channel" => "a", "payload" => "1"})
    assert status in [200, 500]
    refute to_string(why) =~ "a-publisher-key"
  end

  test "features that this port hasn't are as actions that nobody knows", %{client: client} do
    for action <- ["workflows", "workflows/run?id=1", "traces", "traces/trace?id=1"], do: assert({404, "Unknown studio endpoint"} == refused(client, :studio, action))
    assert {404, "Unknown studio endpoint"} == refused(client, :studio, "traces/clear", %{})
    features = studio(client, "overview")["features"]
    for feature <- ~w(activity.live activity.schedules activity.mail db.connections diagnostics.files), do: assert(feature in features)
    for feature <- ~w(activity.workflows activity.traces), do: refute(feature in features)
  end

  test "each new action with each guard", %{client: client, app: app} do
    reads = ["live", "schedules", "mail", "mail/message?id=1", "db/connections"]
    writes = ["live/send", "schedules/run", "mail/clear"]

    bad = [
      %{"sec-fetch-site" => "cross-site"},
      %{"origin" => "http://other.example"},
      %{"host" => "other.example"},
      %{"x-forwarded-for" => "203.0.113.9"},
      %{"forwarded" => "for=203.0.113.9"},
      %{"forwarded" => "host=other.example"}
    ]

    for headers <- bad do
      for action <- reads, do: assert({action, headers, 403} == {action, headers, client |> refused(:studio, action, nil, headers) |> elem(0)})
      for action <- writes, do: assert({action, headers, 403} == {action, headers, client |> refused(:studio, action, %{}, headers) |> elem(0)})
    end

    for action <- writes do
      assert {405, "Method Not Allowed"} = refused(client, :studio, action)
      assert {403, "Missing X-Lyn-Studio header"} = refused(client, :studio, action, %{}, %{"x-lyn-studio" => ""})
    end

    for action <- ["live", "mail", "mail/message?id=1"], do: assert({403, "Missing X-Lyn-Studio header"} = refused(client, :studio, action, nil, %{"x-lyn-studio" => ""}))
    # The app's own guard has the last word
    guarded = AppTester.new(Lyn.Http.App.studio(app, guard: fn _ -> false end))
    for action <- reads, do: assert({403, "Forbidden"} == refused(guarded, :studio, action))
  end

  describe "while the database is down" do
    setup %{dir: dir, client: client} do
      studio(client, "overview")
      Db.disconnect("default")
      file = Path.join(dir, "app.sqlite")
      for end_ <- ["", "-wal", "-shm"], do: File.rm(file <> end_)
      File.write!(file, String.duplicate("not a database ", 300))
      {:ok, database: file}
    end

    test "what doesn't need it answers, and the rest says why; and it works again when it is back", %{client: client, database: file} do
      assert %{"dbConnected" => false, "dbDriver" => "sqlite", "tablesCount" => 0} = studio(client, "overview")
      assert %{"events" => nil, "error" => "" <> _} = studio(client, "live")
      for action <- ~w(routes graph services middlewares cache schedules mail profiler diagnostics ui/catalog db/connections), do: assert(%{} = studio(client, action))
      for action <- ["db/tables", "db/rows?table=x", "migrations", "queue", "impersonation"], do: assert({action, {500, "file is not a database"}} == {action, refused(client, :studio, action)})

      for {action, body} <- [{"db/query", %{"sql" => "SELECT 1 FROM x"}}, {"migrations/run", %{}}, {"migrations/rollback", %{}}, {"queue/work", %{}}, {"queue/retry", %{"all" => true}}, {"queue/forget", %{"all" => true}}, {"live/send", %{"channel" => "a", "payload" => "1"}}] do
        assert {action, {500, "file is not a database"}} == {action, refused(client, :studio, action, body)}
      end

      # Whether somebody must sign in is in the database too: without an answer nobody comes in
      for action <- ["schema", "docs", "rbac"] do
        response = call(client, "/_lyn/admin/api/" <> action, admin_headers(), nil)
        assert {503, %{"ok" => false, "error" => "The database can't be reached" <> _ = why}} = {TestResponse.status(response), TestResponse.json(response)}
        refute why =~ "not a database"
        assert TestResponse.header(response, "cache-control") == "no-store"
      end

      assert {503, "The database can't be reached" <> _} = refused(client, :admin, "rbac/roles", %{"name" => "x"})

      Db.disconnect("default")
      File.rm!(file)
      File.touch!(file)
      assert %{"dbConnected" => true} = studio(client, "overview")
      assert %{"connected" => true, "tables" => []} = studio(client, "db/tables")
    end
  end

  test "a write that the database refuses is an error with its reason, and nothing of it stays", %{client: client} do
    studio(client, "overview")
    Queue.register("fails", fn _, _ -> raise "no paper" end)
    Queue.dispatch("fails", %{}, max_attempts: 1)
    Queue.work("default", max_jobs: 1, stop_when_empty: true)
    role = Lyn.Permissions.create_role("Writers", permissions: ["a"])
    group = Lyn.Permissions.create_user_group("Desk", role_ids: [role["id"]], member_ids: [1])
    for table <- ["_lyn_jobs", "lyn_role_permissions", "lyn_user_group_members"], do: Db.exec_raw("CREATE TRIGGER no_#{table} BEFORE INSERT ON #{table} BEGIN SELECT RAISE(ABORT, 'the disk is full: app:S3cr/et@1@host'); END")
    before = {Queue.failed(), Lyn.Permissions.list_roles(), Lyn.Permissions.list_user_groups()}
    why = {500, "the disk is full: #{Redact.mask()}@host"}
    assert why == refused(client, :studio, "queue/retry", %{"id" => hd(Queue.failed())["id"]})
    assert why == refused(client, :studio, "queue/retry", %{"all" => true})
    assert why == refused(client, :admin, "rbac/roles", %{"name" => "New", "permissions" => ["a"]})
    assert why == refused(client, :admin, "rbac/roles", %{"id" => role["id"], "name" => "Changed", "permissions" => ["b"]})
    assert why == refused(client, :admin, "rbac/groups", %{"id" => group["id"], "name" => "Changed", "memberIds" => ["2"]})
    assert {Queue.failed(), Lyn.Permissions.list_roles(), Lyn.Permissions.list_user_groups()} == before
    refute Db.in_transaction?()
  end

  test "looking changes nothing: no table, no file, no folder", %{client: client, dir: dir} do
    Db.statement("CREATE TABLE notes (n INTEGER)")
    before = schema()

    for action <- ~w(overview routes graph services middlewares impersonation db/connections db/tables db/rows?table=notes migrations queue live schedules mail cache profiler diagnostics ui/catalog),
        do: studio(client, action)

    for action <- ~w(schema docs rbac), do: admin(client, action)
    assert schema() == before
    refute File.exists?(Path.join(dir, ".lyn-cache/studio"))
    assert Activity.runs(Path.join(dir, "nothing")) == %{}
  end

  test "a table that can't be read is one of the list, with its reason", %{client: client} do
    Db.statement("CREATE TABLE notes (n INTEGER)")
    Db.exec_raw("CREATE TABLE gone (n INTEGER); CREATE TABLE \"odd \"\"name\" (a, b, PRIMARY KEY (a, b)); PRAGMA legacy_alter_table = ON")
    assert %{"tables" => tables} = studio(client, "db/tables")
    assert [%{"pk" => true}, %{"pk" => true}] = Enum.find(tables, &(&1["name"] == "odd \"name"))["columns"]
    assert {404, "Unknown table"} = refused(client, :studio, "db/rows?table=nothing")
    # A statement with a mistake
    assert {500, "no such table: nowhere"} = refused(client, :studio, "db/query", %{"sql" => "SELECT * FROM nowhere"})
    assert TestResponse.status(call(client, "/_lyn/studio/api/db/tables", studio_headers(), nil)) == 200
  end
end
