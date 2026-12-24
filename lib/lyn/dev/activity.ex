defmodule Lyn.Dev.Activity do
  @moduledoc """
  What Lyn Studio keeps itself so that its Activity tab has something to show: the last mails, and the last run of each
  scheduled task. In files in the cache folder (`.lyn-cache/studio`), because mail is mostly sent by `lynx queue:work` and
  tasks run in `lynx schedule:work`, which are other processes than the dev server.

  Mails hold sign-in and reset links and people's addresses, so nothing is kept unless all of this is so:

    * it isn't production;
    * this program was started by one of Lyn's own commands or serves Studio (`keep_in/1`), and it isn't a test run;
    * `on.json` says so, for this machine and a time that isn't over. The dev server writes it when it starts, and each
      request that Studio answers makes it last 24 hours from then. A process without `APP_ENV` can't tell where it is, and
      a folder copied to a server would go on collecting mail there.

  Keeping never changes what the app does: every failure here is silent, and no lock is waited for longer than half a second. Who
  holds a lock is known to the system (`priv/lyn_sqlite_port --lock`), which takes it back when the process is gone.
  """

  import Bitwise

  alias Lyn.Config.Env
  alias Lyn.Db.SqlitePort
  alias Lyn.Dev.Mask
  alias Lyn.Http.SafeJson
  alias Lyn.{Project, State}

  @ns :studio_activity
  @keep_seconds 86_400
  @max_mails 50
  @max_mail_bytes 8 * 1024 * 1024
  @max_body 256 * 1024
  @max_text 1000
  @max_items 100
  # (enough on a busy computer; a task isn't held up for longer)
  @lock_ms 500
  @died "The task's process ended before it finished"

  # --- Whether to keep anything -----------------------------------------------------------------------------------------

  @doc "Studio's folder of this project."
  def dir(%Project{} = project), do: Path.join(project.cache_dir, "studio")

  @doc "This program keeps mails and runs in the project's cache folder, as long as `keeping/0` finds that it may."
  def keep_in(%Project{} = project), do: State.put_global(@ns, :dir, dir(project))

  @doc "The dev server starts with Studio."
  def start(%Project{} = project) do
    keep_in(project)
    renew(project)
    _ = prune(dir(project))
    :ok
  end

  @doc "Studio is in use here, for the next 24 hours. (Not where only a test, or something else than a server, asks it.)"
  def renew(%Project{} = project) do
    dir = dir(project)

    if State.get_global(@ns, :dir) == dir and not test_run?() and not Env.is_production?() do
      until = now() + @keep_seconds
      machine = machine()

      case on(dir) do
        # (a page of Studio makes several requests)
        {^machine, known} when abs(known - until) < 60 -> :ok
        _ -> if folder(dir) == :ok, do: write(Path.join(dir, "on.json"), %{"machine" => machine, "until" => until})
      end
    end

    :ok
  end

  @doc "The folder to keep things in, or nil when nothing is kept (which includes: any more)."
  def keeping do
    dir = State.get_global(@ns, :dir)

    if dir != nil and not test_run?() and not Env.is_production?() do
      machine = machine()

      case on(dir) do
        {^machine, until} -> if until > now(), do: if(folder(dir) == :ok, do: dir), else: over(dir)
        _ -> nil
      end
    end
  end

  # Nobody looks at them any more
  defp over(dir) do
    clear_mails(dir)
    nil
  end

  @doc false
  # For tests: `true` makes a test run keep things as the app does
  def for_test(keep?), do: State.put_global(@ns, :for_test, keep?)

  defp test_run? do
    State.get_global(@ns, :for_test) != true and
      (Process.whereis(ExUnit.Server) != nil or String.downcase(to_string(Env.raw("LYN_ENV") || Env.raw("APP_ENV"))) in ["test", "testing"])
  end

  defp machine do
    {:ok, name} = :inet.gethostname()
    to_string(name)
  end

  defp on(dir) do
    case read(Path.join(dir, "on.json")) do
      %{"machine" => machine, "until" => until} when is_binary(machine) and is_integer(until) -> {machine, until}
      _ -> nil
    end
  end

  # --- Mails ------------------------------------------------------------------------------------------------------------

  @doc """
  Keeps a mail that was handed to a transport: a map with `from`, `reply_to`, `to`, `cc`, `bcc`, `subject`, `text`, `html`,
  `headers`, `attachments`, `transport`, `status` and `error`. It is cut and masked here. Nothing happens when this program
  keeps none.
  """
  def add_mail(mail) do
    if dir = keeping(), do: add_mail(dir, mail)
    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp add_mail(dir, mail) do
    folder = Path.join(dir, "mail")
    :ok = folder(folder)
    at = System.system_time(:microsecond)
    {text, text_cut?} = body(mail.text)
    {html, html_cut?} = body(mail.html)
    addresses = fn list -> list |> Enum.take(@max_items) |> Enum.map(&short/1) end

    :ok =
      write(Path.join(folder, stamp(at) <> ".json"), %{
        "sentAt" => div(at, 1_000_000),
        "from" => mail.from && short(mail.from),
        "replyTo" => mail.reply_to && short(mail.reply_to),
        "to" => addresses.(mail.to),
        "cc" => addresses.(mail.cc),
        "bcc" => addresses.(mail.bcc),
        "recipients" => length(mail.to) + length(mail.cc) + length(mail.bcc),
        "subject" => short(mail.subject),
        "transport" => short(mail.transport),
        "status" => to_string(mail.status),
        "error" => if(mail.status == :failed, do: with("" <- Mask.message(mail.error || ""), do: "The mail wasn't sent")),
        "text" => text,
        "html" => html,
        "cut" => text_cut? or html_cut?,
        "headers" => for({name, value} <- Enum.take(mail.headers, @max_items), do: %{"name" => short(name), "value" => short(value)}),
        "attachments" => for(file <- Enum.take(mail.attachments, @max_items), do: %{"name" => short(file.name), "type" => short(file.mime), "bytes" => byte_size(file.bytes)})
      })

    _ = prune(dir)
    :ok
  end

  defp body(none) when none in [nil, ""], do: {nil, false}
  defp body(text), do: Mask.start(text, @max_body)

  # At most 1,000 characters of a text of any size
  defp short(text) do
    {start, _} = text |> to_string() |> Mask.start(4 * @max_text)
    Mask.cut(start, @max_text)
  end

  @doc "The kept mails, newest first, after those that are too old are gone."
  def mails(dir) do
    for file <- prune(dir), mail = read(file), whole?(mail), do: Map.put(mail, "id", Path.basename(file, ".json"))
  end

  # One that this version wrote
  defp whole?(%{} = mail) do
    is_integer(mail["sentAt"]) and is_integer(mail["recipients"]) and is_boolean(mail["cut"]) and
      Enum.all?(~w(to cc bcc headers attachments), &is_list(mail[&1])) and
      Enum.all?(~w(subject transport), &is_binary(mail[&1])) and
      Enum.all?(~w(from replyTo error text html), &(is_map_key(mail, &1) and (is_binary(mail[&1]) or mail[&1] == nil))) and
      mail["status"] in ~w(sent logged failed)
  end

  defp whole?(_), do: false

  @doc "The mail with this id, or nil. (The id is compared with those there are: it is never a file's name.)"
  def mail(dir, id), do: Enum.find(mails(dir), &(&1["id"] == id))

  def clear_mails(dir) do
    folder = Path.join(dir, "mail")
    Enum.each(files(folder, ".json") ++ files(folder, ".tmp"), &File.rm/1)
  end

  # Deletes the mails that are too old or too many. The files that stay, newest first
  defp prune(dir) do
    folder = Path.join(dir, "mail")
    # (of a process that died while it wrote)
    for file <- files(folder, ".tmp"), {:ok, %{mtime: at}} <- [File.lstat(file, time: :posix)], now() - at > 60, do: File.rm(file)
    oldest = digits((now() - @keep_seconds) * 1_000_000)

    {kept, _, _} =
      folder
      |> files(".json")
      |> Enum.reverse()
      |> Enum.reduce({[], 0, 0}, fn file, {kept, count, bytes} ->
        size = with {:ok, %{size: size}} <- File.lstat(file), do: size, else: (_ -> 0)

        if count < @max_mails and bytes + size <= @max_mail_bytes and Path.basename(file) >= oldest do
          {[file | kept], count + 1, bytes + size}
        else
          _ = File.rm(file)
          {kept, count, bytes}
        end
      end)

    Enum.reverse(kept)
  end

  # --- Runs of scheduled tasks ------------------------------------------------------------------------------------------

  @doc "A task's name as a file's."
  def task_key(name), do: :sha |> :crypto.hash(name) |> Base.encode16(case: :lower)

  @doc """
  The lock of Run now for this task, so that a second one of the same task finds it `:busy`: `{:ok, release}`. Without a
  folder for locks, or the program that makes them, there is none to wait for.
  """
  def once(dir, key) do
    runs = Path.join(dir, "runs")

    if SqlitePort.program() != nil and folder(dir) == :ok and folder(runs) == :ok do
      case lock(["--lock", Path.join(runs, key <> ".lock"), "0"]) do
        {:ok, port} -> {:ok, fn -> unlock(port) end}
        :error -> :busy
      end
    else
      {:ok, fn -> :ok end}
    end
  end

  @doc "Notes that a task starts. Its file is locked until `run_ended/3`, or until this process is gone."
  def run_started(key) do
    with dir when dir != nil <- keeping(),
         runs = Path.join(dir, "runs"),
         :ok <- folder(runs),
         at = stamp(System.system_time(:microsecond)),
         file = Path.join(runs, "#{at}-#{key}.run"),
         {:ok, port} <- lock(["--mark", file]) do
      %{dir: dir, key: key, at: at, file: file, lock: port}
    else
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  @doc "...and how it ended: `{:ran | :failed, ms, error}`. `keys` are those of all tasks there are: others are forgotten."
  def run_ended(nil, _, _), do: :ok

  def run_ended(run, {status, ms, error}, keys) do
    try do
      remember(run.dir, %{run.key => %{"at" => run.at, "status" => to_string(status), "durationMs" => ms, "error" => error}}, keys)
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    unlock(run.lock)
    _ = File.rm(run.file)
    :ok
  end

  @doc "What is known of each task: `%{key => %{running: boolean, last: map | nil}}`. `:unknown` without the program for locks."
  def runs(dir) do
    if SqlitePort.program() == nil do
      :unknown
    else
      {going, dead, _} = marks(dir)

      known =
        for {key, run} <- newest(last_runs(dir), dead), into: %{} do
          at = run["at"] |> binary_part(0, 16) |> String.to_integer() |> div(1_000_000)
          {key, %{running: false, last: %{"startedAt" => at, "status" => run["status"], "durationMs" => run["durationMs"], "error" => run["error"]}}}
        end

      Enum.reduce(going, known, fn key, known -> Map.update(known, key, %{running: true, last: nil}, &%{&1 | running: true}) end)
    end
  end

  defp remember(dir, runs, keys) do
    # (without the lock the task isn't held up for this)
    with {:ok, port} <- lock(["--lock", Path.join(dir, "schedule.lock"), to_string(@lock_ms)]) do
      try do
        {_, dead, gone} = marks(dir)
        :ok = write(Path.join(dir, "schedule.json"), dir |> last_runs() |> newest(dead) |> newest(runs) |> Map.take(keys))
        Enum.each(gone, &File.rm/1)
      after
        unlock(port)
      end
    end
  end

  # schedule.json; what can't be read isn't there
  defp last_runs(dir) do
    with %{} = all <- read(Path.join(dir, "schedule.json")) do
      Map.filter(all, fn
        {_, %{"at" => at, "status" => status, "durationMs" => ms, "error" => error}} ->
          is_binary(at) and at =~ ~r/\A\d{16}-/ and (is_number(ms) or ms == nil) and
            ((status == "ran" and error == nil) or (status == "failed" and is_binary(error)))

        _ ->
          false
      end)
    else
      _ -> %{}
    end
  end

  # The files of runs that have no end yet: the tasks whose process still holds one, the last run of tasks whose process is
  # gone, and the files of those
  defp marks(dir) do
    files =
      for file <- files(Path.join(dir, "runs"), ".run"),
          [_, at, key] <- [Regex.run(~r/\A(\d{16}-[0-9a-f]{8})-([0-9a-f]{40})\.run\z/, Path.basename(file))],
          do: {file, at, key}

    states = if files == [], do: "", else: held(Enum.map(files, &elem(&1, 0)))

    files
    |> Enum.zip(to_charlist(states))
    |> Enum.reduce({[], %{}, []}, fn
      {{_, _, key}, ?h}, {going, dead, gone} ->
        {[key | going], dead, gone}

      {{file, at, key}, ?d}, {going, dead, gone} ->
        {going, newest(dead, %{key => %{"at" => at, "status" => "failed", "durationMs" => nil, "error" => @died}}), [file | gone]}

      _, all ->
        all
    end)
  end

  # Of each task the run that started last
  defp newest(runs, others), do: Map.merge(runs, others, fn _, a, b -> if a["at"] >= b["at"], do: a, else: b end)

  # --- Locks, with priv/lyn_sqlite_port ---------------------------------------------------------------------------------

  defp open(args), do: Port.open({:spawn_executable, SqlitePort.program()}, [:binary, :use_stdio, :exit_status, :hide, args: args])

  defp lock(args) do
    port = open(args)

    receive do
      {^port, {:data, "1"}} -> {:ok, port}
      {^port, _} -> close(port)
    after
      5000 -> close(port)
    end
  end

  # (waits until it is free again: the next one may ask right away)
  defp unlock(port) do
    try do
      Port.command(port, "x")

      receive do
        {^port, _} -> :ok
      after
        1000 -> :ok
      end
    rescue
      ArgumentError -> :ok
    end

    close(port)
    :ok
  end

  defp close(port) do
    try do
      Port.close(port)
    rescue
      ArgumentError -> :ok
    end

    forget(port)
  end

  defp forget(port) do
    receive do
      {^port, _} -> forget(port)
      {:EXIT, ^port, _} -> forget(port)
    after
      0 -> :error
    end
  end

  defp held(files), do: held(open(["--held" | files]), "")

  defp held(port, said) do
    receive do
      {^port, {:data, data}} ->
        held(port, said <> data)

      {^port, {:exit_status, _}} ->
        close(port)
        said
    after
      5000 ->
        close(port)
        ""
    end
  end

  # --- Files ------------------------------------------------------------------------------------------------------------

  # A folder that only this user can open, made when it isn't there. (Setting its mode fails for somebody else's.)
  defp folder(dir) do
    _ = File.mkdir_p(dir)

    with {:ok, %{type: :directory, mode: mode}} <- File.lstat(dir) do
      if (mode &&& 0o777) == 0o700, do: :ok, else: File.chmod(dir, 0o700)
    end
  end

  # A name that sorts by time: 16 digits of microseconds, and something that no other has
  defp stamp(us), do: digits(us) <> "-" <> random(4)
  defp digits(us), do: us |> Integer.to_string() |> String.pad_leading(16, "0")
  defp random(bytes), do: bytes |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
  defp now, do: System.system_time(:second)

  # The store's files in a folder with this ending, oldest first. ("cache" can be a folder where the app has a studio/ too)
  defp files(dir, ending) do
    case File.ls(dir) do
      {:ok, names} -> for name <- Enum.sort(names), String.ends_with?(name, ending), ending == ".tmp" or name =~ ~r/\A\d{16}-/, do: Path.join(dir, name)
      _ -> []
    end
  end

  # (a pipe or a link that somebody put there isn't read)
  defp read(file) do
    with {:ok, %{type: :regular}} <- File.lstat(file), {:ok, text} <- File.read(file), {:ok, value} <- JSON.decode(text), do: value, else: (_ -> nil)
  end

  # Written under another name first, so that nobody reads half of it. Only this user can read it from its first byte.
  defp write(file, value) do
    next = Path.join(Path.dirname(file), random(6) <> ".tmp")

    with :ok <- File.write(next, "", [:exclusive]), :ok <- File.chmod(next, 0o600), :ok <- File.write(next, SafeJson.encode(value)), :ok <- File.rename(next, file) do
      :ok
    else
      _ ->
        _ = File.rm(next)
        :error
    end
  end
end
