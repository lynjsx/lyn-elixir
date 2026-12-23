defmodule Lyn.EdgeCasesTest do
  @moduledoc "What Studio rests on: the same thing asked twice at once, a folder that can't be written to, answers that never end, and more."
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import Lyn.Test.FullApp

  alias Lyn.{Auth, Cache, Db, Queue}
  alias Lyn.Auth.RateLimiter
  alias Lyn.Cli.Application, as: Cli
  alias Lyn.Db.Migrator
  alias Lyn.Http.Outbound
  alias Lyn.Test.{DevApp, FakeRedis}

  setup do
    DevApp.reset()
    on_exit(&DevApp.reset/0)
  end

  defp at_once(times, fun), do: 1..times |> Enum.map(fn _ -> Task.async(fun) end) |> Task.await_many(30_000)

  # A server that answers every visitor with these parts, and waits after each
  defp server(parts, wait \\ 0) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    pid =
      spawn(fn ->
        answer = fn answer ->
          with {:ok, socket} <- :gen_tcp.accept(listen) do
            :gen_tcp.recv(socket, 0, 1000)
            for part <- parts, do: :gen_tcp.send(socket, part) == :ok && Process.sleep(wait)
            :gen_tcp.close(socket)
            answer.(answer)
          end
        end

        answer.(answer)
      end)

    :gen_tcp.controlling_process(listen, pid)
    on_exit(fn -> Process.exit(pid, :kill) end)
    "http://127.0.0.1:#{port}/"
  end

  describe "twice at once" do
    test "migrations run once" do
      dir = DevApp.folder(%{"m/2026_01_01_000001_a.sql" => "CREATE TABLE a (id INTEGER);", "m/2026_01_01_000002_b.exs" => "%{up: fn -> Process.sleep(50); Lyn.Db.statement(\"CREATE TABLE b (id INTEGER)\") end, down: fn -> Lyn.Db.statement(\"DROP TABLE b\") end}"})
      Db.connect("sqlite:" <> Path.join(dir, "x.sqlite"))
      migrator = Migrator.new(Path.join(dir, "m"))
      ran = at_once(4, fn -> Migrator.migrate(migrator) end)
      assert ran |> List.flatten() |> Enum.sort() == ["2026_01_01_000001_a.sql", "2026_01_01_000002_b.exs"]
      assert Enum.map(Migrator.status(migrator), & &1["batch"]) == [1, 1]
    end

    test "a failed job is retried once, and forgotten once" do
      Db.connect("sqlite::memory:")
      Queue.register("broken", fn _, _ -> raise "No paper é </script>" end)
      for _ <- 1..2, do: Queue.dispatch("broken", %{"n" => 9_007_199_254_740_993}, max_attempts: 1)
      Queue.work("default", max_jobs: 10, stop_when_empty: true)
      assert [%{"id" => one}, %{"id" => two}] = Queue.failed()
      # (the database would take these for the number)
      for id <- ["#{one}.0", one + 0.0, "0#{one}", " #{one}", "#{one}\0", "x", nil, %{}, [one]], do: assert({id, nil, false} == {id, Queue.retry_failed(id), Queue.forget(id)})
      assert 4 |> at_once(fn -> Queue.retry_failed(one) end) |> Enum.count(& &1) == 1
      assert 4 |> at_once(fn -> Queue.forget(two) end) |> Enum.count(& &1) == 1
      assert %{"pending" => 1, "failed" => 0} = Queue.stats()
      assert Queue.retry_failed(one) == nil
    end

    test "two requests open one database" do
      dir = DevApp.folder()
      Db.register("sqlite:" <> Path.join(dir, "new folder/x.sqlite"))
      assert Db.not_made_yet?()
      assert 5 |> at_once(fn -> Db.select_one("SELECT 1 AS n") end) |> Enum.uniq() == [%{"n" => 1}]
      refute Db.not_made_yet?()
    end
  end

  test "a project's folder that can't be written to is an answer, not an end" do
    {dir, _app, client} = make()
    studio(client, "migrations/run", %{})
    folders = [dir | Path.wildcard(Path.join(dir, "**")) |> Enum.filter(&File.dir?/1)]
    for folder <- folders, do: File.chmod!(folder, 0o555)
    on_exit(fn -> for folder <- folders, do: File.chmod(folder, 0o755) end)

    # (an administrator of the computer may write there all the same)
    if match?({:error, _}, File.write(Path.join(dir, "try"), "")) do
      for {action, body} <- [
            {"ui/add", %{"name" => "DataTable"}},
            {"ui/crud", %{"model" => "Order"}},
            {"ui/remote/install", %{"file" => "components/Feedback/StatusBadge/component/StatusBadge.lynx"}}
          ] do
        assert {status, message} = refused(client, :studio, action, body)
        assert status in 400..500 and message =~ "permission denied", "#{action}: #{status} #{message}"
      end

      # Looking goes on, also at what would be kept in a file
      for action <- ["overview", "routes", "ui/catalog", "ui/remote", "graph"], do: studio(client, action)
    end
  end

  test "who may be tried as another account: the app's way there and back" do
    Auth.login(%{"id" => 1, "name" => "Ada"})
    me = self()
    Auth.configure(impersonate_handler: fn user -> send(me, {:to, user["id"]}) end, stop_impersonating_handler: fn -> send(me, :back) end)
    assert Auth.can_impersonate?()
    Auth.impersonate(%{"id" => 2})
    assert_received {:to, 2}
    assert {Auth.impersonating?(), Auth.impersonator_id()} == {true, 1}
    Auth.stop_impersonating()
    assert_received :back
    refute Auth.impersonating?()
    Auth.stop_impersonating()
    refute_received :back

    Auth.configure(user_resolver: fn id -> if id == 9, do: %{"id" => 9, "name" => "Nine", "password" => "x"} end)
    assert %{"id" => 9, "name" => "Nine"} = nine = Auth.find_account(9)
    refute Map.has_key?(nine, "password")
    assert Auth.find_account(8) == nil
  end

  test "an address counts as one, however it is written" do
    for {address, key} <- [{"192.0.2.1", "192.0.2.1"}, {"::ffff:192.0.2.1", "192.0.2.1"}, {"2001:db8:1:2:3:4:5:6", "2001:DB8:1:2::/64"}, {"2001:db8:1:2::ffff", "2001:DB8:1:2::/64"}, {"junk", "junk"}, {nil, ""}],
        do: assert(RateLimiter.address_key(address) == key)
  end

  test "what each cache holds can be looked at, up to a limit, without the values" do
    dir = DevApp.folder()
    redis = FakeRedis.start()
    on_exit(fn -> FakeRedis.stop(redis) end)

    for use_store <- [fn -> Cache.use_memory() end, fn -> Cache.use_files(Path.join(dir, "c")) end, fn -> Cache.use_redis(redis.url) end] do
      use_store.()
      assert Cache.entries() == {:ok, []}
      Cache.put("b é 🍵", "12345")
      Cache.put("a", [1, 2], 60)
      Cache.put("c", nil, 60)
      now = System.system_time(:second)
      assert {:ok, [%{key: "a", bytes: 5, expires_at: until}, %{key: "b é 🍵", bytes: 7, expires_at: nil}, %{key: "c"}]} = Cache.entries()
      assert until in (now + 58)..(now + 61)
      assert {:ok, [_, _]} = Cache.entries(2)
      Cache.flush()
      assert Cache.entries() == {:ok, []}
    end

    Cache.use_redis("redis://127.0.0.1:1")
    assert {:error, "" <> _} = Cache.entries()
  end

  describe "an answer from elsewhere with a limit" do
    defp fetch(url, opts \\ []), do: Outbound.request(:get, url, [allow_private: true, max_bytes: 1000, timeout: 2.0] ++ opts)

    test "is given in one piece when it is small enough" do
      assert {:ok, %{status: 200, body: "hello", headers: %{"content-length" => "5"}}} = fetch(server(["HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n", "hel", "lo"], 20))
      assert {:ok, %{status: 404, body: "no"}} = fetch(server(["HTTP/1.1 404 Not Found\r\nContent-Length: 2\r\n\r\nno"]))
    end

    test "is given up when it is larger, slower, or none" do
      large = String.duplicate("x", 1001)
      assert fetch(server(["HTTP/1.1 200 OK\r\nContent-Length: 1001\r\n\r\n", large])) == {:error, :too_large}
      assert fetch(server(["HTTP/1.1 500 Oh\r\nContent-Length: 1001\r\n\r\n", large])) == {:error, :too_large}
      # A little every now and then never ends by itself
      assert fetch(server(["HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" | List.duplicate("1\r\nx\r\n", 50)], 100), timeout: 0.5) == {:error, :timeout}
      assert {:error, {:failed_connect, _}} = fetch("http://127.0.0.1:1/")
      assert {:error, _} = fetch(server([]))
      # Nothing of them is left for whoever waits for messages next
      refute_receive {:http, _}, 200
    end
  end

  test "a value that SQLite has no number for is refused with its name" do
    Db.connect("sqlite::memory:")
    assert Db.select_one("SELECT ? AS n", [9_223_372_036_854_775_807]) == %{"n" => 9_223_372_036_854_775_807}
    assert_raise ArgumentError, ~r/too large for a 64-bit integer: 9223372036854775808/, fn -> Db.select("SELECT ?", [9_223_372_036_854_775_808]) end
    Db.reset()
    dir = DevApp.folder(%{"file" => ""})
    Db.register("sqlite:" <> Path.join(dir, "file/x.sqlite"))
    assert_raise Db.Error, ~r/Can't open the database .*file\/x.sqlite: /, fn -> Db.select("SELECT 1") end
  end

  test "the commands that Studio names: a bundle there and back, the queue, and the ports" do
    dir =
      DevApp.folder(%{
        "a/lyn.json" => ~s({"bootstrap": "boot.exs", "database": "x.sqlite", "port": 21000}),
        "a/boot.exs" => "Lyn.Queue.register(\"broken\", fn _, _ -> raise \"No paper\" end)\n",
        "a/ui/components/chip.lynx" => "def Chip() do\r\n  <i>chip</i>\r\nend\r\n",
        "b/lyn.json" => "{}",
        "b/ui/x.lynx" => ""
      })

    run = fn args -> File.cd!(dir, fn -> with_io(fn -> Cli.run(args) end) end) end
    assert {0, "Exported Chip v2.0.0" <> _} = run.(["ui:export", "a/ui/components/chip.lynx", "--out=my chip.lyn-ui.json", "--version=2.0.0"])
    assert {0, "Installed UI bundle -> ui/components/chip.lynx\n"} = run.(["ui:install", "my chip.lyn-ui.json", "b"])
    assert File.read!(Path.join(dir, "b/ui/components/chip.lynx")) == File.read!(Path.join(dir, "a/ui/components/chip.lynx"))
    assert capture_io(:stderr, fn -> assert {1, _} = run.(["ui:install", "my chip.lyn-ui.json", "b"]) end) =~ "already exists"
    assert {0, _} = run.(["ui:install", "my chip.lyn-ui.json", "b", "--force"])

    assert {0, "Processed 0 job(s)." <> _} = run.(["queue:work", "a", "--once"])
    Queue.dispatch("broken", %{}, max_attempts: 1)
    assert {0, "Processed 1 job(s)." <> _} = run.(["queue:work", "a", "--stop-when-empty"])
    assert {0, "  #1 [default] broken — No paper\n"} = run.(["queue:failed", "a"])
    assert {0, "Retried failed job #1 -> new job #" <> _} = run.(["queue:retry", "1", "a"])
    assert {0, "Retried 0 failed job(s).\n"} = run.(["queue:retry", "all", "a"])
    assert {0, "LYN_SPLIT_SERVICES={}" <> _} = run.(["split:plan", "a", "--replicas=2"])
  end
end
