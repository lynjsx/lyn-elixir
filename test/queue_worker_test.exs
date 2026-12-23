defmodule Lyn.QueueWorkerTest do
  @moduledoc "What a worker does with a job that takes its process down, can't be noted, or used up its attempts."
  use ExUnit.Case, async: false

  import ExUnit.{CaptureIO, CaptureLog}

  alias Lyn.{Db, Live, Queue}
  alias Lyn.Db.Query
  alias Lyn.Mail.{Mailer, Message}
  alias Lyn.Queue.Job
  alias Lyn.Test.DevApp

  setup do
    DevApp.reset()
    on_exit(&DevApp.reset/0)
    Db.connect("sqlite::memory:")
    Queue.set_backoff_base(0)
    :ok
  end

  defp crash(_, _), do: Task.async(fn -> raise "no paper" end) |> Task.await()
  defp work(opts \\ []), do: Queue.work("default", [stop_when_empty: true] ++ opts)

  # (what the crashed processes themselves write to the log)
  defp quiet(fun) do
    capture_log(fn -> send(self(), {:result, fun.()}) end)
    assert_received {:result, result}
    result
  end

  test "a job that loses a linked process fails, and the ones after it run" do
    me = self()
    Queue.register("crash", &crash/2)
    Queue.register("killed", fn _, _ -> Process.exit(self(), :kill) end)
    Queue.register("fine", fn _, _ -> send(me, {:fine, self()}) end)
    for name <- ["crash", "killed", "fine"], do: Queue.dispatch(name, %{}, max_attempts: 2)
    assert quiet(&work/0) == 5
    assert_received {:fine, pid}
    assert pid != me
    failed = Map.new(Queue.failed(), &{&1["name"], &1})
    assert %{"attempts" => 2, "exception_class" => "RuntimeError", "error_message" => "no paper"} = failed["crash"]
    assert %{"attempts" => 2, "error_message" => "exit: :killed"} = failed["killed"]
    assert Queue.stats()["pending"] == 0
  end

  test "the command goes on too, and ends well" do
    dir = DevApp.folder(%{"lyn.json" => ~s({"sources": {"ui": "Qw.Ui"}}), "ui/index.lynx" => "def Index(), do: <p>x</p>\n"})
    Queue.register("crash", &crash/2)
    Queue.register("fine", fn _ -> :ok end)
    Queue.dispatch("crash", %{}, max_attempts: 1)
    Queue.dispatch("fine")
    out = capture_io(fn -> assert quiet(fn -> Lyn.Cli.Application.run(["queue:work", "--stop-when-empty", "--config=#{dir}/lyn.json"]) end) == 0 end)
    assert out =~ "Processed 2 job(s)"
  end

  test "a job whose worker ended each time goes to the failed ones, and the next one runs" do
    me = self()
    Queue.register("fine", fn -> send(me, :fine) end)
    id = Queue.dispatch("ends the worker", %{"a" => 1}, max_attempts: 2, owner: 7, unique_key: "one")
    Queue.dispatch("fine")
    now = System.system_time(:second)
    # Two workers took it and never came back
    for n <- 1..2, do: assert(%Job{id: ^id, attempts: ^n} = Queue.reserve("default", now: now + n * 100))
    assert Queue.work_next("default", now: now + 300) == :processed
    assert_received :fine
    assert [%{"name" => "ends the worker", "attempts" => 2, "error_message" => "The worker ended each time it ran this job", "payload" => ~s({"a":1})}] = Queue.failed()
    # Pages read only that it failed, while developing too; Studio reads why
    assert %{"status" => "failed", "error" => "The job failed"} = Queue.progress(id)
    assert [%{"error" => "The worker ended" <> _}] = Queue.recent_progress()
    assert [%{"payload" => %{"status" => "failed"}}] = Live.since(["job:#{id}"], 0)["events"]
    # (its key is free)
    assert Queue.dispatch("ends the worker", %{}, unique_key: "one") != id
  end

  test "a stopped worker's job stops" do
    me = self()

    Queue.register("long", fn ->
      send(me, {:job, self()})
      Process.sleep(:infinity)
    end)

    Queue.dispatch("long")
    {worker, _} = spawn_monitor(fn -> Queue.work_next() end)
    assert_receive {:job, job}, 2000
    ref = Process.monitor(job)
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^ref, :process, ^job, :killed}, 2000
  end

  test "within a transaction the job uses it, and what it wrote is undone with it" do
    Db.statement("CREATE TABLE notes (text TEXT)")
    Queue.register("note", fn _ -> Db.transaction(fn -> Db.table("notes") |> Query.insert(%{"text" => "a"}) end) end)
    Queue.register("bad", fn _ -> throw(:ball) end)
    Queue.dispatch("note")
    Queue.dispatch("bad", %{}, max_attempts: 1)

    assert_raise RuntimeError, "undo", fn ->
      Db.transaction(fn ->
        assert work() == 2
        assert Db.table("notes") |> Query.count() == 1
        raise "undo"
      end)
    end

    assert Db.table("notes") |> Query.count() == 0
    assert Queue.stats()["pending"] == 2
  end

  describe "what is noted about a job" do
    test "a result that JSON can't write isn't kept, and the work isn't done again" do
      me = self()

      for result <- [{:ok, 1}, self(), <<255>>, %{a: {1}}] do
        Queue.register("work", fn _, job ->
          Job.progress(job, 50)
          Job.progress(job, 60, "with it", result)
          send(me, :worked)
          result
        end)

        id = Queue.dispatch("work")
        assert Queue.work_next() == :processed
        assert %{"status" => "completed", "progress" => 100} = Queue.progress(id)
        assert_received :worked
        assert Queue.work_next() == :empty
        refute_received :worked
      end

      assert Queue.failed() == []
      Queue.register("work", fn _, job -> Job.progress(job, 50) && %{"rows" => 3} end)
      id = Queue.dispatch("work")
      Queue.work_next()
      assert %{"result" => %{"rows" => 3}} = Queue.progress(id)
    end

    test "a mail that was sent isn't sent again when the note after it can't be written" do
      Mailer.fake()
      Queue.ensure_tables()
      Db.statement("CREATE TRIGGER full BEFORE UPDATE ON _lyn_job_progress WHEN NEW.progress = 100 BEGIN SELECT RAISE(ABORT, 'database or disk is full'); END")
      Message.make() |> Message.to("ada@example.com") |> Message.subject("Hi") |> Message.text("Hello") |> Mailer.queue()
      log = capture_log(fn -> assert Queue.work("mail", stop_when_empty: true) == 1 end)
      assert log =~ "the progress of job 1 couldn't be written. database or disk is full"
      assert log =~ "the end of job 1 couldn't be written"
      assert length(Mailer.sent()) == 1
      assert %{"pending" => 0, "failed" => 0} = Queue.stats()
    end

    test "nor is a job failed by an event that can't be sent" do
      redis = Lyn.Test.FakeRedis.start()
      Live.use_redis(redis.url)
      Lyn.Test.FakeRedis.stop(redis)
      Queue.register("work", fn _, job -> Job.progress(job, 50) end)
      Queue.dispatch("work")
      log = capture_log(fn -> assert Queue.work_next() == :processed end)
      assert log =~ "Can't connect to Redis"
    end
  end

  test "the tables are looked for, not made, when they are there" do
    Queue.register("work", fn -> :ok end)
    Queue.dispatch("work")
    Queue.work_next()
    Db.enable_query_log()
    Queue.dispatch("work")
    assert Queue.work_next() == :processed
    refute Enum.any?(Db.query_log(), &(inspect(&1) =~ "CREATE"))
  end
end
