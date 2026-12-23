defmodule Lyn.Schedule.CronExpression do
  @moduledoc "Zero-dependency 5-field Vixie-cron expression parser & evaluator."

  @aliases %{
    "@yearly" => "0 0 1 1 *",
    "@annually" => "0 0 1 1 *",
    "@monthly" => "0 0 1 * *",
    "@weekly" => "0 0 * * 0",
    "@daily" => "0 0 * * *",
    "@midnight" => "0 0 * * *",
    "@hourly" => "0 * * * *",
    "@every_minute" => "* * * * *"
  }

  defstruct [:expression, :min, :hour, :dom, :month, :dow, :dom_star, :dow_star]

  def parse!(expr) when is_binary(expr) do
    trimmed = String.trim(expr)
    expanded = Map.get(@aliases, String.downcase(trimmed), trimmed)
    parts = String.split(expanded, ~r/\s+/, trim: true)

    if length(parts) != 5 do
      raise ArgumentError, "Cron expression must have 5 fields: #{inspect(expr)}"
    end

    [min_s, hour_s, dom_s, mon_s, dow_s] = parts

    %__MODULE__{
      expression: expanded,
      min: parse_field!(min_s, 0, 59, false),
      hour: parse_field!(hour_s, 0, 23, false),
      dom: parse_field!(dom_s, 1, 31, false),
      month: parse_field!(mon_s, 1, 12, false),
      dow: parse_field!(dow_s, 0, 7, true),
      dom_star: String.starts_with?(dom_s, "*"),
      dow_star: String.starts_with?(dow_s, "*")
    }
  end

  def due?(expr_or_cron, at \\ nil)

  def due?(%__MODULE__{} = cron, %DateTime{} = at) do
    MapSet.member?(cron.min, at.minute) and MapSet.member?(cron.hour, at.hour) and day_matches?(cron, DateTime.to_date(at))
  end

  def due?(expr, at) when is_binary(expr) do
    dt = at || DateTime.utc_now()
    due?(parse!(expr), dt)
  end

  # As in cron: the day of the month or the weekday when both are given, and both when one of them begins with `*` (`*/2` is a
  # restriction too)
  defp day_matches?(cron, date) do
    day = MapSet.member?(cron.dom, date.day)
    weekday = MapSet.member?(cron.dow, rem(Date.day_of_week(date), 7))
    MapSet.member?(cron.month, date.month) and if(cron.dom_star or cron.dow_star, do: day and weekday, else: day or weekday)
  end

  @doc "The first minute after `from` (now) that the expression matches, in UTC, or nil when there is none within four years."
  def next_run_date(expr_or_cron, from \\ nil) do
    cron = if is_binary(expr_or_cron), do: parse!(expr_or_cron), else: expr_or_cron
    from = from || DateTime.utc_now()
    first = DateTime.from_unix!((Integer.floor_div(DateTime.to_unix(from), 60) + 1) * 60)
    today = DateTime.to_date(first)

    # 29 February comes back within these
    Enum.find_value(0..(4 * 366), fn days ->
      date = Date.add(today, days)
      if day_matches?(cron, date), do: first_minute(cron, date, if(days == 0, do: {first.hour, first.minute}, else: {0, 0}))
    end)
  end

  defp first_minute(cron, date, from) do
    times = for hour <- Enum.sort(cron.hour), minute <- Enum.sort(cron.min), {hour, minute} >= from, do: {hour, minute}
    with [{hour, minute} | _] <- times, do: DateTime.new!(date, Time.new!(hour, minute, 0)), else: (_ -> nil)
  end

  defp parse_field!(field, min_v, max_v, is_dow) do
    field
    |> String.split(",")
    |> Enum.flat_map(&parse_part!(&1, min_v, max_v, is_dow))
    |> MapSet.new()
  end

  defp parse_part!(part, min_v, max_v, is_dow) do
    {range_s, step} =
      case String.split(part, "/", parts: 2) do
        [r] ->
          {r, 1}

        [r, s_str] ->
          case Integer.parse(s_str) do
            {s, ""} when s > 0 -> {r, s}
            _ -> raise ArgumentError, "Invalid cron step: #{inspect(part)}"
          end
      end

    {lo, hi} =
      cond do
        range_s == "*" ->
          {min_v, max_v}

        String.contains?(range_s, "-") ->
          with [a, b] <- String.split(range_s, "-", parts: 2), {ai, ""} <- Integer.parse(a), {bi, ""} <- Integer.parse(b) do
            if ai < min_v or bi > max_v or ai > bi, do: raise(ArgumentError, "Cron range out of bounds: #{part}")
            {ai, bi}
          else
            _ -> raise ArgumentError, "Invalid cron range: #{part}"
          end

        true ->
          case Integer.parse(range_s) do
            {n, ""} when n >= min_v and n <= max_v ->
              if String.contains?(part, "/"), do: {n, max_v}, else: {n, n}

            _ ->
              raise ArgumentError, "Cron value out of bounds: #{part}"
          end
      end

    lo
    |> Stream.iterate(&(&1 + step))
    |> Enum.take_while(&(&1 <= hi))
    |> Enum.map(fn v -> if is_dow and v == 7, do: 0, else: v end)
  end
end

defmodule Lyn.Schedule.Task do
  @moduledoc """
  One scheduled task: what it does, and when.

  A time that can't be read (`cron(t, "61 * * * *")`, `daily_at(t, "25:00")`) raises nothing, so that the app starts: the task
  keeps what is wrong with it, `problem/1`, and never runs. The scheduler reports it as failed, and the others run.
  """

  alias Lyn.Schedule.CronExpression

  defstruct name: nil,
            expression: "* * * * *",
            description: "",
            callback: nil,
            when_conds: [],
            skip_conds: [],
            prevent_overlap: false,
            overlap_ttl: 600,
            problem: nil

  def new(name, callback) when is_function(callback, 0) do
    %__MODULE__{name: text(name), callback: callback}
  end

  def cron(%__MODULE__{} = t, expr) do
    t = %{t | expression: if(is_binary(expr), do: String.replace_invalid(expr), else: inspect(expr)), problem: nil}
    if is_binary(expr), do: t, else: %{t | problem: "Its expression isn't a text"}
  end

  @doc "Why this task can't run: its time can't be read. Otherwise nil."
  def problem(%__MODULE__{problem: why}) when why != nil, do: why

  def problem(%__MODULE__{expression: expression}) when is_binary(expression) do
    CronExpression.parse!(expression)
    nil
  rescue
    e in ArgumentError -> Lyn.Dev.Mask.reason(e)
  end

  def problem(%__MODULE__{}), do: "Its expression isn't a text"

  def every_minute(t), do: cron(t, "* * * * *")
  def every_five_minutes(t), do: cron(t, "*/5 * * * *")
  def every_ten_minutes(t), do: cron(t, "*/10 * * * *")
  def every_fifteen_minutes(t), do: cron(t, "*/15 * * * *")
  def every_thirty_minutes(t), do: cron(t, "*/30 * * * *")
  def hourly(t), do: cron(t, "0 * * * *")
  def hourly_at(t, min), do: cron(t, "#{text(min)} * * * *")
  def daily(t), do: cron(t, "0 0 * * *")

  def daily_at(t, time), do: at(t, time, "* * *")

  def weekly(t), do: cron(t, "0 0 * * 0")

  def weekly_on(t, dow, time \\ "00:00"), do: at(t, time, "* * #{if(dow == 7, do: 0, else: text(dow))}")

  def monthly(t), do: cron(t, "0 0 1 * *")

  def monthly_on(t, dom \\ 1, time \\ "00:00"), do: at(t, time, "#{text(dom)} * *")

  def weekdays(%__MODULE__{expression: expr} = t), do: splice_dow(t, expr, "1-5")
  def weekends(%__MODULE__{expression: expr} = t), do: splice_dow(t, expr, "0,6")
  def name(%__MODULE__{} = t, n), do: %{t | name: text(n)}
  def description(%__MODULE__{} = t, d), do: %{t | description: text(d)}
  def when_cond(%__MODULE__{} = t, fun) when is_function(fun, 0), do: %{t | when_conds: t.when_conds ++ [fun]}
  def skip(%__MODULE__{} = t, fun) when is_function(fun, 0), do: %{t | skip_conds: t.skip_conds ++ [fun]}
  def without_overlapping(%__MODULE__{} = t, ttl \\ 600), do: %{t | prevent_overlap: true, overlap_ttl: ttl}

  def due?(%__MODULE__{} = t, at \\ nil) do
    dt = at || DateTime.utc_now()
    with "" <> why <- problem(t), do: raise(ArgumentError, why)

    CronExpression.due?(t.expression, dt) and
      Enum.all?(t.when_conds, fn f -> f.() === true end) and
      not Enum.any?(t.skip_conds, fn f -> f.() === true end)
  end

  @doc "The first minute after `from` (now) in which its time has come, or nil: also when that can't be read."
  def next_run_date(%__MODULE__{} = t, from \\ nil), do: if(problem(t) == nil, do: CronExpression.next_run_date(t.expression, from))
  def execute(%__MODULE__{callback: cb}), do: cb.()

  # (Studio sends a task's name to its page and gets it back)
  defp text(value) when is_binary(value) or is_atom(value) or is_number(value), do: value |> to_string() |> String.replace_invalid()
  defp text(value), do: inspect(value, limit: 10)

  defp splice_dow(t, expr, dow) do
    if problem(t) == nil,
      do: cron(t, Enum.join(Enum.take(String.split(CronExpression.parse!(expr).expression, ~r/\s+/), 4) ++ [dow], " ")),
      else: t
  end

  defp at(t, time, days) do
    with [_ | parts] <- Regex.run(~r/\A([0-9]{1,2}):([0-9]{2})\z/, text(time)),
         [hour, minute] when hour < 24 and minute < 60 <- Enum.map(parts, &String.to_integer/1) do
      cron(t, "#{minute} #{hour} #{days}")
    else
      _ -> %{t | problem: "'#{text(time)}' isn't a time of the day (HH:MM, 00:00 to 23:59)"}
    end
  end
end

defmodule Lyn.Schedule do
  @moduledoc """
  The app's scheduled tasks, and what runs those that are due, one after the other.

  Each runs in a process of its own: one that crashes, or is killed by something it started, ends neither the others nor the
  loop of `lynx schedule:work`. A task whose condition or lock fails is reported as failed, and the others get their turn.
  """

  alias Lyn.Dev.{Activity, Mask}
  alias Lyn.Queue
  alias Lyn.Project.RealPath
  alias Lyn.Schedule.Task
  alias Lyn.State

  @ns :schedule

  def call(callback, name \\ nil, configure_fn \\ nil) when is_function(callback, 0) do
    task = Task.new(name || "task-#{length(all()) + 1}", callback)
    register(if(is_function(configure_fn, 1), do: configure_fn.(task), else: task))
  end

  def job(handler, payload \\ %{}, opts \\ [], configure_fn \\ nil) do
    queue = Keyword.get(opts, :queue, "default")
    name = Keyword.get(opts, :name, "job:#{handler}")
    call(fn -> Queue.dispatch(handler, payload, queue: queue) end, name, configure_fn)
  end

  def register(%Task{} = task) do
    State.put_global(@ns, :tasks, all() ++ [task])
    task
  end

  def set_lock_dir(dir), do: State.put_global(@ns, :lock_dir, dir)
  def all, do: State.get_global(@ns, :tasks, [])
  def due(at \\ nil), do: Enum.filter(all(), &Task.due?(&1, at))

  @doc """
  Runs the tasks that are due, and says how each went: `%{"name", "expression", "status", "durationMs", "error"}`, with the
  status `ran`, `failed` or `skipped_lock` (it is still running).
  """
  def run_due(at \\ nil, lock_dir \\ nil) do
    at = at || DateTime.utc_now()

    Enum.flat_map(keyed(), fn {key, task} ->
      case due_now(task, at) do
        true -> [run(task, key, lock_dir)]
        false -> []
        {:error, why} -> [result(task, "failed", 0.0, why)]
      end
    end)
  end

  defp due_now(task, at) do
    Task.due?(task, at)
  rescue
    e -> {:error, Mask.reason(e)}
  catch
    kind, reason -> {:error, Mask.reason(kind, reason)}
  end

  # --- For Lyn Studio ---------------------------------------------------------------------------------------------------

  @doc "The tasks as registered, each with a text that names it: `{key, task}`. Names may be there twice."
  def keyed do
    {tasks, _} =
      Enum.map_reduce(all(), %{}, fn task, seen ->
        name = to_string(task.name)
        n = Map.get(seen, name, 0)
        {{if(n == 0, do: name, else: name <> <<0>> <> to_string(n)), task}, Map.put(seen, name, n + 1)}
      end)

    tasks
  end

  @doc "The task with this id (`0:clean-up`, its place and its name) and its key, or nil: also when another task is there by now."
  def find(id) do
    keyed() |> Enum.with_index() |> Enum.find_value(fn {{key, task}, i} -> if id(task, i) == id, do: {key, task} end)
  end

  @doc "What finds a task again: its place among the registered ones, and its name."
  def id(task, position), do: "#{position}:#{task.name}"

  @doc "Why the scheduler can't run a task: its time can't be read. Otherwise nil."
  defdelegate problem(task), to: Task

  @doc """
  One task now, whatever its time and conditions. It takes the same lock against overlapping as the scheduler; `locked` is
  called with it before the task starts, for `release/1`, when this process may not get there.
  """
  def run_now({key, %Task{} = task}, locked \\ fn _ -> :ok end), do: run(task, key, nil, locked)

  @doc "Gives back a lock that a run took, unless it has another owner by now."
  def release(%{"file" => file, "token" => token}) do
    with {:ok, held} <- File.read(file), true <- held |> String.split(" ") |> List.first() == token, do: File.rm(file)
    :ok
  end

  # --- Running one ------------------------------------------------------------------------------------------------------

  defp run(task, key, lock_dir, locked \\ fn _ -> :ok end) do
    case if(task.prevent_overlap, do: lock(task, lock_dir), else: :none) do
      :none ->
        task |> execute(key) |> ended(task)

      :held ->
        result(task, "skipped_lock", 0.0, nil)

      {:error, reason} ->
        result(task, "failed", 0.0, "Not run: its lock can't be made (#{reason})")

      lock ->
        run =
          try do
            _ = locked.(lock)
            execute(task, key)
          after
            release(lock)
          end

        # (only now: who sees that it has ended may start it again)
        ended(run, task)
    end
  end

  # A folder for each project: another app on this computer may have a task of the same name
  defp default_lock_dir do
    root = State.get_global(:project, :root) || File.cwd!()
    project = (RealPath.of(root) || root) |> Activity.task_key() |> binary_part(0, 16)
    Path.join(System.tmp_dir!(), "lyn-schedule-locks-#{project}")
  end

  # A file that isn't there yet. Its first word says whose it is: a run that took longer than its lock mustn't give back the
  # lock of the next one
  defp lock(task, lock_dir) do
    dir = lock_dir || State.get_global(@ns, :lock_dir) || default_lock_dir()
    file = Path.join(dir, Activity.task_key(to_string(task.name)) <> ".lock")
    token = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    content = "#{token} #{System.pid()} #{DateTime.utc_now() |> DateTime.to_iso8601()} #{task.name}\n"

    with :ok <- File.mkdir_p(dir) do
      _ = File.chmod(dir, 0o700)
      take(file, token, content, task.overlap_ttl, 3)
    end
  end

  defp take(file, token, content, ttl, tries) do
    with {:error, :eexist} <- File.write(file, content, [:exclusive]),
         true <- tries > 1 and out_of_date?(file, ttl),
         {:ok, old} <- File.read(file),
         true <- out_of_date?(file, ttl) do
      # Of two that find it so, one moves it away. Was it a new one by then, it is put back
      aside = "#{file}.#{token}"

      with :ok <- File.rename(file, aside) do
        if File.read(aside) != {:ok, old}, do: File.ln(aside, file)
        File.rm(aside)
      end

      take(file, token, content, ttl, tries - 1)
    else
      :ok -> %{"file" => file, "token" => token}
      {:error, reason} when reason not in [:eexist, :enoent] -> {:error, reason}
      _ -> :held
    end
  end

  defp out_of_date?(file, ttl) do
    case File.stat(file, time: :posix) do
      {:ok, %{mtime: at}} -> System.system_time(:second) - at > ttl
      _ -> false
    end
  end

  defp execute(task, key) do
    mark = Activity.run_started(Activity.task_key(key))
    from = System.monotonic_time(:microsecond)

    {pid, monitor} =
      spawn_monitor(fn ->
        exit(
          {__MODULE__,
           try do
             Task.execute(task)
             :ran
           rescue
             e -> {:failed, Mask.reason(e)}
           catch
             kind, reason -> {:failed, Mask.reason(kind, reason)}
           end}
        )
      end)

    ended =
      receive do
        {:DOWN, ^monitor, :process, ^pid, {__MODULE__, ended}} -> ended
        {:DOWN, ^monitor, :process, ^pid, reason} -> {:failed, Mask.reason(:exit, reason)}
      end

    ms = Float.round((System.monotonic_time(:microsecond) - from) / 1000, 2)

    {status, error} =
      case ended do
        :ran -> {"ran", nil}
        {:failed, ""} -> {"failed", "The task failed"}
        {:failed, why} -> {"failed", why}
      end

    {mark, status, ms, error}
  end

  defp ended({mark, status, ms, error}, task) do
    Activity.run_ended(mark, {status, ms, error}, for({key, _} <- keyed(), do: Activity.task_key(key)))
    result(task, status, ms, error)
  end

  defp result(task, status, ms, error), do: %{"name" => task.name, "expression" => task.expression, "status" => status, "durationMs" => ms, "error" => error}

  def reset do
    State.clear_global(@ns)
    :ok
  end
end
