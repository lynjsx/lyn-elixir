defmodule Lyn.AuthStoreTest do
  @moduledoc "Sessions, rate limits and used tokens in memory, in the database and in Redis."
  use ExUnit.Case, async: false

  alias Lyn.Auth
  alias Lyn.Auth.{RateLimiter, Session, Store}
  alias Lyn.Config.Env
  alias Lyn.{Db, State}
  alias Lyn.Http.{App, Request, Response}
  alias Lyn.Project
  alias Lyn.Test.FakeRedis

  setup do
    dir = Path.join(System.tmp_dir!(), "lyn_authstore_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ui"))
    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "StoreApp"}}))

    File.write!(Path.join(dir, "ui/api.lynx"), ~S"""
    @route "/in"
    def sign_in() do
      Session.put("cart", %{items: [1, 2]})
      Auth.login(%{"id" => 7, "name" => "Ada"})
      %{"ok" => true}
    end

    @route "/who"
    def who(), do: %{"id" => Auth.id(), "cart" => Session.get("cart")}

    @route "/out"
    def sign_out() do
      Auth.logout()
      %{"ok" => true}
    end

    @route "/slow"
    def slow() do
      id = Auth.id()
      Session.put("seen", 1)
      send(:lyn_store_test, {:reached, self()})
      receive do: (:go -> :ok)
      Session.put("seen", 2)
      %{"id" => id}
    end

    @route "/undone"
    def undone() do
      Lyn.Db.transaction(fn ->
        Auth.logout()
        raise "no"
      end)
    end
    """ |> then(&("alias Lyn.Auth.Session\n" <> &1)))

    reset = fn ->
      State.reset_request_state()
      for m <- [Auth, Session, RateLimiter, Store, Db, Env], do: m.reset()
      State.clear_global(:project)
      Lyn.Runtime.ServerRegistry.reset()
    end

    reset.()
    redis = FakeRedis.start()
    db = "sqlite:" <> Path.join(dir, "app.sqlite")

    on_exit(fn ->
      reset.()
      FakeRedis.stop(redis)
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir, db: db, redis: redis}
  end

  # One request after the other, as a browser that keeps its cookie
  defp visit(app, path, cookie) do
    req = Request.new(method: "GET", uri: path, cookies: if(cookie, do: %{"lyn_session" => cookie}, else: %{}), raw_peer: "127.0.0.1", ip: "127.0.0.1", headers: %{"accept" => "application/json"})
    resp = App.handle(app, req)

    sent =
      Enum.find_value(resp.cookies, fn c ->
        with [_, v] <- Regex.run(~r/\Alyn_session=([^;]*)/, c), do: v
      end)

    {resp.status, JSON.decode!(resp.body), sent || cookie, sent != nil}
  end

  defp app(dir), do: Path.join(dir, "lyn.json") |> Project.from_config() |> App.new()

  for where <- [:memory, :database, :redis] do
    describe "#{where}:" do
      @describetag where: where

      setup ctx do
        Db.connect(ctx.db)
        Auth.configure(user_resolver: fn id -> %{"id" => id, "name" => "Ada"} end)
        State.put_global(:auth, :user_resolver, fn id -> %{"id" => id, "name" => "Ada"} end)
        Auth.keep_in(if ctx.where == :redis, do: {:redis, ctx.redis.url}, else: ctx.where)
        :ok
      end

      test "sign-in gives a new id, sign-out ends the session, and the store only knows a hash", ctx do
        app = app(ctx.dir)
        {200, %{"id" => nil}, nil, false} = visit(app, "/who", nil)
        {200, _, first, true} = visit(app, "/in", nil)
        assert byte_size(first) == 64
        assert {200, %{"id" => 7, "cart" => cart}, ^first, false} = visit(app, "/who", first)
        assert cart == %{"items" => [1, 2]}

        # A cookie that somebody else chose never becomes a session
        chosen = String.duplicate("a", 64)
        {200, _, second, true} = visit(app, "/in", chosen)
        assert second != chosen
        assert {200, %{"id" => nil}, _, _} = visit(app, "/who", chosen)

        # Signing in again ends the one before
        {200, _, third, true} = visit(app, "/in", second)
        assert third != second
        assert {200, %{"id" => nil}, _, _} = visit(app, "/who", second)

        stored = inspect([:ets.tab2list(State.sessions_table()), FakeRedis.data(ctx.redis), File.read!(String.trim_leading(ctx.db, "sqlite:"))], limit: :infinity, printable_limit: :infinity)
        for sid <- [first, second, third], do: refute(stored =~ sid)

        {200, _, after_out, true} = visit(app, "/out", third)
        assert {200, %{"id" => nil, "cart" => nil}, _, _} = visit(app, "/who", third)
        assert {200, %{"id" => nil}, _, _} = visit(app, "/who", after_out)
        refute Session.exists_server_side?(third)
      end

      test "a request that was running at sign-out doesn't bring the session back", ctx do
        app = app(ctx.dir)
        {200, _, sid, true} = visit(app, "/in", nil)
        Process.register(self(), :lyn_store_test)
        running = Task.async(fn -> visit(app, "/slow", sid) end)
        assert_receive {:reached, pid}, 5_000
        visit(app, "/out", sid)
        send(pid, :go)
        # It had its answer coming, but no cookie that would put the browser back to the old session
        assert {200, %{"id" => 7}, _, false} = Task.await(running)
        assert {200, %{"id" => nil, "cart" => nil}, _, _} = visit(app, "/who", sid)
      end

      test "attempts at the same moment are each counted", _ctx do
        results = 1..40 |> Enum.map(fn _ -> Task.async(fn -> RateLimiter.attempt("login:ada", 5, 60) end) end) |> Task.await_many()
        assert Enum.count(results, &match?({:ok, _}, &1)) == 5
        assert {:error, left} = RateLimiter.attempt("login:ada", 5, 60)
        assert left in 55..60
        assert RateLimiter.remaining("login:ada", 5) == 0
        RateLimiter.clear("login:ada")
        assert RateLimiter.remaining("login:ada", 5) == 5
        assert {:ok, 4} = RateLimiter.attempt("login:ada", 5, 1)
        Process.sleep(2100)
        assert {:ok, 4} = RateLimiter.attempt("login:ada", 5, 1)
      end

      test "a one-time token is good once, whoever asks at the same time", _ctx do
        until = System.system_time(:second) + 60
        results = 1..20 |> Enum.map(fn _ -> Task.async(fn -> Store.first_use?("svc:abc", until) end) end) |> Task.await_many()
        assert Enum.count(results, & &1) == 1
        refute Store.first_use?("svc:abc", until)
      end
    end
  end

  test "in the database a session is there after a restart, and a transaction that is undone doesn't undo the sign-out", ctx do
    Db.connect(ctx.db)
    Env.set("SESSION_STORE", "database")
    State.put_global(:auth, :user_resolver, fn id -> %{"id" => id} end)
    app = app(ctx.dir)
    {200, _, sid, true} = visit(app, "/in", nil)

    # What a restart leaves
    Db.disconnect()
    :ets.delete_all_objects(State.sessions_table())
    Store.reset()
    assert {200, %{"id" => 7, "cart" => %{"items" => [1, 2]}}, _, _} = visit(app, "/who", sid)

    assert {500, _, _, _} = visit(app, "/undone", sid)
    assert {200, %{"id" => nil}, _, _} = visit(app, "/who", sid)
  end

  test "a session ends with its time, and the table doesn't keep it", ctx do
    Db.connect(ctx.db)
    Auth.keep_in(:database)
    Session.configure(ttl: -1)
    Session.put("a", 1)
    Session.save()
    refute Session.exists_server_side?(Session.id())
    State.clear_global(:auth_store)
    Auth.keep_in(:database)
    Store.ready("default")
    assert Db.select("SELECT * FROM _lyn_sessions") == []
  end

  test "when the store is gone nobody is let in, and the answer says that something is wrong", ctx do
    Auth.keep_in({:redis, ctx.redis.url})
    State.put_global(:auth, :user_resolver, fn id -> %{"id" => id} end)
    app = app(ctx.dir)
    {200, _, sid, true} = visit(app, "/in", nil)
    FakeRedis.stop(ctx.redis)

    ExUnit.CaptureLog.capture_log(fn ->
      assert {500, body, _, false} = visit(app, "/who", sid)
      refute inspect(body) =~ "Redis"
      assert {500, _, _, false} = visit(app, "/in", nil)
      assert_raise Store.Unreachable, fn -> Store.first_use?("x", System.system_time(:second) + 9) end
      assert {:ok, _} = RateLimiter.attempt("k", 1, 60)
      assert {:error, _} = RateLimiter.attempt("k", 1, 60)
    end)

    assert_raise ArgumentError, fn -> Auth.keep_in("disk") end
    assert %Response{} = Response.text("ok")
  end
end
