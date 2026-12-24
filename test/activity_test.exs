defmodule Lyn.ActivityTest do
  @moduledoc """
  What Studio keeps for its Activity tab, on the edges: when anything is kept at all, mails of every size and origin, and runs
  of tasks whose process is gone.
  """
  use ExUnit.Case, async: false

  import Bitwise
  import Lyn.Test.FullApp

  alias Lyn.Db.SqlitePort
  alias Lyn.Dev.{Activity, Mask}
  alias Lyn.Http.Server
  alias Lyn.Mail.{Mailer, Message}
  alias Lyn.{Queue, Schedule}
  alias Lyn.Schedule.Task

  setup do
    {root, app, client} = make(%{"lyn.json" => ~s({"database": "app.sqlite", "sources": {"ui": "Activity.Ui"}}), "ui/pages/index.lynx" => "def Index(), do: <p>Hi</p>\n"})
    on_exit(fn -> System.delete_env("LYN_ENV") end)
    Activity.for_test(true)
    Activity.start(app.project)
    Mailer.use_log(Path.join(root, "mail.log"))
    {:ok, root: root, app: app, project: app.project, client: client, dir: Activity.dir(app.project)}
  end

  defp messages(client), do: studio(client, "mail")["messages"]
  defp kept(dir), do: dir |> Path.join("mail/*") |> Path.wildcard() |> Enum.sort()
  defp mode(file), do: File.stat!(file).mode &&& 0o777

  defp note(subject, more \\ %{}) do
    Activity.add_mail(
      Map.merge(
        %{from: "app@x.example", reply_to: nil, to: ["ann@x.example"], cc: [], bcc: [], subject: subject, text: "hello", html: nil, headers: [], attachments: [], transport: "smtp", status: :sent, error: nil},
        Map.new(more)
      )
    )
  end

  defp message(subject \\ "Reset"), do: Message.make() |> Message.from("app@x.example") |> Message.to("ann@x.example") |> Message.subject(subject) |> Message.text("T")

  # The mail there is, as Studio shows it
  defp only(client, dir) do
    [%{"id" => id}] = messages(client)
    mail = studio(client, "mail/message?id=" <> id)
    Activity.clear_mails(dir)
    mail
  end

  defp until(fun, tries \\ 100)
  defp until(fun, 0), do: fun.()
  defp until(fun, tries), do: fun.() || (Process.sleep(50) && until(fun, tries - 1))

  describe "anything is kept" do
    test "only in development, where Studio is used, on this computer", %{client: client, project: project, dir: dir} do
      on = Path.join(dir, "on.json")
      {:ok, name} = :inet.gethostname()
      here = to_string(name)
      now = System.system_time(:second)
      say = fn machine, until -> File.write!(on, JSON.encode!(%{"machine" => machine, "until" => until})) end

      keeps = fn ->
        note("one")
        kept(dir) |> length() |> tap(fn _ -> Activity.clear_mails(dir) end)
      end

      assert keeps.() == 1
      assert {mode(dir), mode(on)} == {0o700, 0o600}

      # A test run, a folder copied from another computer, a time that is over (what was kept goes too)
      Activity.for_test(false)
      assert keeps.() == 0
      Activity.for_test(true)
      note("kept")
      say.("another-machine", now + 3600)
      note("copied")
      assert length(kept(dir)) == 1
      say.(here, now - 1)
      note("over")
      assert kept(dir) == []

      # A file that says nothing
      for text <- ["", "{", "[]", ~s({"machine": "#{here}"}), ~s({"machine": "#{here}", "until": "tomorrow"}), ~s({"machine": 7, "until": #{now + 60}})] do
        File.write!(on, text)
        assert {text, keeps.()} == {text, 0}
      end

      File.rm!(on)
      assert keeps.() == 0

      # Studio is used again: from now on, for 24 hours; and a page's many requests write it once
      Activity.renew(project)
      assert keeps.() == 1
      written = File.read!(on)
      assert abs(JSON.decode!(written)["until"] - now - 86_400) < 30
      %{inode: inode} = File.stat!(on)
      Activity.renew(project)
      assert File.stat!(on).inode == inode
      say.(here, now + 60)
      studio(client, "mail")
      assert JSON.decode!(File.read!(on))["until"] > now + 80_000
    end

    test "not in production, or for a project that this program doesn't serve", %{client: client, project: project, dir: dir} do
      note("kept")
      System.put_env("LYN_ENV", "production")
      assert Activity.keeping() == nil
      note("in production")
      Activity.renew(project)
      assert length(kept(dir)) == 1
      assert {403, "Lyn Studio is disabled in production"} = refused(client, :studio, "mail")
      System.delete_env("LYN_ENV")

      # What a test says of itself is enough
      Activity.for_test(false)
      for name <- ["test", "testing", "TEST"] do
        System.put_env("LYN_ENV", name)
        assert Activity.keeping() == nil
      end

      System.delete_env("LYN_ENV")
      Activity.for_test(true)
      File.rm!(Path.join(dir, "on.json"))
      Activity.keep_in(%{project | cache_dir: project.cache_dir <> "-other"})
      Activity.renew(project)
      refute File.exists?(Path.join(dir, "on.json"))
    end

    test "but never in the way of the mail: a folder that can't be written, that is a link, or a file", %{client: client, project: project, dir: dir} do
      sends = fn -> assert "" <> _ = Mailer.send(message()) end
      sends.()
      assert length(messages(client)) == 1
      File.rm_rf!(dir)
      elsewhere = dir <> "-elsewhere"
      File.mkdir!(elsewhere)
      File.ln_s!(elsewhere, dir)
      Activity.renew(project)
      sends.()
      assert {messages(client), File.ls!(elsewhere)} == {[], []}
      File.rm!(dir)
      File.write!(dir, "a file")
      Activity.start(project)
      sends.()
      assert messages(client) == []
      # Run now has no folder for its locks then, and does without
      assert {:ok, release} = Activity.once(dir, "key")
      assert release.() == :ok
      assert Activity.run_started("key") == nil
      assert Activity.run_ended(nil, {"ran", 1, nil}, []) == :ok
      File.rm!(dir)

      if System.cmd("id", ["-u"]) != {"0\n", 0} do
        parent = Path.dirname(dir)
        File.chmod!(parent, 0o500)
        on_exit(fn -> File.chmod(parent, 0o700) end)
        Activity.start(project)
        sends.()
        File.chmod!(parent, 0o700)
        refute File.exists?(dir)
      end
    end

    test "by the dev server, from its start", %{app: app, dir: dir} do
      File.rm_rf!(dir)
      {:ok, server} = Server.start(app, port: 0)
      Server.stop(server)
      assert %{"until" => _} = dir |> Path.join("on.json") |> File.read!() |> JSON.decode!()
      # ...and what was kept is still there for the next one
      note("before")
      {:ok, server} = Server.start(app, port: 0)
      Server.stop(server)
      assert length(kept(dir)) == 1
    end
  end

  describe "mails" do
    test "the newest 50, each only by its id, for this user alone", %{client: client, dir: dir} do
      assert messages(client) == []
      for n <- 1..60, do: note("mail #{n}")
      listed = messages(client)
      assert length(listed) == 50 and length(kept(dir)) == 50
      assert %{"subject" => "mail 60", "to" => ["ann@x.example"], "recipients" => 1, "status" => "sent", "error" => nil, "id" => id} = hd(listed)
      assert %{"subject" => "mail 11"} = List.last(listed)
      assert kept(dir) |> Enum.map(&mode/1) |> Enum.uniq() == [0o600]
      assert mode(Path.join(dir, "mail")) == 0o700
      assert %{"text" => "hello", "html" => nil, "cut" => false} = studio(client, "mail/message?id=" <> id)

      File.write!(Path.join(dir, "secret.json"), "{}")

      for bad <- ["../secret", "..%2Fsecret", "../../.env", "on", "%00", "*", id <> ".json", "0"] do
        assert {bad, {404, "This mail is no longer kept"}} == {bad, refused(client, :studio, "mail/message?id=" <> bad)}
      end

      for query <- ["", "?id=", "?id[]=1", "?id=%20"], do: assert({400, "An id is required"} == refused(client, :studio, "mail/message" <> query))
      assert %{"ok" => true} = studio(client, "mail/clear", %{})
      assert {messages(client), kept(dir)} == {[], []}
    end

    test "large, many and odd: what is kept is short and valid, and the mail itself isn't changed", %{client: client, dir: dir} do
      note("big", html: String.duplicate("é", 150 * 1024))
      assert %{"html" => html, "cut" => true, "text" => "hello"} = only(client, dir)
      assert byte_size(html) <= 256 * 1024 + 3 and String.ends_with?(html, "é…")

      # 12 MB that is no UTF-8, without holding it many times over
      large = %{from: nil, to: ["ann@x.example"], subject: <<255, "s">>, text: String.duplicate(<<255, 254, 0, ?a>>, 3 * 1024 * 1024), html: ""}
      limit = %{size: 6 * 1024 * 1024, kill: true, error_logger: false, include_shared_binaries: true}
      {pid, monitor} = :erlang.spawn_opt(fn -> exit({:made, note("x", large)}) end, [:monitor, max_heap_size: limit])
      assert_receive {:DOWN, ^monitor, :process, ^pid, {:made, :ok}}, 30_000
      assert %{"from" => nil, "subject" => subject, "text" => text, "html" => nil, "cut" => true} = only(client, dir)
      assert String.valid?(subject <> text)

      # More recipients, headers and files than are listed; long ones are cut
      note(String.duplicate("x", 5000),
        to: for(n <- 1..130, do: "p#{n}@x.example"),
        headers: for(n <- 1..130, do: {"X-#{n}", "v"}),
        attachments: for(n <- 1..130, do: %{name: "f#{n}", mime: "a/b", bytes: "content-of-the-file"})
      )

      file = dir |> kept() |> hd() |> File.read!()
      refute file =~ "content-of-the-file"
      mail = only(client, dir)
      assert {length(mail["to"]), mail["recipients"], length(mail["headers"]), length(mail["attachments"]), String.length(mail["subject"])} == {100, 130, 100, 100, 1001}
      assert %{"name" => "f1", "type" => "a/b", "bytes" => 19} = hd(mail["attachments"])

      # A failure: its reason, without the password; and one that says nothing
      note("f", status: :failed, error: "down: smtp://app:S3cr/et@1@mail.example")
      assert only(client, dir)["error"] == "down: smtp://#{Lyn.Dev.Redact.mask()}@mail.example"
      note("f", status: :failed, error: "")
      assert only(client, dir)["error"] == "The mail wasn't sent"
    end

    test "that aren't whole aren't mails, old ones go, and so does what a process left half written", %{client: client, dir: dir} do
      note("good")
      [good] = kept(dir)
      json = File.read!(good)
      odd = ["", "{", "[]", "{}", String.replace(json, ~s("sent"), ~s("maybe")), String.replace(json, ~s("cut":false), ~s("cut":0)), binary_part(json, 0, 40)]
      for {text, n} <- Enum.with_index(odd), do: File.write!(Path.join([dir, "mail", "99999999999999#{10 + n}-aaaaaaaa.json"]), text)
      File.ln_s!(good, Path.join([dir, "mail", "9999999999999999-bbbbbbbb.json"]))
      assert [%{"subject" => "good"}] = messages(client)

      Activity.clear_mails(dir)
      name = fn seconds -> String.pad_leading(to_string((System.system_time(:second) - seconds) * 1_000_000), 16, "0") <> "-aaaaaaaa.json" end
      [old, half, fresh] = files = for name <- [name.(86_500), "abc.tmp", "def.tmp"], do: Path.join([dir, "mail", name])
      for file <- files, do: File.write!(file, json)
      File.touch!(half, System.system_time(:second) - 120)
      assert messages(client) == []
      assert kept(dir) == [fresh]
      assert not File.exists?(old)

      # Two that need more room than there is: the newest stay
      Activity.clear_mails(dir)
      for n <- 1..20, do: note("#{n}", text: String.duplicate("t", 250 * 1024), html: String.duplicate("h", 250 * 1024))
      room = messages(client)
      assert length(room) in 11..19 and hd(room)["subject"] == "20"
    end

    test "of the app itself: by which transport, how they ended, and those of a worker", %{client: client} do
      Mailer.send(message())
      assert [%{"transport" => "log", "status" => "logged", "error" => nil}] = messages(client)

      # Nobody is there; the app gets the same error as without Studio
      Mailer.use_smtp(host: "127.0.0.1", port: 1, encryption: :none, username: "u", password: "S3cr/et@1")
      assert %RuntimeError{} = catch_error(Mailer.send(message()))
      assert [%{"transport" => "smtp", "status" => "failed", "error" => "" <> why}, _] = messages(client)
      refute why =~ "S3cr"

      # A message without anybody to send it to was handed to nobody
      assert catch_error(Message.make() |> Message.from("a@x.example") |> Message.subject("S") |> Mailer.send())
      assert length(messages(client)) == 2

      # By a worker, and twenty at once
      Mailer.use_log(nil, summary_only: true)
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        Mailer.queue(message("Queued"))
        assert Queue.work("mail", max_jobs: 1, stop_when_empty: true) == 1
        for pid <- for(_ <- 1..20, do: Elixir.Task.async(fn -> Mailer.send(message()) end)), do: Elixir.Task.await(pid, 20_000)
      end)

      assert messages(client) |> Enum.frequencies_by(& &1["subject"]) == %{"Queued" => 1, "Reset" => 22}

      # Tests have their own list
      Mailer.fake()
      Mailer.send(message("faked"))
      assert length(messages(client)) == 23
    end
  end

  describe "runs of tasks" do
    test "while one runs, after it, and when its process is gone", %{client: client, dir: dir} do
      Schedule.call(fn -> :ok end, "nightly", &(&1 |> Task.daily_at("03:00") |> Task.description("Cleans")))
      task = fn -> studio(client, "schedules")["tasks"] |> hd() end
      assert %{"id" => "0:nightly", "description" => "Cleans", "timezone" => "UTC", "problem" => nil, "running" => false, "lastRun" => nil} = task.()

      key = Activity.task_key("nightly")
      mark = Activity.run_started(key)
      assert %{^key => %{running: true, last: nil}} = Activity.runs(dir)
      assert %{"running" => true} = task.()
      assert mode(Path.join(dir, "runs")) == 0o700
      :ok = Activity.run_ended(mark, {"ran", 12.5, nil}, [key])
      assert %{"running" => false, "lastRun" => %{"status" => "ran", "durationMs" => 12.5, "error" => nil, "startedAt" => at}} = task.()
      assert abs(at - System.system_time(:second)) < 30

      # The process that ran it is gone: that is how it ended
      {pid, monitor} = spawn_monitor(fn -> Activity.run_started(key) && exit(:halfway) end)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :halfway}
      assert until(fn -> match?(%{"running" => false, "lastRun" => %{"error" => "The task's process ended before it finished", "status" => "failed", "durationMs" => nil}}, task.()) end)

      # The next run's end takes its file away; tasks that aren't there any more are forgotten
      :ok = Activity.run_ended(Activity.run_started(key), {"failed", 1, "why"}, [key])
      assert %{^key => %{last: %{"error" => "why"}}} = Activity.runs(dir)
      assert Path.wildcard(Path.join(dir, "runs/*.run")) == []
      other = Activity.task_key("other")
      :ok = Activity.run_ended(Activity.run_started(other), {"ran", 1, nil}, [other])
      assert [^other] = Map.keys(Activity.runs(dir))

      # A file that somebody damaged is as good as none
      for text <- ["{", "[]", ~s({"a": 1}), ~s({"a": {"at": "x", "status": "ran", "durationMs": 1, "error": null}}), ~s({"a": {"at": "1111111111111111-", "status": "failed", "durationMs": 1, "error": null}})] do
        File.write!(Path.join(dir, "schedule.json"), text)
        assert {text, %{}} == {text, Activity.runs(dir)}
      end

      # Another process has the list for a moment: the end is noted all the same
      me = self()

      holder =
        spawn_link(fn ->
          port = Port.open({:spawn_executable, SqlitePort.program()}, [:binary, :exit_status, args: ["--lock", Path.join(dir, "schedule.lock"), "0"]])
          receive do: ({^port, {:data, "1"}} -> send(me, :held))
          receive do: (:begin -> Process.sleep(200))
          Port.close(port)
        end)

      brief = Activity.run_started(key)
      assert_receive :held, 5000
      send(holder, :begin)
      :ok = Activity.run_ended(brief, {"ran", 1, nil}, [key])
      assert %{^key => %{last: %{"status" => "ran"}}} = Activity.runs(dir)
      File.rm!(Path.join(dir, "schedule.json"))

      # Another process holds the list for longer than this waits: the task isn't held up, and its end isn't noted
      port = Port.open({:spawn_executable, SqlitePort.program()}, [:binary, :exit_status, args: ["--lock", Path.join(dir, "schedule.lock"), "0"]])
      assert_receive {^port, {:data, "1"}}, 5000
      from = System.monotonic_time(:millisecond)
      :ok = Activity.run_ended(Activity.run_started(key), {"ran", 1, nil}, [key])
      assert System.monotonic_time(:millisecond) - from < 3000
      assert Activity.runs(dir) == %{}
      Port.close(port)

      # Once at a time, until it is given back
      assert {:ok, release} = Activity.once(dir, key)
      assert Activity.once(dir, key) == :busy
      assert {:ok, release2} = Activity.once(dir, other)
      release.()
      release2.()
      assert {:ok, release3} = Activity.once(dir, key)
      release3.()
      # (twice is no mistake)
      assert release3.() == :ok
    end

    test "one that can't be read, one that crashes and one that is killed: the others get their turn", %{client: client, root: root} do
      me = self()
      Schedule.set_lock_dir(Path.join(root, "locks"))
      Schedule.call(fn -> send(me, :a) end, "a", &%{&1 | expression: "* * * * */x"})
      Schedule.call(fn -> Process.exit(self(), :kill) end, "b", &Task.every_minute/1)
      Schedule.call(fn -> raise "password=S3cret" end, "c", &Task.every_minute/1)
      Schedule.call(fn -> :ok end, "when", &(&1 |> Task.every_minute() |> Task.when_cond(fn -> raise "app:S3cr/et@1@host" end)))
      Schedule.call(fn ->
        spawn_link(fn -> exit(:gone) end)
        Process.sleep(5000)
      end, "linked", &Task.every_minute/1)
      Schedule.call(fn -> throw(:tea) end, "thrown", &(&1 |> Task.every_minute() |> Task.without_overlapping()))
      Schedule.call(fn -> send(me, :last) end, "last", &Task.every_minute/1)

      results = Schedule.run_due()
      assert for(r <- results, do: {r["name"], r["status"]}) ==
               [{"a", "failed"}, {"b", "failed"}, {"c", "failed"}, {"when", "failed"}, {"linked", "failed"}, {"thrown", "failed"}, {"last", "ran"}]

      assert_received :last
      refute_received :a
      errors = Map.new(results, &{&1["name"], &1["error"]})
      assert %{"b" => "** (exit) :killed", "linked" => "** (exit) :gone", "thrown" => "** (throw) :tea", "last" => nil} = errors
      refute errors["c"] =~ "S3cret"
      refute errors["when"] =~ "S3cr"
      # The lock of the one that threw was given back
      assert File.ls!(Path.join(root, "locks")) == []

      tasks = Map.new(studio(client, "schedules")["tasks"], &{&1["name"], &1})
      assert %{"problem" => "" <> _, "nextRun" => nil, "lastRun" => nil} = tasks["a"]
      assert %{"lastRun" => %{"error" => "** (exit) :killed"}} = tasks["b"]
      assert %{"lastRun" => %{"status" => "ran"}} = tasks["last"]
      assert %{"lastRun" => nil} = tasks["when"]
    end

    test "a lock that ran out while its task went on belongs to the next run", %{root: root} do
      locks = Path.join(root, "locks")
      me = self()
      Schedule.set_lock_dir(locks)

      Schedule.call(
        fn ->
          [file] = Path.wildcard(Path.join(locks, "*.lock"))
          File.touch!(file, System.system_time(:second) - 1000)
          # (another process of the app takes it)
          send(me, {:ours, File.read!(file)})
          File.write!(file, "other 1 now t\n")
        end,
        "t",
        &(&1 |> Task.every_minute() |> Task.without_overlapping(600))
      )

      [task] = Schedule.keyed()
      assert %{"status" => "ran"} = Schedule.run_now(task)
      assert_received {:ours, ours}
      assert [file] = Path.wildcard(Path.join(locks, "*.lock"))
      assert File.read!(file) == "other 1 now t\n" and ours != "other 1 now t\n"
      # While somebody has it, nothing runs; when it is too old it is taken over
      assert %{"status" => "skipped_lock"} = Schedule.run_now(task)
      assert [%{"status" => "skipped_lock"}] = Schedule.run_due()
      File.touch!(file, System.system_time(:second) - 1000)
      assert %{"status" => "ran"} = Schedule.run_now(task)
      :ok = Schedule.release(%{"file" => file, "token" => "somebody"})
      assert File.exists?(file)
      :ok = Schedule.release(%{"file" => file, "token" => "other"})
      assert Path.wildcard(Path.join(locks, "*")) == []

      # A folder for locks that can't be one: that task fails, and says why
      File.write!(Path.join(root, "nowhere"), "")
      Schedule.set_lock_dir(Path.join(root, "nowhere"))
      assert %{"status" => "failed", "error" => "Not run: its lock can't be made (" <> _} = Schedule.run_now(task)
    end

    test "two tasks of the same name are two, and an id is of one place and name" do
      for n <- 1..2, do: Schedule.call(fn -> send(self(), n) end, "twin", &Task.every_minute/1)
      assert [{"twin", _}, {"twin" <> <<0, "1">>, _}] = Schedule.keyed()
      assert {"twin", _} = Schedule.find("0:twin")
      assert {<<"twin", 0, "1">>, _} = Schedule.find("1:twin")
      for id <- ["2:twin", "twin", "0:other", "0:", ":twin", "-1:twin"], do: assert({id, nil} == {id, Schedule.find(id)})
      assert Schedule.problem(%Task{expression: nil}) == "Its expression isn't a text"
    end
  end

  describe "the next minute of an expression" do
    test "is the one that the scheduler runs it in" do
      next = fn expression, from ->
        {:ok, from, 0} = DateTime.from_iso8601(from)
        with %DateTime{} = at <- Schedule.CronExpression.next_run_date(expression, from), do: DateTime.to_iso8601(at)
      end

      for {expression, from, want} <- [
            {"* * * * *", "2026-12-23T10:00:00Z", "2026-12-23T10:01:00Z"},
            {"* * * * *", "2026-12-23T10:00:59Z", "2026-12-23T10:01:00Z"},
            {"*/15 * * * *", "2026-12-23T10:59:00Z", "2026-12-23T11:00:00Z"},
            {"0 3 * * *", "2026-12-31T03:00:00Z", "2027-01-01T03:00:00Z"},
            {"30 3,5 * * *", "2026-12-31T03:30:00Z", "2026-12-31T05:30:00Z"},
            {"0 0 * * 7", "2026-12-23T00:00:00Z", "2026-12-27T00:00:00Z"},
            {"0 0 * * 0", "2026-12-23T00:00:00Z", "2026-12-27T00:00:00Z"},
            {"0 0 * * 5-7", "2026-12-26T00:00:00Z", "2026-12-27T00:00:00Z"},
            # The day of the month or the weekday, when both are given
            {"0 0 13 * 5", "2026-12-23T00:00:00Z", "2026-12-25T00:00:00Z"},
            {"0 0 29 2 *", "2026-12-23T00:00:00Z", "2028-02-29T00:00:00Z"},
            {"0 0 31 2 *", "2026-12-23T00:00:00Z", nil},
            {"@yearly", "2026-12-23T00:00:00Z", "2027-01-01T00:00:00Z"},
            {"@monthly", "2026-12-23T00:00:00Z", "2027-01-01T00:00:00Z"},
            {"@hourly", "2026-12-23T00:00:00Z", "2026-12-23T01:00:00Z"},
            # (the first hours of a month)
            {"30 2 1 * *", "2026-12-23T10:00:00Z", "2027-01-01T02:30:00Z"},
            {" 5  4 * * * ", "2026-12-23T00:00:00Z", "2026-12-23T04:05:00Z"}
          ] do
        assert {expression, from, want} == {expression, from, next.(expression, from)}

        if want do
          {:ok, at, 0} = DateTime.from_iso8601(want)
          assert Schedule.CronExpression.due?(expression, at), expression
          refute Schedule.CronExpression.due?(expression, DateTime.add(at, -1, :minute)) and expression != "* * * * *", expression
        end
      end

      for bad <- ["0 3 * *", "60 * * * *", "* * 0 * *", "* * * * 8", "5-3 * * * *", "1-x * * * *", "x-2 * * * *", ", * * * *", "* * * MON *", "*/0 * * * *", "*/x * * * *", "not a cron", ""] do
        assert {bad, true} == {bad, is_binary(Schedule.problem(%Task{expression: bad}))}
      end
    end
  end

  test "a message is cut where it is kept, not where it is shown" do
    assert String.length(Mask.message(String.duplicate("x", 5000))) == 1001
  end
end
