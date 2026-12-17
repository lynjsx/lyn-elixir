# Background Queue, Progress & Cron Scheduler

## Background Jobs (`Lyn.Queue`)

SQLite-backed job queue with unique-key deduplication, lease fencing, exponential backoff, dead-letter table (`lyn_failed_jobs`), and real-time job progress reporting:

```elixir
# bootstrap.exs
Lyn.Queue.ensure_tables()

Lyn.Queue.register("payroll_export", fn payload, ctx ->
  Lyn.Queue.report_progress(ctx.id, 50, "Generating CSV")
  # ... do work ...
  :ok
end)
```

Dispatch & run:

```elixir
job_id = Lyn.Queue.dispatch("payroll_export", %{"period" => "2026-W12"}, unique_key: "pay:2026-W12")
```

CLI workers:

```bash
./bin/lynx queue:work
./bin/lynx queue:status
./bin/lynx queue:failed
./bin/lynx queue:retry all
```

## Cron Scheduler (`Lyn.Schedule`)

```elixir
alias Lyn.Schedule
alias Lyn.Schedule.Task

Task.new("nightly_cleanup", fn -> clean_temp_files() end)
|> Task.daily_at("02:30")
|> Task.without_overlapping()
|> Schedule.register()
```

Run via `./bin/lynx schedule:run` (from cron) or `./bin/lynx schedule:work` (daemon loop).
