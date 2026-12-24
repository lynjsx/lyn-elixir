defmodule Lyn.RunNowTest do
  @moduledoc """
  Studio's Run now: a task runs in an Erlang of its own that loads the app, so whatever it does (print, crash, end its program,
  take long, leave a transaction open) the server and its answer stay whole.
  """
  use ExUnit.Case, async: false

  import Lyn.Test.FullApp

  alias Lyn.{Db, Schedule}
  alias Lyn.Db.SqlitePort
  alias Lyn.Dev.{Activity, Child, RunNow}
  alias Lyn.Schedule.Task

  @not_run "Not run: it is still running"

  # Each task leaves a line in effects.txt when it gets that far
  defp bootstrap do
    ~S'''
    alias Lyn.{Auth, Db, Schedule}
    alias Lyn.Schedule.Task
    root = Path.expand("..", __DIR__)
    Process.sleep(String.to_integer(System.get_env("RUN_NOW_START", "0")))
    Schedule.set_lock_dir(Path.join(root, "locks"))
    Db.register("sqlite:app.sqlite")
    Db.statement("CREATE TABLE IF NOT EXISTS notes (n INTEGER)")
    mark = fn what -> File.write!(Path.join(root, "effects.txt"), what <> "\n", [:append]) end
    slow = fn what -> Process.sleep(1500); mark.(what) end

    Schedule.call(fn -> IO.puts("printed: žluť"); mark.("works #{inspect(Auth.user())}") end, "works", &Task.daily_at(&1, "03:00"))
    Schedule.call(fn -> slow.("slow") end, "slow", &(&1 |> Task.every_minute() |> Task.without_overlapping()))
    Schedule.call(fn -> slow.("other") end, "other", &Task.every_minute/1)
    Schedule.call(fn -> raise "refused: redis://al:S3cr/et@1@cache.example:6379" end, "throws", &%{&1 | expression: "not a cron"})

    Schedule.call(fn ->
      Db.exec_raw("BEGIN IMMEDIATE; INSERT INTO notes VALUES (1)")
      IO.write("going")
      System.halt(3)
    end, "halts", &(&1 |> Task.cron("0 0 31 2 *") |> Task.without_overlapping()))

    Schedule.call(fn -> Process.exit(self(), :kill) end, "killed", &Task.weekly/1)

    # A program that it started goes on after it
    Schedule.call(fn ->
      Port.open({:spawn_executable, "/bin/sh"}, args: ["-c", "sleep 3"])
      mark.("started")
      System.halt(4)
    end, "leaves", &(&1 |> Task.weekly() |> Task.without_overlapping()))
    '''
  end

  setup do
    {dir, app, client} =
      make(%{
        "lyn.json" => ~s({"database": "app.sqlite", "bootstrap": "app/boot.exs", "sources": {"ui": "RunNow.Ui"}}),
        "app/boot.exs" => bootstrap(),
        "ui/pages/index.lynx" => "def Index(), do: <p>Hi</p>\n"
      })

    on_exit(fn -> System.delete_env("RUN_NOW_START") end)
    Activity.for_test(true)
    Activity.start(app.project)
    studio(client, "schedules")
    {:ok, dir: dir, project: app.project, client: client}
  end

  defp run(client, name) do
    %{"ok" => ok, "status" => status, "durationMs" => ms, "error" => error} = studio(client, "schedules/run", %{"id" => id(name)})
    assert {name, ok} == {name, status in ["ran", "running"]}
    {status, is_number(ms), error}
  end

  defp id(name), do: "#{Enum.find_index(Schedule.all(), &(&1.name == name))}:#{name}"
  defp task(client, name), do: Enum.find(studio(client, "schedules")["tasks"], &(&1["name"] == name))
  defp effects(dir), do: with({:ok, text} <- File.read(Path.join(dir, "effects.txt")), do: String.split(text, "\n", trim: true), else: (_ -> []))
  defp both(funs), do: funs |> Enum.map(&Elixir.Task.async/1) |> Elixir.Task.await_many(60_000)

  defp until(fun, tries \\ 150)
  defp until(fun, 0), do: fun.()
  defp until(fun, tries), do: fun.() || (Process.sleep(100) && until(fun, tries - 1))

  test "folders of servers that are gone are removed, and nobody else's" do
    alias Lyn.Dev.Child
    gone = Port.open({:spawn_executable, System.find_executable("true")}, [:exit_status])
    {:os_pid, dead} = Port.info(gone, :os_pid)
    assert_receive {^gone, {:exit_status, 0}}, 5000
    {parent, 0} = System.cmd("ps", ["-o", "ppid=", "-p", System.pid()])
    part = String.duplicate("a", 24)
    temporary = System.tmp_dir!()
    [left, running, short, other] = all = for name <- ["lyn-test-kind-#{dead}-#{part}", "lyn-test-kind-#{String.trim(parent)}-#{part}", "lyn-test-kind-#{dead}-a", "lyn-other-kind-#{dead}-#{part}"], do: Path.join(temporary, name)
    on_exit(fn -> for folder <- all, do: File.rm_rf!(folder) end)

    for folder <- all do
      File.mkdir!(folder)
      File.write!(Path.join(folder, "run.json"), "{}")
    end

    # (as a demo leaves it)
    File.chmod!(left, 0o500)
    mine = Child.folder("test-kind")
    second = Child.folder("test-kind")
    assert Enum.map([left, running, short, other, mine, second], &File.dir?/1) == [false, true, true, true, true, true]
    assert Bitwise.band(File.stat!(mine).mode, 0o777) == 0o700
    for folder <- [mine, second], do: File.rm_rf!(folder)
  end

  test "how a run ends, and what it leaves", %{client: client, dir: dir} do
    assert %{"expression" => "0 3 * * *", "problem" => nil, "nextRun" => next, "running" => false, "lastRun" => nil} = task(client, "works")
    assert is_integer(next)

    # Nobody is signed in there; what it prints goes to the server's log
    said = ExUnit.CaptureIO.capture_io(:user, fn -> assert {"ran", true, nil} == run(client, "works") end)
    assert said =~ "printed: žluť\n"
    assert effects(dir) == ["works nil"]
    assert %{"running" => false, "lastRun" => %{"status" => "ran", "error" => nil, "durationMs" => ms}} = task(client, "works")
    assert is_number(ms)

    # One that fails says why, without what its driver says about a password
    assert {"failed", true, "refused: redis://" <> why} = run(client, "throws")
    assert why == "#{Lyn.Dev.Redact.mask()}@cache.example:6379"
    assert %{"problem" => "" <> _, "nextRun" => nil, "lastRun" => %{"error" => "refused: " <> _}} = task(client, "throws")

    # One that ends its program takes nothing along; what it left open is rolled back, and its lock is given back
    said = ExUnit.CaptureIO.capture_io(:user, fn -> for _ <- 1..2, do: assert({"failed", false, "The task ended its process (exit code 3)"} == run(client, "halts")) end)
    assert said == "going\ngoing\n"
    assert Db.select("SELECT * FROM notes") == []
    assert %{"problem" => nil, "nextRun" => nil, "running" => false, "lastRun" => %{"status" => "failed", "durationMs" => nil, "error" => "The task's process ended before it finished"}} = task(client, "halts")

    # (the program of a task that is killed goes on, and so says what happened)
    assert {"failed", true, "** (exit) :killed"} == run(client, "killed")
    assert {"failed", false, "The task ended its process (exit code 4)"} == run(client, "leaves")
    assert {"failed", false, "The task ended its process (exit code 4)"} == run(client, "leaves")
    assert Path.wildcard(Path.join(dir, "locks/*")) == []
    # (what a program that ended left goes with the next run that ends)
    assert {"ran", true, nil} == run(client, "works")
    assert Path.wildcard(Path.join(dir, ".lyn-cache/studio/runs/*.run")) == []
    assert System.tmp_dir!() |> Path.join("lyn-run-now-#{System.pid()}-*") |> Path.wildcard() == []
  end

  test "the same task twice at once runs once; two different ones both; and one goes on when nobody waits", %{client: client, dir: dir, project: project} do
    slow = id("slow")
    asked = both(for _ <- 1..2, do: fn -> RunNow.run(project, slow) end)
    assert [%{status: :ran, error: nil}, %{status: :skipped, error: @not_run}] = Enum.sort_by(asked, & &1.status)
    assert effects(dir) == ["slow"]

    assert [%{status: :ran}, %{status: :ran}] = both(for name <- ["slow", "other"], do: fn -> RunNow.run(project, id(name)) end)
    assert Enum.sort(effects(dir)) == ["other", "slow", "slow"]

    # Longer than Studio waits
    assert %{status: :running, ms: nil, error: nil} == RunNow.run(project, id("other"), 300)
    # ...and when the visitor is gone
    {asker, monitor} = spawn_monitor(fn -> RunNow.run(project, slow) end)
    assert until(fn -> task(client, "slow")["running"] end)
    Process.exit(asker, :kill)
    assert_receive {:DOWN, ^monitor, _, _, :killed}
    assert {"skipped", false, @not_run} == run(client, "slow")
    assert %{"running" => true, "lastRun" => %{"status" => "ran"}} = task(client, "slow")
    assert until(fn -> length(effects(dir)) == 5 end)
    assert until(fn -> not task(client, "slow")["running"] end)
    assert until(fn -> RunNow.run(project, slow).status == :ran end)
    # (nothing came for this process that it didn't take)
    refute_received _
  end

  test "an app that takes longer to start than Studio waits: the task still runs, once", %{dir: dir, project: project} do
    System.put_env("RUN_NOW_START", "1500")
    assert %{status: :running} = RunNow.run(project, id("works"), 1000)
    assert %{status: :skipped, error: @not_run} = RunNow.run(project, id("works"), 1000)
    assert until(fn -> effects(dir) != [] end)
    assert until(fn -> RunNow.run(project, id("works")).status == :ran end)
    assert effects(dir) == ["works nil", "works nil"]
  end

  test "the scheduler and Run now take turns, whichever comes first", %{client: client, dir: dir, project: project} do
    due = fn -> Schedule.run_due(~U[2026-06-01 12:30:00Z]) |> Enum.map(&{&1["name"], &1["status"]}) end
    # (a task that has no lock of its own runs; the one with one is skipped)
    [now, scheduler] = both([fn -> RunNow.run(project, id("slow")) end, fn -> until(fn -> Path.wildcard(Path.join(dir, "locks/*")) != [] end) && due.() end])
    assert %{status: :ran} = now
    assert scheduler == [{"slow", "skipped_lock"}, {"other", "ran"}, {"throws", "failed"}]
    assert Enum.sort(effects(dir)) == ["other", "slow"]

    [scheduler, now] = both([due, fn -> until(fn -> Path.wildcard(Path.join(dir, "locks/*")) != [] end) && RunNow.run(project, id("slow")) end])
    assert {"slow", "ran"} in scheduler
    assert %{status: :skipped, error: @not_run} = now
    assert %{"running" => false} = task(client, "slow")
  end

  test "an id that is no task's, and an app that doesn't start in the other Erlang", %{client: client, dir: dir} do
    Schedule.call(fn -> :ok end, "only here", &Task.every_minute/1)
    assert {"failed", false, "The task isn't there when the app is started for it" <> _} = run(client, "only here")

    for id <- ["nothing", id("works") <> "\n", "../works", 7, "99:works"] do
      assert {id, {404, "No task has this id"}} == {id, refused(client, :studio, "schedules/run", %{"id" => id})}
    end

    for body <- [%{}, %{"id" => ""}, %{"id" => nil}], do: assert({400, "An id is required"} == refused(client, :studio, "schedules/run", body))
    for id <- [[1], %{}, true], do: assert({422, "\"id\" must be" <> _} = refused(client, :studio, "schedules/run", %{"id" => id}))

    boot = Path.join(dir, "app/boot.exs")
    File.write!(boot, "raise \"no server: amqp://a:b/c@d@host\"\n")
    assert {"failed", false, "The app doesn't start: no server: amqp://" <> why} = run(client, "works")
    refute why =~ "b/c"
    File.write!(boot, "exit(:nothing)\n")
    assert {"failed", false, "The app doesn't start: ** (exit) :nothing"} = run(client, "works")
    File.write!(boot, "fn ->\n")
    assert {"failed", false, "The app doesn't start: " <> _} = run(client, "works")
    File.write!(boot, "System.halt(9)\n")
    assert {"failed", false, "The task ended its process (exit code 9)"} = run(client, "works")
    assert effects(dir) == []
  end

  test "what the other Erlang makes of it, seen from inside", %{dir: dir, project: project} do
    note = Path.join(dir, "note.json")
    # (as a new program: nothing is registered yet)
    again = fn id ->
      Lyn.Test.DevApp.reset()
      RunNow.outcome(%{"config" => project.config_path, "root" => dir, "task" => id}, note)
    end

    ids = Map.new(["works", "throws", "slow"], &{&1, id(&1)})

    assert %{"status" => "ran", "error" => nil} = again.(ids["works"])
    refute File.exists?(note)
    # The lock it had, for the server to give back if this program had ended there
    assert %{"status" => "ran"} = again.(ids["slow"])
    assert %{"lock" => %{"file" => _, "token" => _}} = note |> File.read!() |> JSON.decode!()
    assert %{"status" => "failed", "error" => "refused: " <> _} = again.(ids["throws"])
    assert %{"status" => "failed", "ms" => nil, "error" => "The task isn't there" <> _} = again.("0:nobody's")

    # Another server of this folder has the task, or the scheduler
    {:ok, release} = Activity.once(Activity.dir(project), Activity.task_key("slow"))
    assert %{"status" => "skipped"} == again.(ids["slow"])
    release.()
    File.write!(Path.join(dir, "locks/#{Activity.task_key("slow")}.lock"), "x 1 now slow\n")
    assert %{"status" => "skipped"} == again.(ids["slow"])

    # An app that doesn't compile
    File.write!(Path.join(dir, "ui/pages/index.lynx"), "def Index() do\n  <p>\nend\n")
    assert %{"status" => status, "error" => why} = again.(ids["works"])
    assert status in ["ran", "failed"]
    if status == "failed", do: assert(why =~ "The app doesn't")
  end

  test "where a task's prints go when the server that reads them may be gone: every way to print is answered" do
    for descriptor <- [nil, 2] do
      printer = Child.printer(descriptor)

      ask = fn request ->
        ref = make_ref()
        send(printer, {:io_request, self(), ref, request})
        assert_receive {:io_reply, ^ref, reply}, 5000
        reply
      end

      assert :ok == IO.puts(printer, "") and :ok == :io.format(printer, "", [])
      assert ask.({:put_chars, :unicode, []}) == :ok
      assert ask.({:requests, [{:setopts, []}, {:put_chars, :unicode, ""}]}) == :ok
      assert ask.({:put_chars, :unicode, [0x110000]}) == {:error, :put_chars}
      assert ask.({:put_chars, :unicode, Child, :nope, []}) == {:error, :nope}
      assert ask.({:requests, [{:get_line, :unicode, ""}, {:setopts, []}]}) == {:error, :enotsup}
      assert ask.({:get_line, :unicode, ""}) == {:error, :enotsup}
      assert [{:binary, true} | _] = :io.getopts(printer)
      send(printer, :something_else)
      assert ask.({:put_chars, :unicode, []}) == :ok
      Process.exit(printer, :kill)
    end
  end

  # --- priv/lyn_sqlite_port beside the database: locks that the system takes back -----------------------------------------

  describe "the program for locks" do
    setup %{dir: dir}, do: {:ok, lock: Path.join(dir, "a.lock")}

    defp start(args), do: Port.open({:spawn_executable, SqlitePort.program()}, [:binary, :exit_status, args: args])

    test "one has it, until it ends however it ends", %{lock: lock} do
      first = start(["--lock", lock, "0"])
      assert_receive {^first, {:data, "1"}}, 5000
      second = start(["--lock", lock, "0"])
      assert_receive {^second, {:data, "0"}}, 5000
      # One that waits for it
      third = start(["--lock", lock, "5000"])
      refute_receive {^third, _}, 200
      Port.close(first)
      assert_receive {^third, {:data, "1"}}, 5000
      # Asked to give it back
      Port.command(third, "x")
      assert_receive {^third, _}, 5000
      fourth = start(["--lock", lock, "0"])
      assert_receive {^fourth, {:data, "1"}}, 5000
      Port.close(fourth)
    end

    test "says which files are held, and which aren't", %{lock: lock, dir: dir} do
      mark = start(["--mark", lock])
      assert_receive {^mark, {:data, "1"}}, 5000
      free = Path.join(dir, "free")
      File.write!(free, "1")
      assert {states, 0} = System.cmd(SqlitePort.program(), ["--held", lock, free, Path.join(dir, "none")])
      assert String.starts_with?(states, "hd") and byte_size(states) == 3 and String.last(states) not in ["h", "d"]
      Port.close(mark)
      assert until(fn -> System.cmd(SqlitePort.program(), ["--held", lock]) == {"d", 0} end)
      # A mark is a new file: one that is there is somebody else's
      assert {"0", 0} = System.cmd(SqlitePort.program(), ["--mark", free])
    end

    test "says no where it can't make one, and follows no link", %{dir: dir, lock: lock} do
      File.ln_s!(Path.join(dir, "elsewhere"), lock)
      for args <- [["--lock", Path.join(dir, "no/such/folder"), "0"], ["--lock", dir, "0"], ["--lock", lock, "0"], ["--mark", lock]] do
        assert {args, {"0", 0}} == {args, System.cmd(SqlitePort.program(), args)}
      end

      refute File.exists?(Path.join(dir, "elsewhere"))
      # Nothing to confine: it starts no program
      for args <- [["--confined"], ["--confined", dir, "--"], ["--confined", dir]] do
        assert {args, true} == {args, elem(System.cmd(SqlitePort.program(), args, stderr_to_stdout: true), 1) != 0}
      end
    end
  end
end
