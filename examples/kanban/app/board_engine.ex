defmodule Kanban.App.BoardEngine do
  @moduledoc """
  Core project management & Kanban domain engine:
  - Deterministic drag-and-drop column & intra-column position re-sequencing
  - WIP limit evaluation & sprint metrics
  - Durable Queue jobs: sprint capacity auto-balancer & CSV project export
  - Idempotent rich seed data across 3 projects, 6 team members, 5 sprints, and 26 tasks
  """

  alias Lyn.Auth
  alias Lyn.Db
  alias Lyn.Db.Query
  alias Lyn.Queue.Job
  alias Lyn.Storage

  @doc "The file that the log mailer writes to."
  def mail_log do
    case System.get_env("KANBAN_DATA_DIR") do
      d when is_binary(d) and d != "" -> Path.join(d, "mail.log")
      _ -> Path.expand("../storage/mail.log", __DIR__)
    end
  end

  def log_activity(project_id, task_id, actor, action, summary) do
    Db.table("activities")
    |> Query.insert(%{
      "project_id" => project_id,
      "task_id" => task_id,
      "actor_name" => to_string(actor),
      "action" => to_string(action),
      "summary" => to_string(summary),
      "created_at" => System.system_time(:second)
    })
  end

  def move_task(task_id, target_column_id, before_task_id, actor_name) do
    task = Db.table("tasks") |> Query.where("id", task_id) |> Query.first()
    if is_nil(task), do: raise(RuntimeError, "Task not found.")

    target_col = Db.table("columns") |> Query.where("id", target_column_id) |> Query.first()

    if is_nil(target_col) or to_int(target_col["project_id"]) != to_int(task["project_id"]) do
      raise Lyn.Runtime.RpcError, "Invalid target column for this project."
    end

    source_col_id = to_int(task["column_id"])
    project_id = to_int(task["project_id"])

    col_count =
      Db.transaction(fn ->
        now = System.system_time(:second)

        dest_ids =
          Db.table("tasks")
          |> Query.where("column_id", target_column_id)
          |> Query.order_by("position", "ASC")
          |> Query.order_by("id", "ASC")
          |> Query.get()
          |> Enum.map(&to_int(&1["id"]))
          |> Enum.reject(&(&1 == task_id))

        insert_at =
          if before_task_id > 0 and before_task_id != task_id do
            case Enum.find_index(dest_ids, &(&1 == before_task_id)) do
              nil -> length(dest_ids)
              idx -> idx
            end
          else
            length(dest_ids)
          end

        new_dest_ids = List.insert_at(dest_ids, insert_at, task_id)

        new_dest_ids
        |> Enum.with_index()
        |> Enum.each(fn {id, pos} ->
          update = %{"position" => (pos + 1) * 10}

          update =
            if id == task_id do
              Map.merge(update, %{"column_id" => target_column_id, "updated_at" => now})
            else
              update
            end

          Db.table("tasks") |> Query.where("id", id) |> Query.update(update)
        end)

        if source_col_id != target_column_id do
          Db.table("tasks")
          |> Query.where("column_id", source_col_id)
          |> Query.order_by("position", "ASC")
          |> Query.order_by("id", "ASC")
          |> Query.get()
          |> Enum.with_index()
          |> Enum.each(fn {r, pos} ->
            Db.table("tasks") |> Query.where("id", to_int(r["id"])) |> Query.update(%{"position" => (pos + 1) * 10})
          end)
        end

        length(new_dest_ids)
      end)

    verb = if source_col_id == target_column_id, do: "reordered", else: "moved"
    col_name = to_string(target_col["name"])

    log_activity(
      project_id,
      task_id,
      actor_name,
      "#{verb}_task",
      "#{String.capitalize(verb)} #{task["code"]} (#{task["title"]}) in #{col_name}"
    )

    wip_limit = to_int(target_col["wip_limit"])

    %{
      "moved" => true,
      "wipExceeded" => wip_limit > 0 and col_count > wip_limit,
      "wipLimit" => wip_limit,
      "columnCount" => col_count,
      "columnName" => col_name
    }
  end

  def run_auto_balance_job(payload, %Job{} = job) do
    project_id = to_int(payload["project_id"] || 1)
    actor = to_string(payload["actor"] || "Auto-Balancer")

    Job.progress(job, 10, "Loading sprint workload & member capacities...")
    users = Db.table("users") |> Query.order_by("id", "ASC") |> Query.get()

    active_sprint =
      Db.table("sprints")
      |> Query.where("project_id", project_id)
      |> Query.where("status", "active")
      |> Query.first()

    done_col_ids =
      Db.table("columns")
      |> Query.where("project_id", project_id)
      |> Query.where("is_done", 1)
      |> Query.get()
      |> Enum.map(&to_int(&1["id"]))
      |> MapSet.new()

    tasks = Db.table("tasks") |> Query.where("project_id", project_id) |> Query.order_by("id", "ASC") |> Query.get()

    init_load = Map.new(users, fn u -> {to_int(u["id"]), 0} end)
    cap = Map.new(users, fn u -> {to_int(u["id"]), max(1, to_int(u["capacity_pts"]))} end)
    names = Map.new(users, fn u -> {to_int(u["id"]), to_string(u["name"])} end)

    {load, unassigned} =
      Enum.reduce(tasks, {init_load, []}, fn t, {ld, un} ->
        if MapSet.member?(done_col_ids, to_int(t["column_id"])) do
          {ld, un}
        else
          aid = to_int(t["assignee_id"])

          if aid > 0 and Map.has_key?(ld, aid) do
            {Map.update!(ld, aid, &(&1 + to_int(t["story_points"]))), un}
          else
            {ld, un ++ [t]}
          end
        end
      end)

    rank = %{"urgent" => 0, "high" => 1, "medium" => 2, "low" => 3}
    unassigned = Enum.sort_by(unassigned, fn t -> Map.get(rank, t["priority"], 2) end)
    total = length(unassigned)

    if total == 0 do
      meta = %{"assigned" => 0, "projectId" => project_id, "summary" => "No unassigned tasks remaining."}
      Job.progress(job, 100, "All open tasks already have assignees.", meta)
      meta
    else
      {_final_load, assigned_count, assignments} =
        unassigned
        |> Enum.with_index()
        |> Enum.reduce({load, 0, []}, fn {t, i}, {ld, cnt, asgns} ->
          pct = 15 + round((i + 1) / total * 80)
          Job.progress(job, pct, "Balancing #{t["code"]} (#{t["story_points"]} pts)...")
          pts = to_int(t["story_points"])

          {best_uid, _ratio} =
            Enum.min_by(ld, fn {uid, cur_pts} -> (cur_pts + pts) / Map.fetch!(cap, uid) end, fn -> {nil, 0} end)

          if best_uid do
            upd = %{"assignee_id" => best_uid, "updated_at" => System.system_time(:second)}

            upd =
              if is_nil(t["sprint_id"]) and active_sprint != nil do
                Map.put(upd, "sprint_id", to_int(active_sprint["id"]))
              else
                upd
              end

            Db.table("tasks") |> Query.where("id", to_int(t["id"])) |> Query.update(upd)
            {Map.update!(ld, best_uid, &(&1 + pts)), cnt + 1, asgns ++ ["#{t["code"]} → #{names[best_uid]}"]}
          else
            {ld, cnt, asgns}
          end
        end)

      log_activity(
        project_id,
        nil,
        actor,
        "auto_balance",
        "Auto-balanced #{assigned_count} task(s): #{Enum.join(Enum.take(assignments, 4), ", ")}"
      )

      meta = %{
        "assigned" => assigned_count,
        "projectId" => project_id,
        "assignments" => assignments,
        "summary" => "Balanced #{assigned_count} unassigned task(s) across team capacity."
      }

      Job.progress(job, 100, "Assigned #{assigned_count} task(s) across team.", meta)
      meta
    end
  end

  def run_export_csv_job(payload, %Job{} = job) do
    project_id = to_int(payload["project_id"] || 1)
    actor = to_string(payload["actor"] || "System")
    proj = Db.table("projects") |> Query.where("id", project_id) |> Query.first()
    code = to_string((proj && proj["code"]) || "PROJ")

    Job.progress(job, 20, "Querying #{code} tasks & statuses...")

    cols =
      Db.table("columns")
      |> Query.where("project_id", project_id)
      |> Query.get()
      |> Map.new(&{to_int(&1["id"]), to_string(&1["name"])})

    users = Db.table("users") |> Query.get() |> Map.new(&{to_int(&1["id"]), to_string(&1["name"])})

    sprints =
      Db.table("sprints")
      |> Query.where("project_id", project_id)
      |> Query.get()
      |> Map.new(&{to_int(&1["id"]), to_string(&1["name"])})

    tasks =
      Db.table("tasks")
      |> Query.where("project_id", project_id)
      |> Query.order_by("column_id", "ASC")
      |> Query.order_by("position", "ASC")
      |> Query.get()

    Job.progress(job, 65, "Building CSV rows...")

    header = csv_line(["Code", "Title", "Column", "Sprint", "Type", "Priority", "Points", "Assignee", "Due Date", "Labels"])

    rows =
      Enum.map(tasks, fn t ->
        csv_line([
          t["code"],
          t["title"],
          Map.get(cols, to_int(t["column_id"]), "Unknown"),
          if(t["sprint_id"], do: Map.get(sprints, to_int(t["sprint_id"]), "Backlog"), else: "Backlog"),
          t["type"],
          t["priority"],
          t["story_points"],
          if(t["assignee_id"], do: Map.get(users, to_int(t["assignee_id"]), "Unassigned"), else: "Unassigned"),
          t["due_date"] || "",
          t["labels"] || ""
        ])
      end)

    csv = Enum.join([header | rows], "\n") <> "\n"
    rel_path = "exports/project_#{String.downcase(code)}_job_#{job.id}.csv"
    Storage.put(rel_path, csv, %{"Content-Type" => "text/csv"}, "local")

    log_activity(project_id, nil, actor, "export_csv", "Exported #{code} CSV report (#{length(tasks)} tasks)")

    meta = %{
      "projectCode" => code,
      "rows" => length(tasks),
      "storagePath" => rel_path,
      "downloadUrl" => "/api/exports/#{job.id}/download",
      "summary" => "Exported #{code} CSV (#{length(tasks)} tasks)."
    }

    Job.progress(job, 100, "Export ready for download.", meta)
    meta
  end

  def seed_if_empty do
    if Db.table("users") |> Query.count() > 0 do
      :ok
    else
      now = System.system_time(:second)
      today = Date.utc_today()
      d = fn days -> Date.add(today, days) |> Date.to_iso8601() end

      pw = Auth.hash("demo1234", iterations: 100_000)

      user_specs = [
        %{"name" => "Maya Lin", "email" => "maya@sprintflow.io", "role" => "admin", "title" => "VP of Engineering", "avatar_color" => "#6366f1", "capacity_pts" => 18},
        %{"name" => "Jordan Cruz", "email" => "jordan@sprintflow.io", "role" => "lead", "title" => "Staff Backend Eng", "avatar_color" => "#0ea5e9", "capacity_pts" => 24},
        %{"name" => "Aisha Patel", "email" => "aisha@sprintflow.io", "role" => "lead", "title" => "Design Systems Lead", "avatar_color" => "#ec4899", "capacity_pts" => 20},
        %{"name" => "Lucas Meyer", "email" => "lucas@sprintflow.io", "role" => "member", "title" => "Full-Stack Engineer", "avatar_color" => "#10b981", "capacity_pts" => 22},
        %{"name" => "Nadia Kim", "email" => "nadia@sprintflow.io", "role" => "member", "title" => "Platform & SRE", "avatar_color" => "#f59e0b", "capacity_pts" => 20},
        %{"name" => "Rafael Silva", "email" => "rafael@sprintflow.io", "role" => "member", "title" => "QA & Automation", "avatar_color" => "#8b5cf6", "capacity_pts" => 16}
      ]

      uid =
        Map.new(user_specs, fn u ->
          id = Db.table("users") |> Query.insert_get_id(Map.put(u, "password_hash", pw)) |> String.to_integer()
          {u["email"], id}
        end)

      p_sfl =
        Db.table("projects")
        |> Query.insert_get_id(%{
          "code" => "SFL",
          "name" => "SprintFlow Core",
          "description" => "Core web platform, Kanban board, realtime sync, and billing workflows.",
          "color" => "#6366f1",
          "lead_id" => uid["maya@sprintflow.io"],
          "next_seq" => 117,
          "created_at" => now - 86_400 * 30
        })
        |> String.to_integer()

      p_api =
        Db.table("projects")
        |> Query.insert_get_id(%{
          "code" => "API",
          "name" => "Realtime API & Edge",
          "description" => "High-throughput Redis/Mercure pub-sub gateway, OAuth PKCE, and webhook workers.",
          "color" => "#0ea5e9",
          "lead_id" => uid["jordan@sprintflow.io"],
          "next_seq" => 209,
          "created_at" => now - 86_400 * 20
        })
        |> String.to_integer()

      p_mob =
        Db.table("projects")
        |> Query.insert_get_id(%{
          "code" => "MOB",
          "name" => "Mobile Companion",
          "description" => "Offline-first PWA, push notifications, and quick sprint triage.",
          "color" => "#10b981",
          "lead_id" => uid["aisha@sprintflow.io"],
          "next_seq" => 305,
          "created_at" => now - 86_400 * 10
        })
        |> String.to_integer()

      mk_cols = fn pid ->
        defs = [
          %{"slug" => "backlog", "name" => "Backlog", "color" => "#64748b", "wip_limit" => 0, "position" => 10, "is_done" => 0},
          %{"slug" => "todo", "name" => "Ready", "color" => "#3b82f6", "wip_limit" => 5, "position" => 20, "is_done" => 0},
          %{"slug" => "in_progress", "name" => "In Progress", "color" => "#f59e0b", "wip_limit" => 3, "position" => 30, "is_done" => 0},
          %{"slug" => "review", "name" => "In Review", "color" => "#8b5cf6", "wip_limit" => 3, "position" => 40, "is_done" => 0},
          %{"slug" => "done", "name" => "Done", "color" => "#10b981", "wip_limit" => 0, "position" => 50, "is_done" => 1}
        ]

        Map.new(defs, fn c ->
          id = Db.table("columns") |> Query.insert_get_id(Map.put(c, "project_id", pid)) |> String.to_integer()
          {c["slug"], id}
        end)
      end

      c_sfl = mk_cols.(p_sfl)
      c_api = mk_cols.(p_api)
      c_mob = mk_cols.(p_mob)

      s_sfl_prev =
        Db.table("sprints")
        |> Query.insert_get_id(%{"project_id" => p_sfl, "name" => "Sprint 13 · Foundations", "goal" => "Ship auth, migrations, and dark theme", "start_date" => d.(-21), "end_date" => d.(-8), "status" => "completed"})
        |> String.to_integer()

      s_sfl_act =
        Db.table("sprints")
        |> Query.insert_get_id(%{"project_id" => p_sfl, "name" => "Sprint 14 · Drag-and-Drop v1", "goal" => "Zero-JS Kanban DnD, live WIP limits & attachment uploads", "start_date" => d.(-7), "end_date" => d.(6), "status" => "active"})
        |> String.to_integer()

      s_sfl_next =
        Db.table("sprints")
        |> Query.insert_get_id(%{"project_id" => p_sfl, "name" => "Sprint 15 · Enterprise Scale", "goal" => "S3 presigned uploads, OAuth SSO & custom workflows", "start_date" => d.(7), "end_date" => d.(20), "status" => "planned"})
        |> String.to_integer()

      s_api_act =
        Db.table("sprints")
        |> Query.insert_get_id(%{"project_id" => p_api, "name" => "Edge Sprint 4 · Mercure Push", "goal" => "Sub-50ms realtime fan-out on Redis + Mercure", "start_date" => d.(-5), "end_date" => d.(8), "status" => "active"})
        |> String.to_integer()

      s_mob_act =
        Db.table("sprints")
        |> Query.insert_get_id(%{"project_id" => p_mob, "name" => "Mobile Sprint 2 · Triage UI", "goal" => "Quick swipe actions & push digest", "start_date" => d.(-4), "end_date" => d.(9), "status" => "active"})
        |> String.to_integer()

      seed_tasks = [
        # SFL Active Sprint & Backlog (16 tasks)
        {p_sfl, c_sfl["backlog"], nil, "SFL-101", "Custom column color & WIP alert thresholds", "Allow project leads to customize column colors and configure soft vs hard WIP warnings.", "medium", "feature", 5, nil, "maya@sprintflow.io", d.(10), "ux,kanban", 10, [%{"text" => "Design color palette picker", "done" => true}, %{"text" => "Persist WIP threshold rule", "done" => false}]},
        {p_sfl, c_sfl["backlog"], s_sfl_next, "SFL-102", "SAML / OIDC workspace SSO provisioning", "Support Okta and Microsoft Entra ID group mapping via Lyn OAuth PKCE.", "high", "feature", 8, nil, "maya@sprintflow.io", d.(14), "auth,enterprise", 20, [%{"text" => "Configure PKCE S256 verifier", "done" => true}, %{"text" => "Map group claims to roles", "done" => false}]},
        {p_sfl, c_sfl["backlog"], nil, "SFL-103", "Keyboard shortcuts cheat sheet modal", "Press ? to show quick navigation & card triage shortcuts.", "low", "chore", 2, nil, "aisha@sprintflow.io", d.(12), "ux,a11y", 30, []},
        {p_sfl, c_sfl["todo"], s_sfl_act, "SFL-104", "Live attachment progress bar in task drawer", "Wire call() 6th slot progress to stream XHR upload percentages during multipart uploads.", "high", "feature", 5, "lucas@sprintflow.io", "maya@sprintflow.io", d.(2), "uploads,frontend", 10, [%{"text" => "Add UploadedFile validation", "done" => true}, %{"text" => "Render live <progress> bar", "done" => true}, %{"text" => "Add download route", "done" => false}]},
        {p_sfl, c_sfl["todo"], s_sfl_act, "SFL-105", "Fix duplicate history step on double-click filter", "Ensure clicking an already active priority chip replaces instead of pushing duplicate URL.", "urgent", "bug", 3, "aisha@sprintflow.io", "rafael@sprintflow.io", d.(1), "routing,bugfix", 20, [%{"text" => "Reproduce in Chrome", "done" => true}, %{"text" => "Add regression test", "done" => false}]},
        {p_sfl, c_sfl["todo"], s_sfl_act, "SFL-106", "Scheduled overdue task digest via Mailer.queue()", "Send daily 08:30 summary email to team leads listing tasks due within 24h.", "medium", "chore", 3, nil, "maya@sprintflow.io", d.(4), "mail,cron", 30, []},
        {p_sfl, c_sfl["todo"], s_sfl_act, "SFL-107", "Audit trail filter by actor and action type", "Let admins filter Insights activity stream by task moves, uploads, and sprint completions.", "low", "feature", 3, "rafael@sprintflow.io", "jordan@sprintflow.io", d.(5), "analytics", 40, []},
        {p_sfl, c_sfl["in_progress"], s_sfl_act, "SFL-108", "Cross-column & vertical drag-and-drop reordering", "HTML5 draggable cards with drop insertion indicators and atomic SQLite position re-indexing.", "urgent", "feature", 8, "lucas@sprintflow.io", "maya@sprintflow.io", d.(1), "kanban,core", 10, [%{"text" => "Column drop targets", "done" => true}, %{"text" => "Card-over-card insertion line", "done" => true}, %{"text" => "Atomic DB transaction re-index", "done" => true}, %{"text" => "Browser E2E drag test", "done" => false}]},
        {p_sfl, c_sfl["in_progress"], s_sfl_act, "SFL-109", "Prevent SQLite busy lock under concurrent drags", "Use BEGIN IMMEDIATE transaction + WAL mode when multiple users reorder cards simultaneously.", "high", "bug", 5, "jordan@sprintflow.io", "nadia@sprintflow.io", d.(-1), "database,perf", 20, [%{"text" => "Benchmark 32 concurrent workers", "done" => true}, %{"text" => "Verify 0 lock errors", "done" => false}]},
        {p_sfl, c_sfl["in_progress"], s_sfl_act, "SFL-110", "Dark mode token contrast audit (WCAG AA)", "Verify badges, drop highlights, and priority indicators exceed 4.5:1 contrast in dark theme.", "medium", "chore", 3, "aisha@sprintflow.io", "aisha@sprintflow.io", d.(3), "design,a11y", 30, [%{"text" => "Check card surfaces", "done" => true}, %{"text" => "Tune amber WIP badge", "done" => false}]},
        {p_sfl, c_sfl["review"], s_sfl_act, "SFL-111", "Sprint capacity auto-balancer background job", "Queue handler that assigns unassigned tasks to the least-utilized engineer with live progress.", "high", "feature", 5, "jordan@sprintflow.io", "maya@sprintflow.io", d.(2), "queue,planning", 10, [%{"text" => "Write balancing algorithm", "done" => true}, %{"text" => "Stream job_progress() to UI", "done" => true}]},
        {p_sfl, c_sfl["review"], s_sfl_act, "SFL-112", "CSV export job with signed download link", "Generate RFC 4180 CSV in background queue and store on LocalDisk / S3Disk.", "medium", "feature", 3, "nadia@sprintflow.io", "maya@sprintflow.io", d.(3), "export,storage", 20, [%{"text" => "CSV builder", "done" => true}, %{"text" => "Download endpoint", "done" => true}]},
        {p_sfl, c_sfl["done"], s_sfl_act, "SFL-113", "Zero-JS reactive Page.title() & dark Page.head()", "Update tab title with active filter and swap dark CSS tokens cleanly.", "medium", "feature", 3, "aisha@sprintflow.io", "maya@sprintflow.io", d.(-2), "core,ui", 10, [%{"text" => "Title binding", "done" => true}, %{"text" => "Theme-color meta tag", "done" => true}]},
        {p_sfl, c_sfl["done"], s_sfl_act, "SFL-114", "Eliminate async/await from .lynx event handlers", "Auto-await server calls and wrap external APIs in destructured call().", "high", "spike", 5, "jordan@sprintflow.io", "maya@sprintflow.io", d.(-3), "compiler", 20, [%{"text" => "Auto-async handler compilation", "done" => true}, %{"text" => "100% call.js coverage", "done" => true}]},
        {p_sfl, c_sfl["done"], s_sfl_prev, "SFL-115", "Subtask checklist & threaded comments", "Add inline checklists and live-synced task discussion inside the drawer.", "medium", "feature", 5, "lucas@sprintflow.io", "aisha@sprintflow.io", d.(-9), "collaboration", 30, [%{"text" => "Checklist JSON schema", "done" => true}, %{"text" => "Live comments feed", "done" => true}]},
        {p_sfl, c_sfl["done"], s_sfl_prev, "SFL-116", "End-to-end AppTester + BrowserSession suite", "Automated SSR, upload, RPC, and hydrated DOM regression checks.", "high", "chore", 5, "rafael@sprintflow.io", "maya@sprintflow.io", d.(-8), "testing,ci", 40, [%{"text" => "HTTP & RPC assertions", "done" => true}, %{"text" => "Headless DOM clicks", "done" => true}]},

        # API Project (6 tasks)
        {p_api, c_api["backlog"], nil, "API-201", "Rate-limit burst headers (X-RateLimit-Remaining)", "Expose remaining quota and reset epoch on all public REST endpoints.", "medium", "feature", 3, nil, "jordan@sprintflow.io", d.(8), "api,security", 10, []},
        {p_api, c_api["todo"], s_api_act, "API-202", "Redis Pub/Sub transport soak test at 10k msg/s", "Verify zero dropped cursor events under sustained Redis ZADD + PUBLISH load.", "high", "spike", 5, "nadia@sprintflow.io", "jordan@sprintflow.io", d.(3), "redis,realtime", 10, [%{"text" => "Write load generator", "done" => true}, %{"text" => "Capture p99 latency", "done" => false}]},
        {p_api, c_api["in_progress"], s_api_act, "API-203", "Mercure private topic JWT key rotation", "Support dual verification keys during zero-downtime JWT secret rotation.", "urgent", "feature", 5, "jordan@sprintflow.io", "maya@sprintflow.io", d.(1), "mercure,security", 10, [%{"text" => "Sign subscriber JWT", "done" => true}, %{"text" => "Rotate key safely", "done" => false}]},
        {p_api, c_api["review"], s_api_act, "API-204", "AWS SigV4 presigned PUT upload verification", "Validate Content-Length & expiry on direct-to-R2 presigned URLs.", "high", "feature", 5, "nadia@sprintflow.io", "jordan@sprintflow.io", d.(2), "s3,storage", 10, []},
        {p_api, c_api["done"], s_api_act, "API-205", "Native SSE stream mode on /_lyn/live?stream=1", "Return text/event-stream with Last-Event-ID cursor resumption.", "medium", "feature", 3, "jordan@sprintflow.io", "maya@sprintflow.io", d.(-1), "sse,realtime", 10, []},
        {p_api, c_api["done"], s_api_act, "API-206", "OAuth 2.0 PKCE S256 for GitHub & Google", "Stateless signed state cookie + private GitHub email fallback.", "high", "feature", 5, "lucas@sprintflow.io", "maya@sprintflow.io", d.(-2), "oauth,auth", 20, []},

        # MOB Project (4 tasks)
        {p_mob, c_mob["todo"], s_mob_act, "MOB-301", "Touch-friendly quick move buttons on mobile cards", "Allow single-tap column transitions alongside desktop drag-and-drop.", "high", "feature", 3, "aisha@sprintflow.io", "maya@sprintflow.io", d.(4), "mobile,ux", 10, []},
        {p_mob, c_mob["in_progress"], s_mob_act, "MOB-302", "Compact sprint burn widget for small viewports", "Collapse KPI strip cleanly into a 2×2 grid below 720px.", "medium", "feature", 3, "aisha@sprintflow.io", "aisha@sprintflow.io", d.(2), "responsive", 10, []},
        {p_mob, c_mob["review"], s_mob_act, "MOB-303", "PWA manifest & theme-color sync", "Match dynamic light/dark theme-color meta tag on iOS & Android.", "low", "chore", 2, "lucas@sprintflow.io", "aisha@sprintflow.io", d.(5), "pwa", 10, []},
        {p_mob, c_mob["done"], s_mob_act, "MOB-304", "Offline empty-state banner", "Surface clear retry button when call() hits network error.", "medium", "bug", 2, "rafael@sprintflow.io", "aisha@sprintflow.io", d.(-1), "offline", 10, []}
      ]

      task_id_by_code =
        Map.new(seed_tasks, fn {pid, cid, sid, code, title, desc, prio, type, pts, assign_email, rep_email, due, labels, pos, check} ->
          tid =
            Db.table("tasks")
            |> Query.insert_get_id(%{
              "project_id" => pid,
              "column_id" => cid,
              "sprint_id" => sid,
              "code" => code,
              "title" => title,
              "description" => desc,
              "priority" => prio,
              "type" => type,
              "story_points" => pts,
              "assignee_id" => if(assign_email, do: uid[assign_email], else: nil),
              "reporter_id" => uid[rep_email],
              "due_date" => due,
              "labels" => labels,
              "position" => pos,
              "checklist_json" => JSON.encode!(check),
              "created_at" => now - 86_400 * 4,
              "updated_at" => now - 3600
            })
            |> String.to_integer()

          {code, tid}
        end)

      comments = [
        {"SFL-108", "lucas@sprintflow.io", "Drag-and-drop works smoothly with zero JavaScript files — Lyn compiles onDragStart/onDragOver/onDrop straight from .lynx!"},
        {"SFL-108", "maya@sprintflow.io", "Awesome! Make sure dropping between two cards re-indexes positions inside a single SQLite transaction."},
        {"SFL-109", "jordan@sprintflow.io", "Verified WAL + BEGIN IMMEDIATE under wrk 32-connection bursts — zero lock timeouts."},
        {"SFL-104", "aisha@sprintflow.io", "Using the 6th destructured slot progress from call() gives us a live 0–100% progress bar automatically."}
      ]

      comments
      |> Enum.with_index()
      |> Enum.each(fn {{code, email, body}, i} ->
        Db.table("task_comments")
        |> Query.insert(%{
          "task_id" => task_id_by_code[code],
          "user_id" => uid[email],
          "body" => body,
          "created_at" => now - 3600 * (6 - i)
        })
      end)

      acts = [
        {p_sfl, task_id_by_code["SFL-108"], "Lucas Meyer", "moved_task", "Moved SFL-108 (Cross-column & vertical drag-and-drop reordering) in In Progress"},
        {p_sfl, task_id_by_code["SFL-111"], "Jordan Cruz", "moved_task", "Moved SFL-111 (Sprint capacity auto-balancer background job) in In Review"},
        {p_sfl, task_id_by_code["SFL-114"], "Jordan Cruz", "moved_task", "Completed SFL-114 (Eliminate async/await from .lynx event handlers)"},
        {p_api, task_id_by_code["API-203"], "Jordan Cruz", "created_task", "Created API-203 (Mercure private topic JWT key rotation)"}
      ]

      acts
      |> Enum.with_index()
      |> Enum.each(fn {{pid, tid, actor, action, summary}, i} ->
        Db.table("activities")
        |> Query.insert(%{
          "project_id" => pid,
          "task_id" => tid,
          "actor_name" => actor,
          "action" => action,
          "summary" => summary,
          "created_at" => now - 1800 * (5 - i)
        })
      end)

      :ok
    end
  end

  defp csv_line(fields) do
    Enum.map_join(fields, ",", fn v ->
      s = to_string(v || "")

      if String.contains?(s, [",", "\"", "\n", "\r"]) do
        "\"" <> String.replace(s, "\"", "\"\"") <> "\""
      else
        s
      end
    end)
  end

  defp to_int(v) when is_integer(v), do: v
  defp to_int(v) when is_binary(v) do
    case Integer.parse(String.trim(v)) do
      {n, _} -> n
      :error -> 0
    end
  end
  defp to_int(_), do: 0
end
