alias Lyn.{Admin, Auth, Db, Live, Permissions, Queue, Schedule, Storage}
alias Lyn.Auth.Session
alias Lyn.Db.{Migrator, Query}
alias Lyn.Mail.Mailer
alias Lyn.Schedule.Task, as: ScheduleTask
alias Lyn.Storage.LocalDisk

Code.compiler_options(ignore_module_conflict: true)
Code.compile_file(Path.join(__DIR__, "models.ex"))
Code.compile_file(Path.join(__DIR__, "board_engine.ex"))

alias Kanban.App.BoardEngine

root = Path.expand("..", __DIR__)

# KANBAN_DATA_DIR keeps all of it in one folder, somewhere else
{data_dir, files_dir} =
  case System.get_env("KANBAN_DATA_DIR") do
    d when is_binary(d) and d != "" -> {d, Path.join(d, "storage")}
    _ -> {Path.join(root, "database"), Path.join(root, "storage")}
  end

File.mkdir_p!(data_dir)
File.mkdir_p!(files_dir)

if not Db.has_connection?() do
  Db.connect("sqlite:" <> Path.join(String.trim_trailing(data_dir, "/"), "kanban.sqlite"))
  Migrator.new(Path.join(root, "database/migrations")) |> Migrator.migrate()
  BoardEngine.seed_if_empty()
end

# Configure Local Storage Disk (swap seamlessly to S3Disk for AWS S3 / Cloudflare R2 / MinIO)
Storage.configure(
  %{
    "local" =>
      LocalDisk.new(
        files_dir,
        base_url: "/storage",
        signing_key: System.get_env("APP_KEY") || "sprintflow-dev-signing-key-0123456789abcdef"
      )
  },
  "local"
)

# Configure Mailer (writes to local dev log; switch to Mailer.use_smtp() or Mailer.use_resend() in prod)
Mailer.configure(default_from: {"digest@sprintflow.io", "SprintFlow Digest"})
Mailer.use_log(BoardEngine.mail_log())

# Configure Auth + Role Gates + Lyn Studio Account Impersonation
Auth.configure(
  table: "users",
  id_column: "id",
  password_column: "password_hash",
  login_redirect: "/login",
  current_user_resolver: fn ->
    signed_out? = Session.get("kanban_signed_out") === true
    uid = Session.get("_lyn_auth_id") || Session.get("kanban_uid")

    cond do
      uid != nil ->
        case Db.table("users") |> Query.where("id", uid) |> Query.first() do
          nil -> nil
          row -> Map.delete(row, "password_hash")
        end

      not signed_out? ->
        first =
          (Db.table("users") |> Query.where("role", "admin") |> Query.first()) ||
            (Db.table("users") |> Query.order_by("id", "ASC") |> Query.first())

        if first, do: Map.delete(first, "password_hash"), else: nil

      true ->
        nil
    end
  end,
  impersonatable_accounts: fn limit ->
    Db.table("users")
    |> Query.order_by("id", "ASC")
    |> Query.limit(limit)
    |> Query.get()
    |> Enum.map(&Map.delete(&1, "password_hash"))
  end
)

Auth.define_gate("manage_board", fn u ->
  is_map(u) and to_string(u["role"] || "") in ["admin", "lead"]
end)

Auth.define_gate("admin_workspace", fn u ->
  is_map(u) and to_string(u["role"] || "") == "admin"
end)

# Authorize Realtime Live Channels (auto-watches matching SQLite tables)
authed = fn u -> is_map(u) end

for ch <- ~w(projects columns sprints tasks users task_comments task_attachments activities _lyn_job_progress) do
  Live.channel(ch, authed)
end

Live.channel("job:{id}", Queue.job_guard())

# Register Durable Background Queue Handlers
Queue.register("auto_balance_sprint", &BoardEngine.run_auto_balance_job/2)
Queue.register("export_project_csv", &BoardEngine.run_export_csv_job/2)

# Register Scheduled Cron Tasks (`lynx schedule:list` / `lynx schedule:run`)
if Schedule.all() == [] do
  Schedule.call(fn -> Live.prune(3600) end, "prune-live-events", fn t ->
    t
    |> ScheduleTask.hourly()
    |> ScheduleTask.without_overlapping()
    |> ScheduleTask.description("Prune expired realtime live() cursor events")
  end)

  Schedule.call(
    fn ->
      today = Date.utc_today() |> Date.to_iso8601()
      overdue = Db.table("tasks") |> Query.where("due_date", "<", today) |> Query.count()
      BoardEngine.log_activity(1, nil, "Cron Scheduler", "cron_check", "Scheduled overdue audit found #{overdue} task(s) past due date")
    end,
    "overdue-task-audit",
    fn t ->
      t
      |> ScheduleTask.daily_at("08:30")
      |> ScheduleTask.weekdays()
      |> ScheduleTask.without_overlapping()
      |> ScheduleTask.description("Log weekday morning overdue-task audit")
    end
  )
end

# Configure group tabs for `/_lyn/admin` (SVG icon keys only)
Admin.group("Dashboard", icon: "dashboard", order: 1, description: "Real-time workspace health, KPIs, and column distribution")
Admin.group("Users & Team", icon: "users", order: 2, description: "Browse members, invite accounts, manage roles, and bulk import CSV")
Admin.group("Tasks & Audit", icon: "tasks", order: 3, description: "Inspect cross-project tasks, bulk import CSV, and view audit logs")
Admin.group("Operations", icon: "settings", order: 4, description: "Workspace diagnostics, live cursor maintenance, and audit triggers")

# Seed default Granular RBAC Roles & User Groups (editable live in `/_lyn/admin#rbac/roles`)
if Db.has_connection?() do
  Permissions.ensure_tables()

  if Permissions.list_roles() == [] do
    admin_role =
      Permissions.create_role("Administrator",
        slug: "admin",
        description: "Full unrestricted access to all workspace features and admin endpoints",
        permissions: ["*"],
        is_system: true
      )

    lead_role =
      Permissions.create_role("Team Lead",
        slug: "lead",
        description: "Manage board columns, create/edit/delete tasks, export CSV, and run cron",
        permissions: [
          "tasks.create",
          "tasks.edit",
          "tasks.delete",
          "board.manage_columns",
          "insights.view",
          "insights.export_csv",
          "insights.run_cron",
          "users.manage"
        ]
      )

    member_role =
      Permissions.create_role("Workspace Member",
        slug: "member",
        description: "Create and edit tasks, view insights, and export CSV reports",
        permissions: [
          "tasks.create",
          "tasks.edit",
          "insights.view",
          "insights.export_csv"
        ]
      )

    _viewer_role =
      Permissions.create_role("Read-Only Viewer",
        slug: "viewer",
        description: "Browse boards and insights without write permissions",
        permissions: ["insights.view"]
      )

    if Permissions.list_user_groups() == [] do
      users = Db.table("users") |> Query.order_by("id", "ASC") |> Query.get()

      by_role =
        Enum.reduce(users, %{"admin" => [], "lead" => [], "member" => []}, fn u, acc ->
          r = String.downcase(to_string(u["role"] || "member"))
          if Map.has_key?(acc, r), do: Map.update!(acc, r, &(&1 ++ [to_string(u["id"])])), else: acc
        end)

      Permissions.create_user_group("Workspace Admins",
        slug: "workspace_admins",
        description: "Administrators with full system access",
        role_ids: [admin_role["id"]],
        member_ids: by_role["admin"]
      )

      Permissions.create_user_group("Engineering Leads",
        slug: "engineering_leads",
        description: "Tech leads managing sprint boards, columns, and task triage",
        role_ids: [lead_role["id"]],
        member_ids: by_role["lead"]
      )

      Permissions.create_user_group("Product & QA Team",
        slug: "product_qa",
        description: "Product, platform, and QA contributors",
        role_ids: [member_role["id"]],
        member_ids: by_role["member"]
      )
    end
  end
end
