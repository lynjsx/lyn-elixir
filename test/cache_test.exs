defmodule Lyn.CacheTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Lyn.Cache
  alias Lyn.Config.Env
  alias Lyn.Test.FakeRedis

  setup do
    Cache.reset()
    dir = Path.join(System.tmp_dir!(), "lyn_cache_#{System.unique_integer([:positive])}")
    redis = FakeRedis.start(password: "s3:cr@t")

    on_exit(fn ->
      Cache.reset()
      Enum.each(~w(CACHE_STORE CACHE_PATH CACHE_PREFIX REDIS_URL), &Env.delete/1)
      FakeRedis.stop(redis)
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir, redis: redis}
  end

  defp each_store(%{dir: dir, redis: redis}, fun) do
    for use_store <- [fn -> Cache.use_memory() end, fn -> Cache.use_files(dir) end, fn -> Cache.use_redis(redis.url) end] do
      use_store.()
      fun.(Cache.store().__struct__)
    end
  end

  test "every store keeps, forgets and ends values, and gives the same back", ctx do
    each_store(ctx, fn store ->
      assert Cache.get("a") == nil, inspect(store)
      assert Cache.get("a", "none") == "none"
      assert Cache.ttl("a") == nil
      assert Cache.put("a", %{n: 1, list: [:x, 2.5, nil], text: "é\r\n"}, 60)
      assert Cache.get("a") == %{"n" => 1, "list" => ["x", 2.5, nil], "text" => "é\r\n"}
      assert Cache.ttl("a") in 59..60
      assert Cache.has?("a")

      assert Cache.put("b", false)
      assert Cache.get("b", "none") == false
      assert Cache.ttl("b") == :infinity

      assert Cache.forget("a")
      assert Cache.forget("a")
      refute Cache.has?("a")

      assert Cache.put("short", 1, 1)
      assert Cache.get("short") == 1
      Process.sleep(2100)
      assert Cache.get("short") == nil, inspect(store)

      assert Cache.put("b", 1, 0)
      refute Cache.has?("b")

      big = String.duplicate("0123456789", 30_000)
      assert Cache.put("big", big, 60)
      assert Cache.get("big") == big

      assert Cache.flush()
      refute Cache.has?("big")
    end)
  end

  test "remember computes once for many that ask at once", ctx do
    each_store(ctx, fn store ->
      {:ok, count} = Agent.start_link(fn -> 0 end)

      slow = fn ->
        Agent.update(count, &(&1 + 1))
        Process.sleep(80)
        %{total: 42}
      end

      results = 1..20 |> Enum.map(fn _ -> Task.async(fn -> Cache.remember("stats", 60, slow) end) end) |> Task.await_many()
      assert Enum.uniq(results) == [%{"total" => 42}], inspect(store)
      assert Agent.get(count, & &1) == 1, inspect(store)
      assert Cache.remember("stats", 60, fn -> flunk("it was kept") end) == %{"total" => 42}
      assert Cache.remember("nothing", 60, fn -> nil end) == nil
      assert Cache.remember("nothing", 60, fn -> flunk("nil is kept too") end) == nil
    end)
  end

  test "an error, or a process that dies, leaves no value and no lock", ctx do
    each_store(ctx, fn _ ->
      assert_raise RuntimeError, "down", fn -> Cache.remember("x", 60, fn -> raise "down" end) end
      assert Cache.remember("x", 60, fn -> 1 end) == 1
      # In itself: no waiting for itself
      assert Cache.remember("y", 60, fn -> Cache.remember("y", 60, fn -> 2 end) end) == 2
    end)

    Cache.use_memory()
    {pid, ref} = spawn_monitor(fn -> Cache.remember("z", 60, fn -> Process.sleep(:infinity) end) end)
    Process.sleep(50)
    waiting = Task.async(fn -> Cache.remember("z", 60, fn -> 3 end) end)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert Task.await(waiting, 1000) == 3
  end

  test "a process elsewhere that computes the value is waited for", ctx do
    for {use_store, _} <- [{fn -> Cache.use_files(ctx.dir) end, 1}, {fn -> Cache.use_redis(ctx.redis.url) end, 2}] do
      use_store.()
      store = %module{} = Cache.store()
      assert module.lock(store, "far", "other", 60_000)
      refute module.lock(store, "far", "mine", 60_000)
      waiting = Task.async(fn -> Cache.remember("far", 60, fn -> flunk("the other one is at it") end) end)
      Process.sleep(60)
      # Only who has the lock can end it
      module.unlock(store, "far", "mine")
      refute module.lock(store, "far", "mine", 60_000)
      module.put(store, "far", "\"theirs\"", 60)
      module.unlock(store, "far", "other")
      assert Task.await(waiting) == "theirs"

      assert module.lock(store, "left", "dead", 20)
      Process.sleep(40)
      assert Cache.remember("left", 60, fn -> "done" end) == "done"
    end
  end

  test "files are private, and a file that isn't ours or is broken is no value", %{dir: dir} do
    Cache.use_files(dir)
    File.write!(Path.join(dir, "keep.txt"), "mine")
    Cache.put("a/../../b", 1, 60)
    [file] = Path.wildcard(Path.join(dir, "lyn_*"))
    assert Bitwise.band(File.stat!(dir).mode, 0o777) == 0o700
    assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600

    # Erlang's own format in a file is never read as such
    File.write!(file, :erlang.term_to_binary(%{"key" => "a/../../b", "value" => fn -> :boom end}))
    assert Cache.get("a/../../b") == nil
    File.write!(file, JSON.encode!(%{"key" => "other", "until" => nil, "value" => "1"}))
    assert Cache.get("a/../../b") == nil

    Cache.flush()
    assert File.ls!(dir) == ["keep.txt"]
  end

  test "memory has a limit: the oldest go first, what ran out before them" do
    Cache.use_memory(max_entries: 20)
    for i <- 1..50, do: Cache.put("k#{i}", i)
    assert :ets.info(Lyn.State.cache_table(), :size) <= 20
    assert Cache.get("k50") == 50
    assert Cache.get("k1") == nil
  end

  test "Redis: only its own keys are flushed, and without it the app goes on", %{redis: redis} do
    {:ok, "OK"} = Lyn.Redis.command(redis.url, ["SET", "someone", "else"])
    Cache.use_redis(redis.url, prefix: "a*b:")
    Cache.put("x", 1)
    assert Cache.flush()
    assert FakeRedis.data(redis) == %{"someone" => "else"}

    assert {:error, "Redis refused the password or the database number"} =
             Lyn.Redis.command(String.replace(redis.url, "s3", "xx"), ["GET", "x"])

    refute inspect(Cache.store()) =~ "cr"
    FakeRedis.stop(redis)

    log =
      capture_log(fn ->
        assert Cache.remember("x", 60, fn -> "computed" end) == "computed"
        assert Cache.get("x", "none") == "none"
        refute Cache.put("x", 1)
      end)

    assert log =~ "The cache doesn't work: Can't connect to Redis (econnrefused)"
    refute log =~ "cr"
  end

  test "the environment chooses the store, and what can't be JSON says so", %{redis: redis, dir: dir} do
    Env.set("CACHE_STORE", "redis")
    Env.set("REDIS_URL", redis.url)
    Env.set("CACHE_PREFIX", "shop:")
    Cache.put("x", 1)
    assert FakeRedis.data(redis) == %{"shop:x" => "1"}
    assert Env.masked()["REDIS_URL"] == "••••••••"

    Cache.reset()
    Env.set("CACHE_STORE", "file")
    Env.set("CACHE_PATH", dir)
    assert %Cache.FileStore{dir: ^dir} = Cache.store()

    Cache.reset()
    Env.set("CACHE_STORE", "disk")
    assert_raise ArgumentError, ~r/memory, file or redis/, fn -> Cache.get("x") end

    Cache.use_memory()
    assert_raise ArgumentError, ~r/can be JSON/, fn -> Cache.put("x", {:a, 1}) end
    assert_raise ArgumentError, fn -> Cache.get("") end
    long = String.duplicate("k", 5000)
    Cache.put(long, 1)
    assert Cache.get(long) == 1
  end

  test "a .lynx file can use it" do
    Lyn.compile_and_load!(~S"""
    def CacheCount() do
      <p>{Cache.remember("count", 60, fn -> 7 end)}</p>
    end
    """, file: "cache_count.lynx", namespace: "CacheTest")

    assert Lyn.render("CacheTest.CacheCount", %{}) =~ "7"
    assert Cache.get("count") == 7
  end
end
