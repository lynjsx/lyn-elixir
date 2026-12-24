defmodule Lyn.LivePushTest do
  @moduledoc "Live events over an answer that stays open, over a real socket, and what several nodes hear through Redis."
  use ExUnit.Case, async: false

  alias Lyn.{Auth, Db, Live, Project, State}
  alias Lyn.Auth.{Session, Store}
  alias Lyn.Config.Env
  alias Lyn.Http.{App, Server}
  alias Lyn.Live.{Push, RedisTransport}
  alias Lyn.Test.FakeRedis
  alias Lyn.Testing.{AppTester, TestResponse}

  setup do
    dir = Path.join(System.tmp_dir!(), "lyn_push_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ui"))
    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "PushApp"}}))

    File.write!(Path.join(dir, "ui/api.lynx"), ~S"""
    @route "/in"
    def sign_in() do
      Auth.login(%{"id" => 7})
      true
    end

    @route "/out"
    def sign_out() do
      Auth.logout()
      true
    end
    """)

    reset = fn ->
      State.reset_request_state()
      for m <- [Auth, Session, Store, Live, Db, Env], do: m.reset()
      State.clear_global(:project)
      Lyn.Runtime.ServerRegistry.reset()
    end

    reset.()
    Db.connect("sqlite:" <> Path.join(dir, "app.sqlite"))
    State.put_global(:auth, :user_resolver, fn id -> %{"id" => id} end)
    Live.channel("news", fn _ -> true end)
    Live.channel("other", fn _ -> true end)
    Live.channel("private:{id}", fn user, id -> user != nil and to_string(user["id"]) == id end)
    app = Path.join(dir, "lyn.json") |> Project.from_config() |> App.new()
    {:ok, server} = Server.start(app, port: 0)

    on_exit(fn ->
      Server.stop(server)
      reset.()
      File.rm_rf!(dir)
    end)

    {:ok, app: app, port: server.port}
  end

  # Opens /path and returns {socket, what has come so far}
  defp open(port, path, headers \\ []) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    lines = for {k, v} <- headers, do: "#{k}: #{v}\r\n"
    :ok = :gen_tcp.send(sock, ["GET #{path} HTTP/1.1\r\nHost: 127.0.0.1\r\n", lines, "\r\n"])
    sock
  end

  defp read_until(sock, text, buf \\ "", ms \\ 5000) do
    if buf =~ text do
      buf
    else
      case :gen_tcp.recv(sock, 0, ms) do
        {:ok, more} -> read_until(sock, text, buf <> more, ms)
        {:error, why} -> flunk("#{inspect(text)} didn't come (#{why}): #{buf}")
      end
    end
  end

  defp closed?(sock, buf \\ "") do
    case :gen_tcp.recv(sock, 0, 5000) do
      {:ok, more} -> closed?(sock, buf <> more)
      {:error, :closed} -> buf
      {:error, why} -> flunk("the answer stays open (#{why}): #{buf}")
    end
  end

  defp wait(fun, n \\ 100) do
    cond do
      fun.() -> :ok
      n == 0 -> flunk("it didn't happen")
      true -> Process.sleep(20); wait(fun, n - 1)
    end
  end

  defp stream(channels, since \\ 0), do: "/_lyn/live?stream=1&since=#{since}&channels=#{channels}"

  test "what happened before comes first, then what is published, at once", %{port: port} do
    Live.publish("news", %{"n" => 1})
    sock = open(port, stream("news"))
    assert read_until(sock, ~s("n":1)) =~ "text/event-stream"
    t0 = System.monotonic_time(:millisecond)
    Live.publish("other", %{"n" => "not ours"})
    Live.publish("news", %{"n" => 2})
    text = read_until(sock, ~s("n":2))
    assert System.monotonic_time(:millisecond) - t0 < 800
    refute text =~ "not ours"
    assert text =~ ~r/id: \d{13}\ndata: \{/

    # It is gone as soon as the browser is
    assert Push.count() == 1
    :gen_tcp.close(sock)
    wait(fn -> Push.count() == 0 end)
  end

  test "an event written by another process is found, and one in a transaction comes when that is done", %{port: port} do
    Live.push(every: 0.1)
    Live.ensure_table()
    sock = open(port, stream("news"))
    read_until(sock, "cursor")
    # As a worker writes it: this node isn't told
    Db.statement("INSERT INTO _lyn_live_events (channel, event, payload, created_at) VALUES ('news', 'change', '{\"from\":\"worker\"}', ?)", [System.system_time(:second)])
    read_until(sock, "worker")

    Db.transaction(fn ->
      Live.publish("news", %{"n" => "inside"})
      assert {:error, :timeout} = :gen_tcp.recv(sock, 0, 300)
    end)

    read_until(sock, "inside")
  end

  test "who missed very many gets the first thousand, and the newest of each channel", %{port: port} do
    Live.ensure_table()
    numbers = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 100000)"
    Db.statement("INSERT INTO _lyn_live_events (channel, event, payload, created_at) #{numbers} SELECT CASE WHEN i % 3 = 0 THEN 'other' ELSE 'news' END, 'change', i, 0 FROM n")
    # (a stream that begins after what the page has)
    sock = open(port, stream("news,other", 5))
    text = read_until(sock, ~s("payload":100000))
    ids = Regex.scan(~r/\nid: (\d+)/, text) |> Enum.map(fn [_, n] -> String.to_integer(n) end)
    assert length(ids) in 1000..1203
    {first, rest} = Enum.split(ids, -2)
    assert first == Enum.to_list(6..(length(first) + 5))
    assert rest == [99_999, 100_000]
    # ...and goes on with what is new
    Live.publish("news", "after")
    read_until(sock, ~s("payload":"after"))
  end

  test "more events than fit in one page all come, in order", %{port: port} do
    Live.publish("news", %{"n" => 0})
    Db.transaction(fn -> for(n <- 1..260, do: Live.publish("news", %{"n" => n})) end)
    sock = open(port, stream("news"))
    text = read_until(sock, ~s("n":260}))
    assert Regex.scan(~r/"n":(\d+)/, text) |> Enum.map(fn [_, n] -> String.to_integer(n) end) == Enum.to_list(0..260)

    # And for those who ask
    first = Live.since(["news"], 0)
    assert length(first["events"]) == 50
    assert first["cursor"] == List.last(first["events"])["id"]
    assert [%{"payload" => %{"n" => 50}, "id" => next} | _] = Live.since(["news"], first["cursor"])["events"]
    assert next == first["cursor"] + 1
  end

  test "the guard is asked again: after sign-out nothing more comes", %{app: app, port: port} do
    t = AppTester.new(app)
    [cookie] = t |> AppTester.get("/in") |> TestResponse.cookies()
    [pair | _] = String.split(cookie, ";")
    assert %{status: 403} = AppTester.get(t, stream("private:7")).response

    sock = open(port, stream("private:7"), cookie: pair)
    read_until(sock, "cursor")
    Live.publish("private:7", "hello")
    read_until(sock, "hello")

    ["lyn_session", sid] = String.split(pair, "=")
    AppTester.get(AppTester.with_cookie(t, "lyn_session", sid), "/out")
    Live.publish("private:7", "secret")
    refute closed?(sock) =~ "secret"
    assert Push.count() == 0
  end

  test "without events the guard is asked too, and an answer ends when nothing happens for long", %{app: app, port: port} do
    Live.push(check: 0.1)
    [cookie] = AppTester.new(app) |> AppTester.get("/in") |> TestResponse.cookies()
    [pair | _] = String.split(cookie, ";")
    sock = open(port, stream("private:7"), cookie: pair)
    read_until(sock, "ping")
    :ets.delete_all_objects(State.sessions_table())
    closed?(sock)

    Live.push(check: 0.1, idle: 1)
    sock = open(port, stream("news"))
    closed?(sock)
    wait(fn -> Push.count() == 0 end)
  end

  test "who finds no place is told to ask", %{app: app, port: port} do
    Live.push(per_browser: 1, per_address: 2)
    t = AppTester.new(app)
    offered = fn headers -> t |> AppTester.live("news", 0, headers) |> TestResponse.json() |> Map.get("hubUrl") end
    assert offered.(%{"user-agent" => "a"}) == "/_lyn/live?channels=news&since=0&stream=1"

    a = open(port, stream("news"), "user-agent": "a")
    read_until(a, "cursor")
    # The same browser has one already, another one hasn't
    assert offered.(%{"user-agent" => "a"}) == nil
    assert offered.(%{"user-agent" => "b"}) != nil
    assert read_until(open(port, stream("news"), "user-agent": "a"), "\r\n\r\n") =~ "HTTP/1.1 429"
    b = open(port, stream("news"), "user-agent": "b")
    read_until(b, "cursor")
    assert offered.(%{"user-agent" => "c"}) == nil

    :gen_tcp.close(a)
    wait(fn -> offered.(%{"user-agent" => "c"}) != nil end)

    Live.push(false)
    assert offered.(%{"user-agent" => "c"}) == nil
    assert_raise ArgumentError, fn -> Live.push(per_user: 3) end
  end

  test "a user that only a middleware knows isn't offered an answer that would end at the first check", %{app: app} do
    app = App.use_middleware(app, fn req, next -> Auth.act_as(%{"id" => 7}); next.(req) end)
    data = AppTester.new(app) |> AppTester.live("private:7") |> TestResponse.assert_ok!() |> TestResponse.json()
    refute Map.has_key?(data, "hubUrl")
  end

  test "AppTester.live asks as a browser does", %{app: app} do
    t = AppTester.new(app)
    id = Live.publish("news", %{"title" => "Open"})
    data = t |> AppTester.live(["news"]) |> TestResponse.json()
    assert [%{"channel" => "news", "payload" => %{"title" => "Open"}}] = data["events"]
    assert data["cursor"] == id
    assert (t |> AppTester.live(["news"], id) |> TestResponse.json())["events"] == []
    assert t |> AppTester.live(["news", "private:7"]) |> TestResponse.status() == 403
    assert t |> AppTester.acting_as(%{"id" => 7}) |> AppTester.live("private:7") |> TestResponse.status() == 200
  end

  test "through Redis, every node hears what another one published", %{port: port} do
    redis = FakeRedis.start()
    Live.push(every: 0.1)
    Live.use_redis(redis.url, prefix: "shop")
    sock = open(port, stream("news,other"))
    read_until(sock, "cursor")

    # The other node: the same Redis, and nobody here is told
    elsewhere = RedisTransport.new(redis.url, prefix: "shop")
    first = RedisTransport.publish(elsewhere, "news", "change", %{"a" => "é\"}"})
    second = RedisTransport.publish(elsewhere, "other", "change", nil)
    assert second > first and abs(first - System.system_time(:millisecond)) < 60_000
    read_until(sock, ~s("channel":"other"))

    assert %{"cursor" => ^second, "events" => [%{"id" => ^first, "payload" => %{"a" => "é\"}"}}, %{"id" => ^second}]} = Live.since(["news", "other"], 0)
    assert %{"cursor" => ^first, "events" => [%{"id" => ^first}]} = Live.since(["news", "other"], 0, 1)
    assert %{"cursor" => ^second, "events" => []} = Live.since(["news"], first)
    assert Live.latest_cursor() == second

    FakeRedis.stop(redis)
    assert %{"cursor" => ^first, "events" => []} = Live.since(["news"], first)
    error = assert_raise RuntimeError, fn -> Live.publish("news", 1) end
    assert error.message =~ "Can't connect to Redis"
    # The answer stays open for when it is back
    assert {:error, :timeout} = :gen_tcp.recv(sock, 0, 300)
  end
end
