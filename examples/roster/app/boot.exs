alias Lyn.{Auth, Db, Live, Queue}
alias Lyn.Auth.Session
alias Lyn.Db.{Migrator, Query}

Code.compiler_options(ignore_module_conflict: true)
Code.compile_file(Path.join(__DIR__, "models.ex"))
Code.compile_file(Path.join(__DIR__, "scheduler.ex"))

alias Roster.App.Scheduler

root = Path.expand("..", __DIR__)

data_dir =
  case System.get_env("ROSTER_DATA_DIR") do
    d when is_binary(d) and d != "" -> d
    _ -> Path.join(root, "database")
  end

File.mkdir_p!(data_dir)

if not Db.has_connection?() do
  Db.connect("sqlite:" <> Path.join(String.trim_trailing(data_dir, "/"), "roster.sqlite"))
  Migrator.new(Path.join(root, "database/migrations")) |> Migrator.migrate()
  Scheduler.seed_if_empty()
end

# Configure Lyn Auth + Role Gates + Lyn Studio Account Impersonation
Auth.configure(
  table: "employees",
  id_column: "id",
  password_column: "password_hash",
  login_redirect: "/login",
  current_user_resolver: fn ->
    signed_out? = Session.get("roster_signed_out") === true
    uid = Session.get("_lyn_auth_id") || Session.get("roster_uid")

    cond do
      uid != nil ->
        case Db.table("employees") |> Query.where("id", uid) |> Query.first() do
          nil -> nil
          row -> Map.delete(row, "password_hash")
        end

      not signed_out? ->
        # Instant demo onboarding: default to Operations Manager until explicitly signed out
        first =
          (Db.table("employees") |> Query.where("role", "manager") |> Query.first()) ||
            (Db.table("employees") |> Query.order_by("id", "ASC") |> Query.first())

        if first, do: Map.delete(first, "password_hash"), else: nil

      true ->
        nil
    end
  end,
  impersonatable_accounts: fn limit ->
    Db.table("employees")
    |> Query.order_by("id", "ASC")
    |> Query.limit(limit)
    |> Query.get()
    |> Enum.map(&Map.delete(&1, "password_hash"))
  end
)

Auth.define_gate("manage_roster", fn u ->
  is_map(u) and to_string(u["role"] || "") in ["manager", "lead"]
end)

Auth.define_gate("admin_staff", fn u ->
  is_map(u) and to_string(u["role"] || "") == "manager"
end)

# Authorize Realtime Live Channels (auto-watches matching DB tables)
authed = fn u -> is_map(u) end

for ch <- ~w(shifts swap_requests time_off employees departments audit_logs _lyn_job_progress) do
  Live.channel(ch, authed)
end

# Job progress: only the user who started the job (jobs are dispatched with owner: their id)
Live.channel("job:{id}", Queue.job_guard())

# Register Durable Background Queue Handlers
Queue.register("auto_schedule_week", &Scheduler.run_auto_schedule_job/2)
Queue.register("export_payroll_csv", &Scheduler.run_payroll_export_job/2)
