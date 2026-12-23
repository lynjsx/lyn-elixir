defmodule Lyn.Dev.RunNow do
  @moduledoc """
  Runs one scheduled task for Lyn Studio's Run now, in an Erlang of its own (`Lyn.Dev.Child`) that starts the app as
  `lynx schedule:run` does. So a task that ends its program (`System.halt/1`), crashes or takes all memory doesn't take the
  server along; nobody is signed in there; a transaction it leaves open is rolled back; and it goes on when Studio stops
  waiting, or the page is closed, or the server is stopped.

  The process that waits for that program isn't the request's: it lives as long as the task, and gives what the task prints to
  the server's log.
  """

  alias Lyn.Compiler.CompileError
  alias Lyn.Dev.{Activity, Child, Mask}
  alias Lyn.Http.SafeJson
  alias Lyn.{Project, Schedule}

  # Milliseconds that Studio waits for the end of a task
  @wait 30_000
  @file_variable "LYN_RUN_NOW"
  @running "Not run: it is still running"
  @not_there "The task isn't there when the app is started for it: register it in the file that lyn.json names as \"bootstrap\""

  @doc """
  Runs the task with this id (`Lyn.Schedule.id/2`): `%{status: :ran | :failed | :skipped | :running, ms: number | nil, error:
  text | nil}`.
  """
  def run(%Project{} = project, id, wait \\ @wait) do
    # (an alias, so that an answer that comes later than this waits doesn't stay in the mailbox of a request's process)
    asker = Process.alias()
    # (not linked: the visitor may go away)
    {runner, monitor} = spawn_monitor(fn -> runner(project, id, asker) end)

    try do
      receive do
        {^asker, result} -> result
        {:DOWN, ^monitor, :process, ^runner, why} -> result(:failed, nil, Mask.reason(:exit, why))
      after
        wait -> :waited
      end
    after
      Process.unalias(asker)
      Process.demonitor(monitor, [:flush])
    end
    |> case do
      :waited ->
        # (it may have answered just now)
        receive do
          {^asker, result} -> result
        after
          0 -> result(:running, nil, nil)
        end

      result ->
        result
    end
  end

  defp result(status, ms, error), do: %{status: status, ms: ms, error: error}

  defp runner(project, id, asker) do
    # One at a time of each task in this server, without starting a program to find out. (The program takes a lock for the other
    # servers of this folder.) The name is free again when this process is gone
    name = {__MODULE__, project.root, id}

    answer =
      case :global.register_name(name, self()) do
        :no ->
          result(:skipped, nil, @running)

        :yes ->
          folder = own_folder()

          try do
            start(project, id, Path.join(folder, "run.json"))
          rescue
            e -> result(:failed, nil, Mask.reason(e))
          after
            File.rm_rf(folder)
            # (free before the answer is there: the next one may be asked for right away)
            :global.unregister_name(name)
          end
      end

    send(asker, {asker, answer})
  end

  # A new folder that only this user can read
  defp own_folder do
    folder = Path.join(System.tmp_dir!(), "lyn-run-now-#{Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)}")
    File.mkdir!(folder)
    File.chmod!(folder, 0o700)
    folder
  end

  defp start(project, id, file) do
    File.write!(file, SafeJson.encode(%{"config" => project.config_path, "root" => project.root, "task" => id}))
    otp = Child.root()
    paths = for path <- :code.get_path(), path != ~c".", full = path |> to_string() |> Path.expand(), not String.starts_with?(full, otp <> "/"), do: full

    port =
      Port.open({:spawn_executable, Child.program()}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :in,
        :use_stdio,
        :hide,
        args: ["-boot", "no_dot_erlang", "-noshell", "-noinput", "-pa"] ++ paths ++ ["-s", Atom.to_string(__MODULE__), "child"],
        env: Child.for_port([{@file_variable, file}, {"ERL_CRASH_DUMP_BYTES", "0"} | Child.environment()])
      ])

    code = follow(port, "")

    case with({:ok, text} <- File.read(file), {:ok, note} <- JSON.decode(text), do: note) do
      %{"status" => "ran", "ms" => ms} ->
        result(:ran, ms, nil)

      %{"status" => "failed", "ms" => ms, "error" => error} ->
        result(:failed, ms, error)

      %{"status" => "skipped"} ->
        result(:skipped, nil, @running)

      unfinished ->
        # (it can't give back its lock against overlapping itself: without this the task would be "still running" until the lock
        # is void)
        with %{"lock" => lock} <- unfinished, do: Schedule.release(lock)
        result(:failed, nil, "The task ended its process (exit code #{code})")
    end
  end

  # What the task prints is for the server's log, in whole lines
  defp follow(port, rest) do
    receive do
      {^port, {:data, data}} ->
        text = rest <> data

        case :binary.matches(text, "\n") do
          [] when byte_size(text) < 65_536 ->
            follow(port, text)

          [] ->
            log(text)
            follow(port, "")

          ends ->
            {at, 1} = List.last(ends)
            text |> binary_part(0, at) |> log()
            follow(port, text |> binary_part(at + 1, byte_size(text) - at - 1) |> :binary.copy())
        end

      {^port, {:exit_status, code}} ->
        if rest != "", do: log(rest)
        code
    end
  end

  defp log(text) do
    IO.puts(:user, String.replace_invalid(text))
  catch
    _, _ -> :ok
  end

  # --- In the other Erlang ----------------------------------------------------------------------------------------------

  @doc false
  def child do
    file = System.get_env(@file_variable)
    System.delete_env(@file_variable)

    # What is printed goes to the server, and nowhere once that is gone: the task goes on without it
    for {name, descriptor} <- [user: 1, standard_error: 2] do
      if Process.whereis(name), do: Process.unregister(name)
      Process.register(Child.printer(descriptor), name)
    end

    Process.group_leader(self(), Process.whereis(:user))
    {:ok, _} = Application.ensure_all_started(:elixir)
    note(file, file |> File.read!() |> JSON.decode!() |> outcome(file))
    :erlang.halt(0)
  end

  @doc false
  # What becomes of the task in the app that is in this folder
  def outcome(%{"root" => root, "task" => id} = asked, file) do
    {:ok, _} = Application.ensure_all_started(:lyn)
    project = if asked["config"], do: Project.from_config(asked["config"]), else: Project.from_dir(root)
    Project.run_bootstrap(project)
    Activity.keep_in(project)

    case Schedule.find(id) do
      nil -> failed(@not_there)
      {key, _} = task -> once(project, key, task, file)
    end
  rescue
    e in CompileError -> failed("The app doesn't compile: #{e.file}:#{e.line}: #{e.message}")
    e -> failed("The app doesn't start: #{Exception.message(e)}")
  catch
    kind, reason -> failed("The app doesn't start: #{Mask.reason(kind, reason)}")
  end

  defp once(project, key, task, file) do
    case Activity.once(Activity.dir(project), Activity.task_key(key)) do
      :busy ->
        %{"status" => "skipped"}

      {:ok, release} ->
        try do
          case Schedule.run_now(task, fn lock -> note(file, %{"lock" => lock}) end) do
            %{"status" => "skipped_lock"} -> %{"status" => "skipped"}
            %{"status" => status, "durationMs" => ms, "error" => error} -> %{"status" => status, "ms" => ms, "error" => error}
          end
        after
          release.()
        end
    end
  end

  defp failed(why), do: %{"status" => "failed", "ms" => nil, "error" => Mask.message(why)}

  # (written whole before it has its name: a program that is killed leaves the note before it)
  defp note(file, note) do
    # (when the server was stopped, the folder is gone)
    with :ok <- File.write(file <> ".new", SafeJson.encode(note)), do: File.rename(file <> ".new", file)
  end
end
