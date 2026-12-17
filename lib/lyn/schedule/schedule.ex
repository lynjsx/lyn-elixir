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
    dow_num = rem(Date.day_of_week(DateTime.to_date(at)), 7)

    day_match? =
      cond do
        cron.dom_star and cron.dow_star -> true
        cron.dom_star -> MapSet.member?(cron.dow, dow_num)
        cron.dow_star -> MapSet.member?(cron.dom, at.day)
        true -> MapSet.member?(cron.dom, at.day) or MapSet.member?(cron.dow, dow_num)
      end

    MapSet.member?(cron.min, at.minute) and
      MapSet.member?(cron.hour, at.hour) and
      MapSet.member?(cron.month, at.month) and
      day_match?
  end

  def due?(expr, at) when is_binary(expr) do
    dt = at || DateTime.utc_now()
    due?(parse!(expr), dt)
  end

  def next_run_date(expr_or_cron, from \\ nil) do
    cron = if is_binary(expr_or_cron), do: parse!(expr_or_cron), else: expr_or_cron
    start_dt = from || DateTime.utc_now()
    # Advance to next whole minute strictly after `from`
    base_unix = DateTime.to_unix(start_dt)
    next_min_unix = (div(base_unix, 60) + 1) * 60
    find_next(cron, next_min_unix, next_min_unix + 4 * 366 * 86_400)
  end

  defp find_next(_cron, cur, limit) when cur > limit do
    raise RuntimeError, "No matching cron run date found within 4 years"
  end

  defp find_next(cron, cur, limit) do
    dt = DateTime.from_unix!(cur)

    cond do
      not MapSet.member?(cron.month, dt.month) ->
        find_next(cron, cur + 86_400, limit)

      due?(cron, dt) ->
        dt

      true ->
        find_next(cron, cur + 60, limit)
    end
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
          case String.split(range_s, "-", parts: 2) do
            [a, b] ->
              {ai, ""} = Integer.parse(a)
              {bi, ""} = Integer.parse(b)
              if ai < min_v or bi > max_v or ai > bi, do: raise(ArgumentError, "Cron range out of bounds: #{part}")
              {ai, bi}

            _ ->
              raise ArgumentError, "Invalid cron range: #{part}"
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
  @moduledoc "Fluent scheduled task descriptor."

  alias Lyn.Schedule.CronExpression

  defstruct name: nil,
            expression: "* * * * *",
            description: "",
            callback: nil,
            when_conds: [],
            skip_conds: [],
            prevent_overlap: false,
            overlap_ttl: 600

  def new(name, callback) when is_function(callback, 0) do
    %__MODULE__{name: to_string(name), callback: callback}
  end

  def cron(%__MODULE__{} = t, expr) do
    _ = CronExpression.parse!(expr)
    %{t | expression: expr}
  end

  def every_minute(t), do: cron(t, "* * * * *")
  def every_five_minutes(t), do: cron(t, "*/5 * * * *")
  def every_ten_minutes(t), do: cron(t, "*/10 * * * *")
  def every_fifteen_minutes(t), do: cron(t, "*/15 * * * *")
  def every_thirty_minutes(t), do: cron(t, "*/30 * * * *")
  def hourly(t), do: cron(t, "0 * * * *")
  def hourly_at(t, min) when min in 0..59, do: cron(t, "#{min} * * * *")
  def daily(t), do: cron(t, "0 0 * * *")

  def daily_at(t, time) do
    {h, m} = parse_hhmm!(time)
    cron(t, "#{m} #{h} * * *")
  end

  def weekly(t), do: cron(t, "0 0 * * 0")

  def weekly_on(t, dow, time \\ "00:00") when dow in 0..7 do
    {h, m} = parse_hhmm!(time)
    cron(t, "#{m} #{h} * * #{rem(dow, 7)}")
  end

  def monthly(t), do: cron(t, "0 0 1 * *")

  def monthly_on(t, dom \\ 1, time \\ "00:00") when dom in 1..31 do
    {h, m} = parse_hhmm!(time)
    cron(t, "#{m} #{h} #{dom} * *")
  end

  def weekdays(%__MODULE__{expression: expr} = t), do: splice_dow(t, expr, "1-5")
  def weekends(%__MODULE__{expression: expr} = t), do: splice_dow(t, expr, "0,6")
  def name(%__MODULE__{} = t, n), do: %{t | name: to_string(n)}
  def description(%__MODULE__{} = t, d), do: %{t | description: to_string(d)}
  def when_cond(%__MODULE__{} = t, fun) when is_function(fun, 0), do: %{t | when_conds: t.when_conds ++ [fun]}
  def skip(%__MODULE__{} = t, fun) when is_function(fun, 0), do: %{t | skip_conds: t.skip_conds ++ [fun]}
  def without_overlapping(%__MODULE__{} = t, ttl \\ 600), do: %{t | prevent_overlap: true, overlap_ttl: ttl}

  def due?(%__MODULE__{} = t, at \\ nil) do
    dt = at || DateTime.utc_now()

    CronExpression.due?(t.expression, dt) and
      Enum.all?(t.when_conds, fn f -> f.() === true end) and
      not Enum.any?(t.skip_conds, fn f -> f.() === true end)
  end

  def next_run_date(%__MODULE__{expression: expr}, from \\ nil), do: CronExpression.next_run_date(expr, from)
  def execute(%__MODULE__{callback: cb}), do: cb.()

  defp splice_dow(t, expr, dow) do
    parts = String.split(CronExpression.parse!(expr).expression, " ")
    cron(t, Enum.join(Enum.take(parts, 4) ++ [dow], " "))
  end

  defp parse_hhmm!(time) do
    case String.split(to_string(time), ":", parts: 2) do
      [hs, ms] ->
        with {h, ""} <- Integer.parse(hs),
             {m, ""} <- Integer.parse(ms),
             true <- h in 0..23 and m in 0..59 do
          {h, m}
        else
          _ -> raise ArgumentError, "Invalid HH:MM time: #{inspect(time)}"
        end

      _ ->
        raise ArgumentError, "Invalid HH:MM time: #{inspect(time)}"
    end
  end
end

defmodule Lyn.Schedule do
  @moduledoc "Cron scheduler registry & overlap-locked due-task runner."

  alias Lyn.Queue
  alias Lyn.Schedule.Task
  alias Lyn.State

  @ns :schedule

  def call(callback, name \\ nil, configure_fn \\ nil) when is_function(callback, 0) do
    tasks = all()
    tname = name || "task-#{length(tasks) + 1}"
    task = Task.new(tname, callback)
    task = if is_function(configure_fn, 1), do: configure_fn.(task), else: task
    State.put_global(@ns, :tasks, tasks ++ [task])
    task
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

  def run_due(at \\ nil, lock_dir \\ nil) do
    dir = lock_dir || State.get_global(@ns, :lock_dir) || Path.join(System.tmp_dir!(), "lyn-schedule-locks")

    Enum.map(due(at), fn task ->
      t0 = System.monotonic_time(:microsecond)

      if task.prevent_overlap do
        run_with_lock(task, dir, t0)
      else
        execute_task(task, t0)
      end
    end)
  end

  defp run_with_lock(task, dir, t0) do
    File.mkdir_p!(dir)
    _ = File.chmod(dir, 0o700)
    hash = :crypto.hash(:sha, task.name) |> Base.encode16(case: :lower)
    lock_file = Path.join(dir, "#{hash}.lock")
    now = System.system_time(:second)

    stale? =
      case File.stat(lock_file) do
        {:ok, %{mtime: mtime}} ->
          age = now - (:calendar.datetime_to_gregorian_seconds(mtime) - 62_167_219_200)
          age > task.overlap_ttl

        _ ->
          false
      end

    if stale?, do: _ = File.rm(lock_file)

    case File.open(lock_file, [:write, :exclusive]) do
      {:ok, fd} ->
        IO.write(fd, "#{System.pid()} #{DateTime.utc_now() |> DateTime.to_iso8601()} #{task.name}\n")
        File.close(fd)

        try do
          execute_task(task, t0)
        after
          _ = File.rm(lock_file)
        end

      {:error, :eexist} ->
        %{"name" => task.name, "expression" => task.expression, "status" => "skipped_lock", "durationMs" => 0.0, "error" => nil}
    end
  end

  defp execute_task(task, t0) do
    try do
      Task.execute(task)
      dur = Float.round((System.monotonic_time(:microsecond) - t0) / 1000.0, 2)
      %{"name" => task.name, "expression" => task.expression, "status" => "ran", "durationMs" => dur, "error" => nil}
    rescue
      e ->
        dur = Float.round((System.monotonic_time(:microsecond) - t0) / 1000.0, 2)
        %{"name" => task.name, "expression" => task.expression, "status" => "failed", "durationMs" => dur, "error" => Exception.message(e)}
    end
  end

  def reset do
    State.clear_global(@ns)
    :ok
  end
end
