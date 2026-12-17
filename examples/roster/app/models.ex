defmodule Roster.App.Department do
  use Lyn.Db.Model,
    table: "departments",
    casts: %{
      "id" => :int,
      "min_daily_staff" => :int,
      "weekly_budget" => :float
    }
end

defmodule Roster.App.Employee do
  use Lyn.Db.Model,
    table: "employees",
    hidden: ["password_hash"],
    casts: %{
      "id" => :int,
      "department_id" => :int,
      "hourly_rate" => :float,
      "max_hours_week" => :int,
      "active" => :bool
    }
end

defmodule Roster.App.Shift do
  use Lyn.Db.Model,
    table: "shifts",
    casts: %{
      "id" => :int,
      "department_id" => :int,
      "break_mins" => :int
    }
end

defmodule Roster.App.SwapRequest do
  use Lyn.Db.Model,
    table: "swap_requests",
    casts: %{
      "id" => :int,
      "shift_id" => :int,
      "requester_id" => :int,
      "created_at" => :int
    }
end

defmodule Roster.App.TimeOff do
  use Lyn.Db.Model,
    table: "time_off",
    casts: %{
      "id" => :int,
      "employee_id" => :int,
      "created_at" => :int
    }
end

defmodule Roster.App.AuditLog do
  use Lyn.Db.Model,
    table: "audit_logs",
    casts: %{
      "id" => :int,
      "created_at" => :int
    }
end
