defmodule Lyn.RedisServerTest do
  @moduledoc """
  The scripts that Lyn runs inside Redis, in a real one: `LYN_TEST_REDIS_DSN=redis://127.0.0.1:6379/9 mix test
  test/redis_server_test.exs`. CI has one; the stand-in of the other tests doesn't run Lua. Only keys that begin with
  `lyn-test-` are written, and they are removed.
  """
  use ExUnit.Case, async: false

  alias Lyn.{Cache, Live, Redis, State}
  alias Lyn.Live.RedisTransport

  @url System.get_env("LYN_TEST_REDIS_DSN")
  if @url in [nil, ""], do: @moduletag(skip: "LYN_TEST_REDIS_DSN isn't set")

  setup do
    prefix = "lyn-test-#{System.unique_integer([:positive])}-#{System.pid()}"
    forget = fn -> with {:ok, [_ | _] = keys} <- Redis.command(@url, ["KEYS", prefix <> "*"]), do: Redis.command(@url, ["DEL" | keys]) end

    on_exit(fn ->
      forget.()
      Cache.reset()
      State.reset_all()
    end)

    {:ok, prefix: prefix, forget: forget}
  end

  test "live events: numbers in order that never start over", %{prefix: prefix, forget: forget} do
    Live.use_redis(@url, prefix: prefix, max_events: 100)
    assert Live.latest_cursor() == 0
    first = Live.publish("news", %{"a" => "é\"}"})
    assert abs(first - System.system_time(:millisecond)) < 60_000
    # Many at once: each has its own number
    ids = 1..30 |> Enum.map(fn n -> Task.async(fn -> Live.publish(if(rem(n, 2) == 0, do: "news", else: "other"), n) end) end) |> Task.await_many()
    assert length(Enum.uniq([first | ids])) == 31
    last = Enum.max(ids)
    assert Live.latest_cursor() == last
    assert %{"cursor" => ^last, "events" => [%{"id" => ^first, "payload" => %{"a" => "é\"}"}} | more]} = Live.since(["news", "other"], 0)
    assert Enum.map(more, & &1["id"]) == Enum.sort(ids)
    # (cut off: the page goes on from there)
    assert %{"cursor" => cut, "events" => [_, %{"id" => cut}]} = Live.since(["news", "other"], 0, 2)
    assert %{"events" => [%{"id" => next} | _]} = Live.since(["news", "other"], cut)
    assert next > cut
    assert {:ok, events, channels} = RedisTransport.newest(State.get_global(:live, :transport), 5)
    assert length(events) == 5 and Enum.sort(channels) == ["news", "other"]

    # The newest of each channel, for who missed too many
    even = ids |> Enum.with_index(1) |> Enum.filter(fn {_, n} -> rem(n, 2) == 0 end) |> Enum.map(&elem(&1, 0)) |> Enum.max()
    odd = ids |> Enum.with_index(1) |> Enum.filter(fn {_, n} -> rem(n, 2) == 1 end) |> Enum.map(&elem(&1, 0)) |> Enum.max()
    assert %{"cursor" => ^last, "events" => events} = Live.newest_of_each(["news", "other", "none"], first)
    assert Enum.map(events, &{&1["id"], &1["channel"]}) == Enum.sort([{even, "news"}, {odd, "other"}])
    assert %{"cursor" => ^last, "events" => []} = Live.newest_of_each(["news", "other"], last)

    forget.()
    # (31 events in less than 31 milliseconds are ahead of the clock)
    Process.sleep(max(0, last - System.system_time(:millisecond)) + 2)
    again = Live.publish("news", "after")
    assert again > last
    assert %{"cursor" => ^again, "events" => [%{"payload" => "after"}]} = Live.since(["news"], last)
  end

  test "...also when the clock is behind", %{prefix: prefix} do
    Live.use_redis(@url, prefix: prefix)
    ahead = System.system_time(:millisecond) + 600_000
    {:ok, _} = Redis.command(@url, ["SET", prefix <> ":seq", ahead])
    assert Live.publish("news") == ahead + 1
  end

  test "the cache's locks: only who has one gives it back", %{prefix: prefix} do
    Cache.use_redis(@url, prefix: prefix <> ":")
    store = %module{} = Cache.store()
    assert Cache.put("a", %{"n" => 1}, 60) and Cache.get("a") == %{"n" => 1}
    assert Cache.ttl("a") in 59..60
    assert module.lock(store, "x", "one", 60_000)
    refute module.lock(store, "x", "two", 60_000)
    module.unlock(store, "x", "two")
    refute module.lock(store, "x", "two", 60_000)
    module.unlock(store, "x", "one")
    assert module.lock(store, "x", "two", 60_000)
  end
end
