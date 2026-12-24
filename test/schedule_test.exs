defmodule Lyn.ScheduleTest do
  @moduledoc "When a scheduled task runs, and what is left of the scheduler, the queue's worker and the others when one goes wrong."
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Lyn.{Db, Queue, Schedule}
  alias Lyn.Dev.Activity
  alias Lyn.Schedule.{CronExpression, Task}

  setup do
    dir = Path.join(System.tmp_dir!(), "lyn_schedule_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    reset = fn -> Enum.each([Schedule, Queue, Db], & &1.reset()) end
    reset.()

    on_exit(fn ->
      reset.()
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  defp next(expression, from) do
    {:ok, from, 0} = DateTime.from_iso8601(from <> "Z")
    with %DateTime{} = at <- CronExpression.next_run_date(expression, from), do: at |> DateTime.to_iso8601() |> String.slice(0, 16)
  end

  test "the next time is the first one after now" do
    for {expression, from, want} <- [
          {"* * * * *", "2026-12-23T10:00:00", "2026-12-23T10:01"},
          {"* * * * *", "2026-12-31T23:59:59", "2027-01-01T00:00"},
          {"0 3 1 * *", "2026-12-31T10:30:00", "2027-01-01T03:00"},
          {"30 0 1 1 *", "2026-02-05T17:45:00", "2027-01-01T00:30"},
          {"0 0 29 2 *", "2026-01-01T00:00:00", "2028-02-29T00:00"},
          {"0 9 * * 0", "2026-12-23T10:00:00", "2026-12-27T09:00"},
          {"0 9 * * 7", "2026-12-23T10:00:00", "2026-12-27T09:00"},
          {"0 9 13 * 5", "2026-12-23T10:00:00", "2026-12-25T09:00"},
          {"15,45 8-9 * * *", "2026-12-23T08:15:00", "2026-12-23T08:45"},
          {"15,45 8-9 * * *", "2026-12-23T09:45:00", "2026-12-24T08:15"},
          {"0 0 31 4 *", "2026-01-01T00:00:00", nil},
          {"0 0 30 2 *", "2026-01-01T00:00:00", nil}
        ] do
      assert {expression, want} == {expression, next(expression, from)}
    end

    # (a time before 1970, and now)
    assert next("0 0 * * *", "1969-12-31T12:00:00") == "1970-01-01T00:00"
    assert DateTime.compare(CronExpression.next_run_date("* * * * *"), DateTime.utc_now()) == :gt
    # What comes next is due, and nothing between is
    from = ~U[2026-02-27 23:58:00Z]
    cron = CronExpression.parse!("*/20 0,23 * * 1")
    at = CronExpression.next_run_date(cron, from)
    assert CronExpression.due?(cron, at)
    minutes = div(DateTime.diff(at, from), 60)
    refute Enum.any?(1..(minutes - 1), &CronExpression.due?(cron, DateTime.add(from, &1, :minute)))
  end

  test "an expression that can't be read says so" do
    for bad <- ["", "* * * *", "1-x * * * *", "x-1 * * * *", "5-1 * * * *", "60 * * * *", "* 24 * * *", "* * 0 * *", "* * * 13 *", "*/0 * * * *", "a * * * *", "1.5 * * * *", "1- * * * *"] do
      assert_raise ArgumentError, fn -> CronExpression.parse!(bad) end
      assert %{expression: ^bad} = task = Task.cron(Task.new("x", fn -> :ok end), bad)
      assert "" <> _ = Task.problem(task)
      assert Task.next_run_date(task) == nil
      assert "" <> _ = Schedule.problem(with_expression("x", bad)), bad
    end

    assert Schedule.problem(Task.new("x", fn -> :ok end)) == nil
    assert Schedule.problem(with_expression("x", :hourly)) == "Its expression isn't a text"
  end

  test "a time that can't be read keeps the app from nothing: the task never runs and says why" do
    t = Task.new("x", fn -> :ok end)

    for time <- ["25:99", "24:00", "7:60", "noon", "", "7", "07:3", "07:30:00", "07:30\n", "-1:30", nil, {7, 30}], set <- [&Task.daily_at(t, &1), &Task.weekly_on(t, 1, &1), &Task.monthly_on(t, 1, &1)] do
      assert Task.problem(set.(time)) =~ "isn't a time of the day (HH:MM, 00:00 to 23:59)", inspect(time)
      # (what comes after it changes nothing about that)
      assert Task.problem(Task.weekdays(set.(time))) =~ "isn't a time"
    end

    for bad <- [Task.hourly_at(t, 75), Task.weekly_on(t, 8), Task.monthly_on(t, 32), Task.monthly_on(t, nil), Task.hourly_at(t, [1]), Task.cron(t, :hourly), Task.cron(t, nil), Task.weekdays(Task.cron(t, "x"))], do: assert("" <> _ = Task.problem(bad))

    # A readable one later is the task's time
    assert %{expression: "30 7 * * *", problem: nil} = t |> Task.daily_at("noon") |> Task.daily_at("7:30")
    for {time, cron} <- [{"00:00", "0 0 * * 0"}, {"23:59", "59 23 * * 0"}, {"9:05", "5 9 * * 0"}], do: assert(%{expression: ^cron, problem: nil} = Task.weekly_on(t, 7, time))
    assert %{expression: "15 * * * *", problem: nil} = Task.hourly_at(t, 15)
    assert %{expression: "0 0 * * 1-5", problem: nil} = t |> Task.cron("@daily") |> Task.weekdays()

    me = self()
    task("bad time", fn -> send(me, :bad) end, &Task.daily_at(&1, "25:99"))
    task("fine", fn -> send(me, :fine) end)
    assert [{"bad time", "failed", "'25:99' isn't" <> _}, {"fine", "ran", nil}] = statuses(Schedule.run_due())
    assert_received :fine
    refute_received :bad
  end

  test "days: either of two that are given, both with a step" do
    due = fn expression, day -> CronExpression.due?(expression, DateTime.new!(day, ~T[03:00:00])) end
    # (2026-12-24 is a Thursday)
    for {expression, day, want} <- [
          {"0 3 */2 * *", ~D[2026-12-24], false},
          {"0 3 */2 * *", ~D[2026-12-25], true},
          {"0 3 * * */2", ~D[2026-12-24], true},
          {"0 3 * * */2", ~D[2026-12-23], false},
          {"0 3 */2 * 4", ~D[2026-12-24], false},
          {"0 3 */2 * 5", ~D[2026-12-25], true},
          {"0 3 24 * */2", ~D[2026-12-24], true},
          {"0 3 23 * */2", ~D[2026-12-23], false},
          {"0 3 1-31/2 * 4", ~D[2026-12-24], true},
          {"0 3 24 * 1", ~D[2026-12-24], true},
          {"0 3 24 * 1", ~D[2026-12-28], true},
          {"0 3 24 * 1", ~D[2026-12-29], false}
        ],
        do: assert({expression, day, want} == {expression, day, due.(expression, day)})
  end

  test "the next time is the first minute that is due, whatever the expression" do
    :rand.seed(:exsss, {1, 2, 3})
    pick = fn list -> Enum.random(list) end

    for _ <- 1..60 do
      expression = Enum.join([pick.(~w(* 7 */25 0,59 50-55)), pick.(~w(* 0 23 */11 8-10)), pick.(~w(* */2 1 31 28-31 */13)), pick.(~w(* 2 */5 12)), pick.(~w(* 0 7 */2 1-5 6))], " ")
      cron = CronExpression.parse!(expression)
      from = DateTime.add(~U[2026-01-01 00:00:30Z], pick.(0..(365 * 24 * 60)), :minute)
      first = %{DateTime.add(from, 1, :minute) | second: 0}
      found = first |> Stream.iterate(&DateTime.add(&1, 1, :minute)) |> Stream.take(20 * 24 * 60) |> Enum.find(&CronExpression.due?(cron, &1))
      next = CronExpression.next_run_date(cron, from)
      if found, do: assert({expression, from, found} == {expression, from, next}), else: assert(next == nil or DateTime.diff(next, from, :day) >= 19)
    end
  end

  # (an app that makes the task itself)
  defp with_expression(name, expression), do: %{Task.new(name, fn -> :ok end) | expression: expression}

  defp task(name, callback, configure \\ & &1), do: name |> Task.new(callback) |> configure.() |> Schedule.register()
  defp statuses(results), do: Enum.map(results, &{&1["name"], &1["status"], &1["error"]})

  test "a task that fails in any way is reported, and the others run" do
    me = self()
    task("raises", fn -> raise "no paper" end)
    task("throws", fn -> throw(:ball) end)
    task("exits", fn -> exit(:gone) end)
    task("killed", fn -> Process.exit(self(), :kill) end)
    task("silent", fn -> raise "" end)
    task("its process", fn ->
      spawn_link(fn -> exit(:crashed) end)
      Process.sleep(5000)
    end)

    task("condition", fn -> :ok end, &Task.when_cond(&1, fn -> raise "no database" end))
    task("condition 2", fn -> :ok end, &Task.when_cond(&1, fn -> throw(:x) end))
    Schedule.register(with_expression("bad", "1-x * * * *"))
    task("not now", fn -> send(me, :ran) end, &Task.when_cond(&1, fn -> false end))
    task("last", fn -> send(me, :last) end)
    results = Schedule.run_due()
    assert [{"raises", "failed", "no paper"}, {"throws", "failed", "" <> _}, {"exits", "failed", "" <> _}, {"killed", "failed", "" <> _}, {"silent", "failed", silent}, {"its process", "failed", "" <> _} | more] = statuses(results)
    assert is_binary(silent) and silent != ""
    assert [{"condition", "failed", "no database"}, {"condition 2", "failed", "" <> _}, {"bad", "failed", "Invalid cron range: 1-x"} | more] = more
    assert more == [{"last", "ran", nil}]
    assert_received :last
    refute_received :ran
    refute_received {:DOWN, _, _, _, _}
  end

  describe "without overlapping" do
    test "the second waits for its turn, and a lock that is too old is taken over", %{dir: dir} do
      me = self()
      slow = task("slow", fn ->
        send(me, {:slow, self()})
        receive do: (:go -> :ok)
      end, &Task.without_overlapping(&1, 60))
      assert slow.prevent_overlap
      run = fn -> Elixir.Task.async(fn -> Schedule.run_due(nil, dir) |> statuses() end) end
      first = run.()
      assert_receive {:slow, pid}, 5000
      assert [{"slow", "skipped_lock", nil}] == Elixir.Task.await(run.())

      # It took longer than its lock: another one runs, and the end of the first leaves that one's lock alone
      [lock] = Path.wildcard(Path.join(dir, "*.lock"))
      File.touch!(lock, System.os_time(:second) - 61)
      second = run.()
      assert_receive {:slow, pid2}, 5000
      send(pid, :go)
      assert [{"slow", "ran", nil}] == Elixir.Task.await(first)
      assert File.exists?(lock)
      assert [{"slow", "skipped_lock", nil}] == Elixir.Task.await(run.())
      send(pid2, :go)
      assert [{"slow", "ran", nil}] == Elixir.Task.await(second)
      assert File.ls!(dir) == []
    end

    test "of many at once over an old lock, one runs", %{dir: dir} do
      me = self()
      task("one", fn ->
        send(me, :ran)
        Process.sleep(300)
      end, &Task.without_overlapping(&1, 60))

      Schedule.run_due(nil, dir)
      assert_received :ran
      lock = Path.join(dir, Lyn.Dev.Activity.task_key("one") <> ".lock")
      File.write!(lock, "someone 1 x one\n")
      File.touch!(lock, System.os_time(:second) - 61)
      results = 1..8 |> Enum.map(fn _ -> Elixir.Task.async(fn -> Schedule.run_due(nil, dir) end) end) |> Elixir.Task.await_many() |> List.flatten()
      assert Enum.frequencies_by(results, & &1["status"]) == %{"ran" => 1, "skipped_lock" => 7}
      assert_received :ran
      refute_received :ran
      assert File.ls!(dir) == []
    end

    test "a task of the same name in another project isn't the same one", %{dir: dir} do
      me = self()
      folders = fn -> System.tmp_dir!() |> File.ls!() |> Enum.filter(&String.starts_with?(&1, "lyn-schedule-locks-")) end
      before = folders.()

      task("same", fn ->
        send(me, {:locks, folders.() -- before})
        Lyn.State.put_global(:project, :root, Path.join(dir, "other"))
        if Process.get(:inner) == nil, do: send(me, {:inner, Schedule.run_due() |> statuses()})
      end, &Task.without_overlapping/1)

      # (its first run starts the second one of "the other project", which starts no third)
      on_exit(fn -> for folder <- folders.() -- before, do: File.rm_rf!(Path.join(System.tmp_dir!(), folder)) end)
      Lyn.State.put_global(:project, :root, dir)
      assert [{"same", "ran", nil}] = statuses(Schedule.run_due())
      assert_received {:locks, [_]}
      assert_received {:locks, [_, _]}
      assert_received {:inner, [{"same", "ran", nil}]}
      assert_received {:inner, [{"same", "skipped_lock", nil}]}
    end

    test "the lock is free before the run shows as ended", %{dir: dir} do
      Activity.for_test(true)
      Activity.start(Lyn.Project.from_dir(dir))
      on_exit(fn -> Activity.for_test(false) end)
      me = self()
      slow = task("slow", fn -> Process.sleep(20) end, &Task.without_overlapping/1)
      Schedule.set_lock_dir(Path.join(dir, "locks"))
      runs = fn -> Activity.runs(Activity.dir(Lyn.Project.from_dir(dir)))[Activity.task_key("slow")] end

      # Whenever it is seen to have ended, it can run again
      watcher = spawn_link(fn ->
        see = fn see ->
          case runs.() do
            %{running: false} -> send(me, {:locks, Path.wildcard(Path.join(dir, "locks/*.lock"))})
            _ -> see.(see)
          end
        end

        see.(see)
      end)

      assert %{"status" => "ran"} = Schedule.run_now({"slow", slow})
      assert_receive {:locks, []}, 5000
      refute Process.alive?(watcher)
    end

    test "without a place for the lock it fails, and says so", %{dir: dir} do
      File.write!(Path.join(dir, "file"), "")
      task("x", fn -> flunk("ran") end, &Task.without_overlapping/1)
      assert [{"x", "failed", "Not run: its lock can't be made (" <> _}] = statuses(Schedule.run_due(nil, Path.join(dir, "file/locks")))
      # (a folder where the lock should be isn't a lock)
      File.mkdir_p!(Path.join(dir, Lyn.Dev.Activity.task_key("x") <> ".lock"))
      assert [{"x", status, _}] = statuses(Schedule.run_due(nil, dir))
      assert status in ["failed", "skipped_lock"]
    end
  end

  test "the commands say what failed", %{dir: dir} do
    File.write!(Path.join(dir, "lyn.json"), ~s({"bootstrap": "boot.exs"}))

    File.write!(Path.join(dir, "boot.exs"), """
    alias Lyn.Schedule
    alias Lyn.Schedule.Task
    Schedule.register(Task.new("fine", fn -> :ok end))
    Schedule.register(Task.new("broken", fn -> raise "no paper" end))
    Schedule.register(Task.cron(Task.new("never", fn -> :ok end), "0 0 30 2 *"))
    Schedule.register(%{Task.new("bad", fn -> :ok end) | expression: "99 * * * *"})
    """)

    said = fn arguments ->
      Lyn.State.reset_all()
      errors = capture_io(:stderr, fn -> send(self(), {:out, capture_io(fn -> send(self(), {:code, Lyn.Cli.Application.run(arguments)}) end)}) end)
      assert_received {:out, out}
      assert_received {:code, code}
      {code, out, errors}
    end

    assert {0, out, _} = said.(["schedule:list", dir])
    assert out =~ ~r/broken +next=20/
    assert out =~ ~r/never  next=never /
    assert out =~ ~r/bad  next=never \(/
    assert {1, out, _} = said.(["schedule:run", dir])
    assert out =~ ~r/\[OK\] fine/ and out =~ ~r/\[FAIL\] broken .*no paper/
    assert {0, _, errors} = said.(["schedule:work", dir, "--once"])
    assert errors =~ "[lyn-schedule] broken failed: no paper" and errors =~ "[lyn-schedule] bad never runs: "
    refute errors =~ "fine"
  end

  test "a job that exits, throws or is asked of a process that is gone fails like one that raises, and the worker goes on" do
    Db.connect("sqlite::memory:")
    me = self()
    Queue.register("raise", fn _, _ -> raise "no paper" end)
    Queue.register("throw", fn _, _ -> throw({:ball, 1}) end)
    Queue.register("exit", fn _, _ -> exit(:gone) end)
    Queue.register("call", fn %{"password" => password}, _ -> GenServer.call(:nobody_here, {:sign_in, password}) end)
    Queue.register("no clause", fn %{"password" => password}, _ -> String.to_integer(password, 99) end)
    Queue.register("fine", fn _, _ -> send(me, :fine) end)
    for name <- ["raise", "throw", "exit", "call", "no clause", "fine"], do: Queue.dispatch(name, %{"password" => "S3cr/et@1"}, max_attempts: 1)
    assert Queue.work("default", max_jobs: 6, stop_when_empty: true) == 6
    assert_received :fine
    failed = Map.new(Queue.failed(), &{&1["name"], &1})
    assert Enum.sort(Map.keys(failed)) == ["call", "exit", "no clause", "raise", "throw"]
    assert failed["raise"]["error_message"] =~ "no paper"
    assert failed["throw"]["error_message"] =~ "{:ball, 1}"
    assert failed["exit"]["error_message"] =~ ":gone"
    # (a stack has the arguments of the call that failed)
    for name <- ["no clause", "call"], do: refute("#{failed[name]["trace"]} #{failed[name]["error_message"]}" =~ "S3cr")
  end
end
