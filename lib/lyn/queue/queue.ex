defmodule Lyn.Queue.Job do
  @moduledoc "Snapshot of a claimed durable queue job."

  defstruct id: nil,
            queue: "default",
            name: nil,
            payload: %{},
            attempts: 0,
            max_attempts: 3,
            priority: 0,
            available_at: 0,
            reserved_at: nil,
            reserved_by: nil,
            unique_key: nil,
            last_error: nil,
            created_at: 0,
            connection: "default",
            owner: nil

  def from_row(row, conn \\ "default") do
    payload =
      case JSON.decode(row["payload"] || "{}") do
        {:ok, m} when is_map(m) -> m
        _ -> %{}
      end

    %__MODULE__{
      id: row["id"],
      queue: row["queue"] || "default",
      name: row["name"],
      payload: payload,
      attempts: row["attempts"] || 0,
      max_attempts: row["max_attempts"] || 3,
      priority: row["priority"] || 0,
      available_at: row["available_at"] || 0,
      reserved_at: row["reserved_at"],
      reserved_by: row["reserved_by"],
      unique_key: row["unique_key"],
      last_error: row["last_error"],
      created_at: row["created_at"] || 0,
      connection: conn,
      owner: row["owner"]
    }
  end

  @doc "Notes how far the job is, for pages that show it. A note that can't be written is logged: the job's work goes on."
  def progress(%__MODULE__{} = job, percent, message \\ nil, result \\ nil) do
    Lyn.Queue.noted("the progress of job #{job.id}", fn ->
      Lyn.Queue.extend_lease(job)
      Lyn.Queue.report_progress(job.id, percent, message, result, job.queue, job.name, job.connection)
    end)
  end

  def extend_lease(%__MODULE__{} = job), do: Lyn.Queue.extend_lease(job)
end

defmodule Lyn.Queue do
  @moduledoc """
  Database-backed durable job queue with atomic claiming, priority queues, delays,
  savepoint `unique_key` deduplication, crash-safe worker lease fencing, exponential backoff,
  dead-letter recovery, live-streamed `job_progress()`, and owner-scoped `job_guard()` (H-19).

  Each job runs in a process of its own: one that crashes, or is killed by something it started, is a failed job like any
  other, and the worker goes on with the next.
  """

  alias Lyn.Db
  alias Lyn.Db.{Query, Schema, Table}
  alias Lyn.Live
  alias Lyn.Queue.Job
  alias Lyn.Runtime.Failure
  alias Lyn.State
  require Logger

  @ns :queue
  @jobs_table "_lyn_jobs"
  @unique_table "_lyn_job_unique_keys"
  @failed_table "_lyn_failed_jobs"
  @progress_table "_lyn_job_progress"
  @max_payload_bytes 1_048_576
  # What pages read of a job that failed
  @failed "The job failed"

  # Jobs of Lyn's own, which every worker knows. An app may register another handler for them.
  @builtin_handlers %{"_lyn_mail_send" => &Lyn.Mail.Mailer.deliver_queued/2}

  # (looked for first, the last one of them: making what is there takes locks, and rights that the app's user may not have)
  def ensure_tables(connection \\ nil) do
    conn = connection || default_connection()
    if Schema.has_table?(@progress_table, conn), do: :ok, else: create_tables(conn)
  end

  defp create_tables(conn) do
    Schema.create(
      @jobs_table,
      fn t ->
        t
        |> Table.id()
        |> Table.string("queue", 64)
        |> Table.default("default")
        |> Table.string("name", 191)
        |> Table.text("payload")
        |> Table.integer("attempts")
        |> Table.default(0)
        |> Table.integer("max_attempts")
        |> Table.default(3)
        |> Table.integer("priority")
        |> Table.default(0)
        |> Table.integer("available_at")
        |> Table.integer("reserved_at")
        |> Table.nullable()
        |> Table.string("reserved_by", 120)
        |> Table.nullable()
        |> Table.string("unique_key", 191)
        |> Table.nullable()
        |> Table.text("last_error")
        |> Table.nullable()
        |> Table.integer("created_at")
        |> Table.string("owner", 191)
        |> Table.nullable()
        |> Table.index(["queue", "available_at", "reserved_at"])
        |> Table.index(["queue", "unique_key"])
      end,
      if_not_exists: true,
      connection: conn
    )

    Schema.create(
      @unique_table,
      fn t ->
        t
        |> Table.id()
        |> Table.string("queue", 64)
        |> Table.string("unique_key", 191)
        |> Table.integer("job_id")
        |> Table.integer("created_at")
        |> Table.unique(["queue", "unique_key"])
      end,
      if_not_exists: true,
      connection: conn
    )

    Schema.create(
      @failed_table,
      fn t ->
        t
        |> Table.id()
        |> Table.string("queue", 64)
        |> Table.default("default")
        |> Table.string("name", 191)
        |> Table.text("payload")
        |> Table.integer("attempts")
        |> Table.default(0)
        |> Table.string("exception_class", 191)
        |> Table.text("error_message")
        |> Table.text("trace")
        |> Table.nullable()
        |> Table.integer("failed_at")
        |> Table.index(["queue", "failed_at"])
      end,
      if_not_exists: true,
      connection: conn
    )

    Schema.create(
      @progress_table,
      fn t ->
        t
        |> Table.id()
        |> Table.integer("job_id")
        |> Table.unique_col()
        |> Table.string("queue", 64)
        |> Table.default("default")
        |> Table.string("name", 191)
        |> Table.string("status", 32)
        |> Table.default("pending")
        |> Table.integer("progress")
        |> Table.default(0)
        |> Table.text("message")
        |> Table.nullable()
        |> Table.text("result")
        |> Table.nullable()
        |> Table.text("error")
        |> Table.nullable()
        |> Table.integer("updated_at")
        |> Table.integer("expires_at")
        |> Table.string("owner", 191)
        |> Table.nullable()
        |> Table.index(["status", "updated_at"])
        |> Table.index(["expires_at"])
      end,
      if_not_exists: true,
      connection: conn
    )

    :ok
  end

  def initialized?(connection \\ nil) do
    conn = connection || default_connection()
    Db.has_connection?(conn) and Schema.has_table?(@jobs_table, conn)
  end

  def use_connection(conn), do: State.put_global(@ns, :connection, to_string(conn))
  def set_backoff_base(secs), do: State.put_global(@ns, :backoff_base, max(0, trunc(secs)))
  def set_progress_ttl(secs), do: State.put_global(@ns, :progress_ttl, max(1, trunc(secs)))

  def register(name, handler) when is_function(handler) do
    handlers = State.get_global(@ns, :handlers, %{})
    State.put_global(@ns, :handlers, Map.put(handlers, to_string(name), handler))
    :ok
  end

  def dispatch(job_name, payload \\ %{}, opts \\ []) do
    conn = Keyword.get(opts, :connection) || default_connection()
    queue = Keyword.get(opts, :queue, "default") |> to_string()
    delay = max(0, trunc(Keyword.get(opts, :delay, 0)))
    max_attempts = max(1, trunc(Keyword.get(opts, :max_attempts, 3)))
    unique_key = Keyword.get(opts, :unique_key)
    priority = trunc(Keyword.get(opts, :priority, 0))
    now = Keyword.get(opts, :now) || System.system_time(:second)
    owner = case Keyword.get(opts, :owner) do nil -> nil; o -> to_string(o) end

    json_payload = JSON.encode!(payload)

    if byte_size(json_payload) > @max_payload_bytes do
      raise ArgumentError, "Job payload exceeds maximum size (#{@max_payload_bytes} bytes)"
    end

    ensure_tables(conn)
    avail = now + delay

    Db.transaction(
      fn ->
        id =
          Db.table(@jobs_table, conn)
          |> Query.insert_get_id(%{
            "queue" => queue,
            "name" => to_string(job_name),
            "payload" => json_payload,
            "attempts" => 0,
            "max_attempts" => max_attempts,
            "priority" => priority,
            "available_at" => avail,
            "unique_key" => unique_key,
            "created_at" => now,
            "owner" => owner
          })
          |> String.to_integer()

        final_id =
          if is_binary(unique_key) and unique_key != "" do
            claim_unique_key(conn, queue, unique_key, id, now)
          else
            id
          end

        if final_id == id and owner != nil do
          ttl = State.get_global(@ns, :progress_ttl, 3600)

          Db.table(@progress_table, conn)
          |> Query.insert(%{
            "job_id" => id,
            "queue" => queue,
            "name" => to_string(job_name),
            "status" => "pending",
            "progress" => 0,
            "updated_at" => now,
            "expires_at" => avail + ttl,
            "owner" => owner
          })
        end

        final_id
      end,
      connection: conn
    )
  end

  defp claim_unique_key(conn, queue, ukey, new_id, now) do
    try do
      Db.transaction(
        fn ->
          Db.table(@unique_table, conn)
          |> Query.insert(%{"queue" => queue, "unique_key" => ukey, "job_id" => new_id, "created_at" => now})
        end,
        connection: conn
      )

      new_id
    rescue
      _e in Db.Error ->
        holder =
          Db.table(@unique_table, conn)
          |> Query.where("queue", queue)
          |> Query.where("unique_key", ukey)
          |> Query.first()

        holder_id = holder && holder["job_id"]
        live_holder = holder_id && Db.table(@jobs_table, conn) |> Query.find(holder_id)

        if live_holder do
          Db.table(@jobs_table, conn) |> Query.where("id", new_id) |> Query.delete()
          holder_id
        else
          # Orphaned unique key; reclaim
          Db.table(@unique_table, conn)
          |> Query.where("queue", queue)
          |> Query.where("unique_key", ukey)
          |> Query.update(%{"job_id" => new_id, "created_at" => now})

          new_id
        end
    end
  end

  def reserve(queue \\ "default", opts \\ []) do
    conn = Keyword.get(opts, :connection) || default_connection()
    worker_id = Keyword.get(opts, :worker_id) || "worker-#{System.pid()}-#{:erlang.phash2(self())}"
    lease = max(1, trunc(Keyword.get(opts, :lease_seconds, 60)))
    now = Keyword.get(opts, :now) || System.system_time(:second)
    stale_before = now - lease

    ensure_tables(conn)

    case Db.transaction(fn -> claim(queue, conn, worker_id, now, stale_before) end, connection: conn) do
      # (one that ended its worker each time: it would never be done, and nothing behind it either)
      {:used_up, job, _error} ->
        publish_state(job, %{"status" => "failed", "error" => @failed})
        reserve(queue, opts)

      job ->
        job
    end
  end

  defp claim(queue, conn, worker_id, now, stale_before) do
    row =
      Db.table(@jobs_table, conn)
      |> Query.where("queue", queue)
      |> Query.where("available_at", "<=", now)
      |> Query.where(fn q ->
        q |> Query.where_null("reserved_at") |> Query.or_where("reserved_at", "<=", stale_before)
      end)
      |> Query.order_by("priority", "DESC")
      |> Query.order_by("available_at", "ASC")
      |> Query.order_by("id", "ASC")
      |> Query.first()

    affected =
      if row do
        Db.statement(
          "UPDATE \"#{@jobs_table}\" SET \"reserved_at\" = ?, \"reserved_by\" = ?, \"attempts\" = \"attempts\" + 1 WHERE \"id\" = ? AND (\"reserved_at\" IS NULL OR \"reserved_at\" <= ?)",
          [now, worker_id, row["id"], stale_before],
          conn
        )
      end

    if affected == 1 do
      job = Db.table(@jobs_table, conn) |> Query.find(row["id"]) |> Job.from_row(conn)

      if job.attempts > job.max_attempts do
        error = "The worker ended each time it ran this job"
        move_to_failed(%{job | attempts: job.attempts - 1}, job.attempts, "Lyn.Queue.WorkerEnded", error, "", now)
        {:used_up, job, error}
      else
        job
      end
    end
  end

  def extend_lease(%Job{} = job, now \\ nil) do
    ts = now || System.system_time(:second)

    affected =
      Db.table(@jobs_table, job.connection)
      |> Query.where("id", job.id)
      |> Query.where("attempts", job.attempts)
      |> Query.where("reserved_by", job.reserved_by)
      |> Query.update(%{"reserved_at" => ts})

    affected == 1
  end

  def work_next(queue \\ "default", opts \\ []) do
    case reserve(queue, opts) do
      nil ->
        :empty

      %Job{} = job ->
        run_claimed_job(job, opts)
    end
  end

  def work(queues \\ "default", opts \\ []) do
    # (a list for names that may have a comma in them)
    q_list = if is_list(queues), do: queues, else: queues |> to_string() |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    sleep_ms = max(10, trunc(Keyword.get(opts, :sleep_ms, 250)))
    max_jobs = max(0, trunc(Keyword.get(opts, :max_jobs, 0)))
    stop_when_empty = !!Keyword.get(opts, :stop_when_empty, false)
    work_loop(q_list, opts, sleep_ms, max_jobs, stop_when_empty, 0)
  end

  defp work_loop(_qs, _opts, _sleep, max_jobs, _stop, processed) when max_jobs > 0 and processed >= max_jobs,
    do: processed

  defp work_loop(qs, opts, sleep_ms, max_jobs, stop_when_empty, processed) do
    found =
      Enum.find_value(qs, fn q ->
        case work_next(q, opts) do
          :empty -> nil
          status -> status
        end
      end)

    case found do
      nil ->
        if stop_when_empty do
          processed
        else
          Process.sleep(sleep_ms)
          work_loop(qs, opts, sleep_ms, max_jobs, stop_when_empty, processed)
        end

      _ ->
        work_loop(qs, opts, sleep_ms, max_jobs, stop_when_empty, processed + 1)
    end
  end

  defp run_claimed_job(%Job{} = job, opts) do
    # (within a transaction, as a test may have one open, in this process: it is this process's transaction)
    run = if Db.in_transaction?(job.connection), do: &caught/1, else: &in_own_process/1

    case run.(fn -> call_handler(job) end) do
      {:ok, result} ->
        # (outside of what can fail the job: its work is done, and mustn't be done again)
        finish_success(job, result, ended_at(opts))
        :processed

      {:error, kind, reason, stack} ->
        finish_failure(job, kind, reason, stack, ended_at(opts))
        :failed
    end
  end

  defp ended_at(opts), do: Keyword.get(opts, :now) || System.system_time(:second)

  defp call_handler(%Job{} = job) do
    handlers = State.get_global(@ns, :handlers, %{})

    handler =
      Map.get(handlers, job.name) || Map.get(@builtin_handlers, job.name) ||
        raise RuntimeError, "No queue handler registered for job '#{job.name}'"

    case :erlang.fun_info(handler, :arity) do
      {:arity, 2} -> handler.(job.payload, job)
      {:arity, 1} -> handler.(job.payload)
      _ -> handler.()
    end
  end

  defp caught(fun) do
    {:ok, fun.()}
  catch
    kind, reason -> {:error, kind, reason, __STACKTRACE__}
  end

  # A crash of what the job is linked to ends that process, not the worker. When the worker is stopped, the job is stopped too
  defp in_own_process(fun) do
    worker = self()
    callers = [worker | Process.get(:"$callers", [])]

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)
        job = self()

        spawn(fn ->
          both = {Process.monitor(worker), Process.monitor(job)}

          receive do
            {:DOWN, ref, :process, _, _} -> if ref == elem(both, 0), do: Process.exit(job, :kill)
          end
        end)

        exit({__MODULE__, caught(fun)})
      end)

    receive do
      {:DOWN, ^monitor, :process, ^pid, {__MODULE__, ended}} -> ended
      {:DOWN, ^monitor, :process, ^pid, reason} -> {:error, :exit, reason, []}
    end
  end

  defp finish_success(%Job{} = job, result, now) do
    Db.transaction(fn -> remove(job, job.attempts) end, connection: job.connection)
    written = encoded(result)

    noted("the end of job #{job.id}", fn ->
      updates = %{"status" => "completed", "progress" => 100, "updated_at" => now}
      note_progress(job, if(written, do: Map.put(updates, "result", written), else: updates))
    end)

    publish_state(job, %{"status" => "completed", "progress" => 100})
  end

  # What a job returns may be anything ({:ok, 1}): what JSON can't write isn't kept
  defp encoded(nil), do: nil

  defp encoded(result) do
    JSON.encode!(result)
  rescue
    _ -> nil
  end

  # Whether the job was still this worker's
  defp remove(%Job{} = job, attempts) do
    deleted =
      Db.table(@jobs_table, job.connection)
      |> Query.where("id", job.id)
      |> Query.where("attempts", attempts)
      |> Query.where("reserved_by", job.reserved_by)
      |> Query.delete()

    if deleted == 1 and job.unique_key do
      Db.table(@unique_table, job.connection)
      |> Query.where("queue", job.queue)
      |> Query.where("unique_key", job.unique_key)
      |> Query.delete()
    end

    deleted == 1
  end

  defp note_progress(%Job{} = job, values) do
    Db.table(@progress_table, job.connection) |> Query.where("job_id", job.id) |> Query.update(values)
  end

  defp move_to_failed(%Job{} = job, attempts, class, message, trace, now) do
    if remove(job, attempts) do
      Db.table(@failed_table, job.connection)
      |> Query.insert(%{
        "queue" => job.queue,
        "name" => job.name,
        "payload" => JSON.encode!(job.payload),
        "attempts" => job.attempts,
        "exception_class" => class,
        "error_message" => message,
        "trace" => trace,
        "failed_at" => now
      })

      note_progress(job, %{"status" => "failed", "error" => message, "updated_at" => now})
    end
  end

  defp finish_failure(%Job{} = job, kind, reason, stacktrace, now) do
    {err_class, err_msg} =
      case Failure.of(kind, reason, stacktrace) do
        %Failure{message: message} -> {"#{kind}", message}
        exception -> {inspect(exception.__struct__), Exception.message(exception)}
      end

    # (a stack holds the arguments of the call that failed, passwords too)
    trace = stacktrace |> Lyn.Dev.Mask.stack() |> Exception.format_stacktrace()

    if job.attempts < job.max_attempts do
      base = State.get_global(@ns, :backoff_base, 5)
      delay = if base > 0, do: min(3600, base * Bitwise.bsl(1, max(0, job.attempts - 1))), else: 0

      Db.table(@jobs_table, job.connection)
      |> Query.where("id", job.id)
      |> Query.where("attempts", job.attempts)
      |> Query.where("reserved_by", job.reserved_by)
      |> Query.update(%{
        "reserved_at" => nil,
        "reserved_by" => nil,
        "available_at" => now + delay,
        "last_error" => "#{err_class}: #{err_msg}"
      })

      noted("the failure of job #{job.id}", fn -> note_progress(job, %{"status" => "pending", "error" => err_msg, "updated_at" => now}) end)
      publish_state(job, %{"status" => "pending", "error" => @failed})
    else
      Db.transaction(fn -> move_to_failed(job, job.attempts, err_class, err_msg, trace, now) end, connection: job.connection)
      publish_state(job, %{"status" => "failed", "error" => @failed})
    end
  end

  defp publish_state(%Job{} = job, payload), do: Live.publish_for_write("job:#{job.id}", payload, "progress", job.connection)

  # For notes about a job, never its work: one that can't be written is logged
  @doc false
  def noted(what, fun) do
    fun.()
    :ok
  rescue
    e ->
      Logger.warning("[lyn] Queue: #{what} couldn't be written. #{Lyn.Dev.Mask.reason(e)}")
      :ok
  end

  def report_progress(job_id, percent, message \\ nil, result \\ nil, queue \\ "default", name \\ "", conn \\ nil, now \\ nil) do
    c = conn || default_connection()
    ts = now || System.system_time(:second)
    ttl = State.get_global(@ns, :progress_ttl, 3600)
    pct = min(100, max(0, trunc(percent)))
    res_json = encoded(result)

    ensure_tables(c)

    if Db.table(@progress_table, c) |> Query.where("job_id", job_id) |> Query.exists?() do
      updates = %{"status" => "running", "progress" => pct, "message" => message, "updated_at" => ts, "expires_at" => ts + ttl}
      updates = if res_json != nil, do: Map.put(updates, "result", res_json), else: updates
      Db.table(@progress_table, c) |> Query.where("job_id", job_id) |> Query.update(updates)
    else
      Db.table(@progress_table, c)
      |> Query.insert(%{
        "job_id" => job_id,
        "queue" => queue,
        "name" => name,
        "status" => "running",
        "progress" => pct,
        "message" => message,
        "result" => res_json,
        "updated_at" => ts,
        "expires_at" => ts + ttl
      })
    end

    Live.publish_for_write("job:#{job_id}", %{"status" => "running", "progress" => pct, "message" => message}, "progress", c)
  end

  @doc """
  How far a job is, for pages. `"error"` says only that it failed, while developing too: who asks isn't known here, and an
  exception may name hosts, paths and values. It is in Studio, `failed/2` and the log.
  """
  def progress(job_id, connection \\ nil) do
    c = connection || default_connection()

    if not initialized?(c) do
      nil
    else
      case Db.table(@progress_table, c) |> Query.where("job_id", job_id) |> Query.first() do
        nil ->
          case Db.table(@jobs_table, c) |> Query.find(job_id) do
            nil ->
              nil

            j ->
              %{
                "jobId" => j["id"],
                "queue" => j["queue"],
                "name" => j["name"],
                "status" => if(j["reserved_at"] != nil, do: "running", else: "pending"),
                "progress" => 0,
                "message" => nil,
                "result" => nil,
                "error" => j["last_error"] && @failed,
                "updatedAt" => j["reserved_at"] || j["created_at"]
              }
          end

        row ->
          %{
            "jobId" => row["job_id"],
            "queue" => row["queue"],
            "name" => row["name"],
            "status" => row["status"],
            "progress" => row["progress"],
            "message" => row["message"],
            "result" => row["result"] && (case JSON.decode(row["result"]) do {:ok, v} -> v; _ -> row["result"] end),
            "error" => row["error"] && @failed,
            "updatedAt" => row["updated_at"]
          }
      end
    end
  end

  def recent_progress(limit \\ 25, connection \\ nil) do
    c = connection || default_connection()

    if not initialized?(c) do
      []
    else
      Db.table(@progress_table, c)
      |> Query.order_by("updated_at", "DESC")
      |> Query.order_by("id", "DESC")
      |> Query.limit(limit)
      |> Query.get()
      |> Enum.map(fn row ->
        %{
          "jobId" => row["job_id"],
          "queue" => row["queue"],
          "name" => row["name"],
          "status" => row["status"],
          "progress" => row["progress"],
          "message" => row["message"],
          "result" => row["result"] && (case JSON.decode(row["result"]) do {:ok, v} -> v; _ -> row["result"] end),
          "error" => row["error"],
          "updatedAt" => row["updated_at"]
        }
      end)
    end
  end

  def stats(connection \\ nil, now \\ nil) do
    c = connection || default_connection()
    ts = now || System.system_time(:second)

    if not initialized?(c) do
      %{"pending" => 0, "delayed" => 0, "reserved" => 0, "failed" => 0, "queues" => %{}}
    else
      rows =
        Db.select(
          "SELECT \"queue\", COUNT(*) AS jobs, COUNT(\"reserved_at\") AS reserved," <>
            " SUM(CASE WHEN \"reserved_at\" IS NULL AND \"available_at\" > ? THEN 1 ELSE 0 END) AS delayed" <>
            " FROM \"#{@jobs_table}\" GROUP BY \"queue\"",
          [ts],
          c
        )

      total = fn key -> rows |> Enum.map(& &1[key]) |> Enum.sum() end

      %{
        "pending" => total.("jobs") - total.("reserved") - total.("delayed"),
        "delayed" => total.("delayed"),
        "reserved" => total.("reserved"),
        "failed" => Db.table(@failed_table, c) |> Query.count(),
        "queues" => Map.new(rows, &{&1["queue"] || "default", &1["jobs"]})
      }
    end
  end

  def list(queue \\ nil, limit \\ 50, connection \\ nil) do
    c = connection || default_connection()

    if not initialized?(c) do
      []
    else
      q = Db.table(@jobs_table, c)
      q = if queue, do: Query.where(q, "queue", queue), else: q
      q |> Query.order_by("priority", "DESC") |> Query.order_by("id", "ASC") |> Query.limit(limit) |> Query.get() |> Enum.map(&Job.from_row(&1, c))
    end
  end

  def failed(limit \\ 50, connection \\ nil) do
    c = connection || default_connection()

    if not initialized?(c) do
      []
    else
      Db.table(@failed_table, c) |> Query.order_by("failed_at", "DESC") |> Query.order_by("id", "DESC") |> Query.limit(limit) |> Query.get()
    end
  end

  def retry(failed_id, connection \\ nil, now \\ nil) do
    retry_failed(failed_id, connection, now) || raise(RuntimeError, "Failed job #{failed_id} not found")
  end

  @doc "Puts a failed job back into its queue and gives the new job's id, or nil when no failed job has this id (any more)."
  def retry_failed(failed_id, connection \\ nil, now \\ nil) do
    c = connection || default_connection()
    ts = now || System.system_time(:second)

    if initialized?(c) do
      # (inside the transaction: of two who ask at once, one finds it gone)
      Db.transaction(
        fn ->
          with %{} = row <- failed_row(failed_id, c) do
            payload = case JSON.decode(row["payload"] || "{}") do {:ok, m} -> m; _ -> %{} end
            new_id = dispatch(row["name"], payload, queue: row["queue"], connection: c, now: ts)
            Db.table(@failed_table, c) |> Query.where("id", row["id"]) |> Query.delete()
            new_id
          end
        end,
        connection: c
      )
    end
  end

  # Ids are compared as texts: the database would take "7.0" or 7.0 for 7
  defp failed_row(id, c) when is_integer(id) or is_binary(id) do
    if not String.contains?(to_string(id), <<0>>) do
      case Db.table(@failed_table, c) |> Query.where("id", id) |> Query.first() do
        %{"id" => found} = row -> if to_string(found) == to_string(id), do: row
        nil -> nil
      end
    end
  end

  defp failed_row(_, _), do: nil

  def retry_all(connection \\ nil) do
    c = connection || default_connection()
    failed(500, c) |> Enum.map(&retry_failed(&1["id"], c)) |> Enum.reject(&is_nil/1)
  end

  def forget(failed_id, connection \\ nil) do
    c = connection || default_connection()

    with true <- initialized?(c), %{"id" => id} <- failed_row(failed_id, c) do
      (Db.table(@failed_table, c) |> Query.where("id", id) |> Query.delete()) > 0
    else
      _ -> false
    end
  end

  def flush_failed(connection \\ nil) do
    c = connection || default_connection()
    if not initialized?(c), do: 0, else: Db.table(@failed_table, c) |> Query.delete()
  end

  def clear(queue \\ nil, connection \\ nil) do
    c = connection || default_connection()

    if not initialized?(c) do
      0
    else
      jq = Db.table(@jobs_table, c)
      uq = Db.table(@unique_table, c)
      jq = if queue, do: Query.where(jq, "queue", queue), else: jq
      uq = if queue, do: Query.where(uq, "queue", queue), else: uq
      Query.delete(uq)
      Query.delete(jq)
    end
  end

  @doc "H-19: Ownership check + Live channel guard for `job:{id}`."
  def owner_of(job_id, connection \\ nil) do
    c = connection || default_connection()

    if not initialized?(c) do
      nil
    else
      case Db.table(@progress_table, c) |> Query.where("job_id", job_id) |> Query.first() do
        %{"owner" => o} when is_binary(o) -> o
        _ ->
          case Db.table(@jobs_table, c) |> Query.find(job_id) do
            %{"owner" => o} when is_binary(o) -> o
            _ -> nil
          end
      end
    end
  end

  def is_owner?(job_id, user_id, connection \\ nil) do
    case {owner_of(job_id, connection), user_id} do
      {o, u} when is_binary(o) and u != nil ->
        us = to_string(u)
        byte_size(o) == byte_size(us) and :crypto.hash_equals(o, us)

      _ ->
        false
    end
  end

  def job_guard(user_key \\ "id", connection \\ nil) do
    fn user, id ->
      cond do
        not is_map(user) -> false
        not is_binary(id) or not Regex.match?(~r/^[1-9][0-9]{0,17}\z/, id) -> false
        true -> is_owner?(String.to_integer(id), Map.get(user, user_key), connection)
      end
    end
  end

  def reset do
    State.clear_global(@ns)
    :ok
  end

  @doc "The name of the database connection that jobs are kept in."
  def connection, do: State.get_global(@ns, :connection, "default")

  defp default_connection, do: connection()
end
