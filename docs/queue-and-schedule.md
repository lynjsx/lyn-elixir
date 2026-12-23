# Jobs and Schedules

## Jobs

A job is work that the visitor doesn't wait for: an export, a mail, a call to another service. It is a row in your database until a worker has done it, so it survives a restart.

Say what a job does in the bootstrap file:

```elixir
alias Lyn.Queue
alias Lyn.Queue.Job

Queue.register("export_orders", fn payload, job ->
  Job.progress(job, 10, "Reading orders")
  file = MyApp.Exports.orders(payload["month"])
  Job.progress(job, 90, "Almost there")
  %{"file" => file}
end)
```

Put one in the queue from anywhere:

```elixir
def start_export(month :: string) do
  dispatch("export_orders", %{"month" => month})
end
```

And start a worker next to the web server:

```bash
lynx queue:work
```

`dispatch` is `Lyn.Queue.dispatch`, and returns the job's id. The payload travels as JSON, so its keys arrive as strings. It may be 1 MB; pass ids, not files. The handler may take one argument if it
doesn't need the job.

A handler is found by name in the process that does the work. That is why it belongs in the bootstrap file, which both the server and the worker run.

### Options

```elixir
def remind(order_id :: integer) do
  dispatch("remind", %{"id" => order_id}, delay: 3600, unique_key: "remind:#{order_id}")
end
```

| Option | Default | Meaning |
| --- | --- | --- |
| `queue` | `"default"` | A name, so that workers can look after some jobs only |
| `delay` | `0` | Seconds to wait first |
| `max_attempts` | `3` | How often to try |
| `priority` | `0` | Higher goes first |
| `unique_key` | none | While a job with this key waits or runs, no second one is made: you get the first one's id |
| `owner` | none | The id of the user who may follow it, see [below](#show-progress) |

Inside a transaction, the job exists only if the transaction succeeds.

### When a job fails

An exception makes the job wait and try again: after 5 seconds, then 10, then 20, up to an hour. `Queue.set_backoff_base(30)` changes the first wait. After the last attempt it moves to the failed jobs:

```bash
lynx queue:status        # pending=0 delayed=1 reserved=0 failed=2
lynx queue:failed
lynx queue:retry 2       # or: lynx queue:retry all
```

Each job runs in a process of its own. One that crashes, also because of something it started, is a failed job like any other, and the worker goes on. A job whose
worker was stopped or killed in the middle of it is tried again, and moves to the failed jobs when that used up its attempts.

A worker holds a job for 60 seconds. When it doesn't finish or call `Job.progress` in that time, another worker may take the job and do it again. Raise the time with `--lease=600` for slow jobs, and write handlers
so that doing one twice does no harm.

### The worker

| Option of `lynx queue:work` | Default | |
| --- | --- | --- |
| `--queue=mail,default` | `default` | Which queues, the first one first |
| `--sleep=250` | `250` | Milliseconds to wait when there is nothing to do |
| `--lease=60` | `60` | Seconds that a job is held |
| `--max-jobs=500` | no limit | Stop after so many, and let your process manager start a fresh one |
| `--once`, `--stop-when-empty` | | Do one job, or all there are, and stop |

A worker does one job at a time. Start several for more. In a small app, or in production with your own [server script](getting-started.md#a-script-of-your-own), a process beside the server does as well:

```elixir
spawn_link(fn -> Lyn.Queue.work("mail,default") end)
```

After a change in your code, restart the workers.

## Show progress

Give the job an owner, declare the channel once, and follow it with `live()`:

```elixir
Lyn.Live.channel("job:{id}", Lyn.Queue.job_guard())
```

```elixir
# ui/pages/export.lynx
@auth
def begin_export() do
  dispatch("export_orders", %{"month" => "2026-12"}, owner: Auth.id())
end

@auth
def export_state(id :: integer) do
  if Queue.is_owner?(id, Auth.id()), do: job_progress(id)
end

def ExportJob(id) do
  job = live("job:#{id}", export_state(id))

  <section>
    <progress value={job["progress"]} max="100"></progress>
    <p>{job["status"]} {job["message"]}</p>
    {if job["status"] == "completed", do: <p>Ready: {job["result"]["file"]}</p>}
  </section>
end

@auth
def Export(job :: integer \\ 0) do
  <main>
    <StartExport />
    {if job > 0, do: <ExportJob id={job} />}
  </main>
end

def StartExport() do
  <button onClick={fn -> id = begin_export(); navigate("/export?job=#{id}") end}>Export</button>
end
```

`job_guard()` lets a user listen only to jobs whose `owner` is their id. A job without an owner can't be followed by anyone.

`job_progress(id)` gives a map, or `nil` for a job that isn't known any more:

| Key | |
| --- | --- |
| `status` | `"pending"`, `"running"`, `"completed"` or `"failed"` |
| `progress`, `message` | From `Job.progress(job, percent, message)` |
| `result` | What the handler returned, or `nil` when JSON can't write it |
| `error` | `The job failed`, or `nil`. The exception is in Studio, `Queue.failed/2` and the log. To tell people more, write it with `Job.progress` |

It doesn't check who asks, so check in your own function, as `export_state` does.

A note about progress never fails a job: one that can't be written is a warning in the log.

## Schedules

Register work that repeats in the bootstrap file. Times are in UTC:

```elixir
alias Lyn.Schedule
alias Lyn.Schedule.Task

Schedule.call(fn -> Lyn.Live.prune(3600) end, "prune-live", &Task.hourly/1)

Task.new("daily-report", fn -> MyApp.Reports.send_daily() end)
|> Task.daily_at("07:30")
|> Task.weekdays()
|> Task.without_overlapping()
|> Schedule.register()

Schedule.job("export_orders", %{"month" => "last"}, [name: "monthly-export"], fn t -> Task.cron(t, "0 3 1 * *") end)
```

Then run the scheduler, as a process that stays or from cron:

```bash
lynx schedule:work
```

```text
* * * * * cd /srv/my-app && /opt/lyn-elixir/bin/lynx schedule:run
```

`schedule:run` does what is due this minute and stops, with exit code 1 if something failed. Run only one scheduler: each one does all the work.

| How often | |
| --- | --- |
| `every_minute`, `every_five_minutes`, `every_ten_minutes`, `every_fifteen_minutes`, `every_thirty_minutes` | |
| `hourly`, `hourly_at(t, 15)` | |
| `daily`, `daily_at(t, "07:30")` | |
| `weekly`, `weekly_on(t, 1, "08:00")` | 0 is Sunday |
| `monthly`, `monthly_on(t, 15, "03:00")` | |
| `weekdays`, `weekends` | Only on those days. Call it after the time |
| `cron(t, "*/10 8-18 * * 1-5")` | Minute, hour, day, month, weekday: numbers, `*`, lists, ranges and steps |

| Condition | |
| --- | --- |
| `without_overlapping(t)` | Skips a run while the last one isn't done. After 10 minutes the lock is taken to be stale: `without_overlapping(t, 3600)` for slow work |
| `when_cond(t, fn -> ... end)`, `skip(t, fn -> ... end)` | Must return `true` to run, or to skip |
| `description(t, "...")` | Shown by `schedule:list` |

```bash
lynx schedule:list
```

```text
  0 * * * *        prune-live  next=2026-12-18T10:00:00Z
  30 7 * * 1-5     daily-report [no-overlap]  next=2026-12-18T07:30:00Z
```

When the time of a task can't be read, such as `61 * * * *` or `daily_at(t, "25:00")`, the app starts all the same. The task never runs: `schedule:list` and Studio show why, and the scheduler reports it as failed.

With both a day of the month and a weekday, either is enough: `0 9 13 * 5` is every 13th and every Friday. When one of the two starts with `*`, both have to fit, as in cron: `0 9 */2 * 5` is every Friday with an odd date.

The tasks of a minute run one after the other, so a slow one holds up the rest, and is over when it is: minutes that pass meanwhile are skipped. `Schedule.job` only puts a job in the queue, and a worker does it. A task that fails or crashes is reported, and the others run.

[Studio](studio.md#activity-what-the-app-does-when-nobody-looks) shows when each task runs next and how its last run went, and runs one at once.

## Common mistakes

| What you see | Why |
| --- | --- |
| `No queue handler registered for job 'export_orders'` | The worker's process doesn't know it. Register it in the bootstrap file, and restart the worker |
| A job is done twice | It took longer than its lease. Call `Job.progress` along the way, or raise `--lease` |
| Nothing happens | No worker runs, or it looks at another queue. `lynx queue:status` counts what is waiting |
| `Cron expression must have 5 fields` as the reason why a task never runs | Seconds aren't supported |
