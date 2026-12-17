alias Lyn.Db.{Schema, Table}

%{
  up: fn ->
    Schema.create(
      "departments",
      fn t ->
        t
        |> Table.id()
        |> Table.string("code")
        |> Table.unique_col()
        |> Table.string("name")
        |> Table.string("color")
        |> Table.default("#3b82f6")
        |> Table.integer("min_daily_staff")
        |> Table.default(2)
        |> Table.float("weekly_budget")
        |> Table.default(4500.0)
      end,
      if_not_exists: true
    )

    Schema.create(
      "employees",
      fn t ->
        t
        |> Table.id()
        |> Table.integer("department_id")
        |> Table.string("name")
        |> Table.string("email")
        |> Table.unique_col()
        |> Table.string("password_hash")
        |> Table.string("role")
        |> Table.default("staff")
        |> Table.string("title")
        |> Table.float("hourly_rate")
        |> Table.default(28.0)
        |> Table.integer("max_hours_week")
        |> Table.default(40)
        |> Table.string("skills")
        |> Table.default("")
        |> Table.integer("active")
        |> Table.default(1)
        |> Table.index("department_id")
      end,
      if_not_exists: true
    )

    Schema.create(
      "shifts",
      fn t ->
        t
        |> Table.id()
        |> Table.integer("employee_id")
        |> Table.nullable()
        |> Table.integer("department_id")
        |> Table.string("work_date")
        |> Table.string("start_time")
        |> Table.string("end_time")
        |> Table.integer("break_mins")
        |> Table.default(30)
        |> Table.string("shift_type")
        |> Table.default("morning")
        |> Table.string("status")
        |> Table.default("draft")
        |> Table.string("notes")
        |> Table.default("")
        |> Table.index(["work_date", "department_id"])
        |> Table.index(["employee_id", "work_date"])
      end,
      if_not_exists: true
    )

    Schema.create(
      "swap_requests",
      fn t ->
        t
        |> Table.id()
        |> Table.integer("shift_id")
        |> Table.integer("requester_id")
        |> Table.integer("target_employee_id")
        |> Table.nullable()
        |> Table.string("reason")
        |> Table.default("")
        |> Table.string("status")
        |> Table.default("pending")
        |> Table.string("reviewed_by")
        |> Table.nullable()
        |> Table.integer("created_at")
        |> Table.index(["status", "created_at"])
      end,
      if_not_exists: true
    )

    Schema.create(
      "time_off",
      fn t ->
        t
        |> Table.id()
        |> Table.integer("employee_id")
        |> Table.string("start_date")
        |> Table.string("end_date")
        |> Table.string("type")
        |> Table.default("pto")
        |> Table.string("reason")
        |> Table.default("")
        |> Table.string("status")
        |> Table.default("pending")
        |> Table.string("reviewed_by")
        |> Table.nullable()
        |> Table.integer("created_at")
        |> Table.index(["employee_id", "status"])
      end,
      if_not_exists: true
    )

    Schema.create(
      "audit_logs",
      fn t ->
        t
        |> Table.id()
        |> Table.string("actor_name")
        |> Table.string("action")
        |> Table.string("summary")
        |> Table.integer("created_at")
        |> Table.index("created_at")
      end,
      if_not_exists: true
    )
  end,
  down: fn ->
    Schema.drop_if_exists("audit_logs")
    Schema.drop_if_exists("time_off")
    Schema.drop_if_exists("swap_requests")
    Schema.drop_if_exists("shifts")
    Schema.drop_if_exists("employees")
    Schema.drop_if_exists("departments")
  end
}
