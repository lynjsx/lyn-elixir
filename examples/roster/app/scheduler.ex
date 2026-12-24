defmodule Roster.App.Scheduler do
  @moduledoc """
  Core domain engine for ShiftGrid:
  - Week calendar math & shift duration calculation (including overnight wrap-around)
  - Conflict detection (overlapping shifts, approved time-off, clopening rest-gap < 10h)
  - Labor budget & 1.5x overtime cost calculation
  - Constraint-aware greedy Auto-Scheduler (runs inside Lyn Queue with live job progress)
  - Weekly Payroll CSV exporter (runs inside Lyn Queue with live job progress)
  - Idempotent demo database seeder
  """

  alias Lyn.{Auth, Db}
  alias Lyn.Db.Query
  alias Lyn.Queue.Job

  @min_rest_hours 10.0
  @overtime_multiplier 1.5

  def min_rest_hours, do: @min_rest_hours
  def overtime_multiplier, do: @overtime_multiplier

  @doc "Monday of the week containing `date` (or current week if empty/invalid)."
  def monday_of(date \\ nil) do
    dt =
      case date do
        s when is_binary(s) ->
          trimmed = String.trim(s)

          if Regex.match?(~r/^\d{4}-\d{2}-\d{2}\z/, trimmed) do
            case Date.from_iso8601(trimmed) do
              {:ok, parsed} -> parsed
              _ -> Date.utc_today()
            end
          else
            Date.utc_today()
          end

        _ ->
          Date.utc_today()
      end

    dow = Date.day_of_week(dt)
    Date.add(dt, -(dow - 1)) |> Date.to_iso8601()
  end

  def shift_week(monday, delta_weeks) when is_integer(delta_weeks) do
    monday
    |> monday_of()
    |> Date.from_iso8601!()
    |> Date.add(delta_weeks * 7)
    |> Date.to_iso8601()
  end

  def week_days(monday) do
    start = monday |> monday_of() |> Date.from_iso8601!()
    today = Date.utc_today() |> Date.to_iso8601()

    Enum.map(0..6, fn i ->
      d = Date.add(start, i)
      iso = Date.to_iso8601(d)
      n = Date.day_of_week(d)
      dow = Calendar.strftime(d, "%a")
      month = Calendar.strftime(d, "%b")
      day_num = Integer.to_string(d.day)

      %{
        "date" => iso,
        "dow" => dow,
        "dayNum" => day_num,
        "month" => month,
        "label" => "#{dow}, #{month} #{day_num}",
        "isWeekend" => n >= 6,
        "isToday" => iso == today
      }
    end)
  end

  def week_range_label(monday) do
    start = monday |> monday_of() |> Date.from_iso8601!()
    finish = Date.add(start, 6)
    s_mon = Calendar.strftime(start, "%b")
    e_mon = Calendar.strftime(finish, "%b")

    if s_mon == e_mon and start.year == finish.year do
      "#{s_mon} #{start.day} – #{finish.day}, #{finish.year}"
    else
      "#{s_mon} #{start.day} – #{e_mon} #{finish.day}, #{finish.year}"
    end
  end

  @doc "Returns absolute UTC minute interval `{start_epoch_min, end_epoch_min}` for overlap & rest checks."
  def shift_interval(work_date, start_time, end_time) do
    base_sec =
      work_date
      |> to_string()
      |> Date.from_iso8601!()
      |> DateTime.new!(~T[00:00:00], "Etc/UTC")
      |> DateTime.to_unix()

    base_min = div(base_sec, 60)
    s_min = time_to_mins(start_time)
    e_min_raw = time_to_mins(end_time)
    e_min = if e_min_raw <= s_min, do: e_min_raw + 1440, else: e_min_raw
    {base_min + s_min, base_min + e_min}
  end

  def time_to_mins(hhmm) do
    case Regex.run(~r/^(\d{1,2}):(\d{2})\z/, String.trim(to_string(hhmm || ""))) do
      [_, h_s, m_s] ->
        min(23, String.to_integer(h_s)) * 60 + min(59, String.to_integer(m_s))

      _ ->
        0
    end
  end

  @doc "Paid shift hours (duration minus unpaid break)."
  def paid_hours(start_time, end_time, break_mins \\ 0) do
    s = time_to_mins(start_time)
    e_raw = time_to_mins(end_time)
    e = if e_raw <= s, do: e_raw + 1440, else: e_raw
    worked = max(0, e - s - max(0, to_int(break_mins)))
    Float.round(worked / 60.0, 2)
  end

  @doc """
  Evaluates hard conflicts (overlap, approved time-off) and soft compliance warnings
  (clopening rest < 10h, overtime > max_hours_week) for assigning a shift to an employee.
  """
  def check_conflicts(employee_id, work_date, start_time, end_time, break_mins \\ 30, ignore_shift_id \\ nil) do
    eid = to_int(employee_id)
    brk = to_int(break_mins)
    ign = if ignore_shift_id != nil, do: to_int(ignore_shift_id), else: nil
    wd = to_string(work_date || "")
    st = to_string(start_time || "")
    en = to_string(end_time || "")

    emp = Db.table("employees") |> Query.where("id", eid) |> Query.first()

    if is_nil(emp) do
      %{"hard" => ["Employee not found."], "warnings" => []}
    else
      hard = []
      warnings = []

      hard =
        if to_int(emp["active"]) != 1 do
          hard ++ ["#{emp["name"]} is marked inactive."]
        else
          hard
        end

      # 1. Approved time-off check
      off =
        Db.table("time_off")
        |> Query.where("employee_id", eid)
        |> Query.where("status", "approved")
        |> Query.where("start_date", "<=", wd)
        |> Query.where("end_date", ">=", wd)
        |> Query.first()

      hard =
        if off != nil do
          type_label = off["type"] |> to_string() |> String.upcase()
          hard ++ ["#{emp["name"]} has approved #{type_label} (#{off["start_date"]} to #{off["end_date"]})."]
        else
          hard
        end

      # 2. Overlap + rest gap check across adjacent days [work_date - 1, work_date + 1]
      dt = Date.from_iso8601!(wd)
      prev_date = Date.add(dt, -1) |> Date.to_iso8601()
      next_date = Date.add(dt, 1) |> Date.to_iso8601()
      {new_start, new_end} = shift_interval(wd, st, en)

      nearby =
        Db.table("shifts")
        |> Query.where("employee_id", eid)
        |> Query.where("work_date", ">=", prev_date)
        |> Query.where("work_date", "<=", next_date)
        |> Query.get()

      {hard, warnings} =
        Enum.reduce(nearby, {hard, warnings}, fn s, {h_acc, w_acc} ->
          if ign != nil and to_int(s["id"]) == ign do
            {h_acc, w_acc}
          else
            {s_start, s_end} = shift_interval(to_string(s["work_date"]), to_string(s["start_time"]), to_string(s["end_time"]))

            if new_start < s_end and s_start < new_end do
              {h_acc ++ ["Overlaps existing shift on #{s["work_date"]} (#{s["start_time"]}–#{s["end_time"]})."], w_acc}
            else
              gap_mins = if new_start >= s_end, do: new_start - s_end, else: s_start - new_end
              gap_hours = Float.round(gap_mins / 60.0, 1)

              if gap_hours < @min_rest_hours do
                {h_acc, w_acc ++ ["Short turnaround (#{fmt_clean(gap_hours)}h rest vs 10h policy) near #{s["work_date"]} #{s["start_time"]}–#{s["end_time"]}."]}
              else
                {h_acc, w_acc}
              end
            end
          end
        end)

      # 3. Weekly overtime check
      monday = monday_of(wd)
      sunday = monday |> Date.from_iso8601!() |> Date.add(6) |> Date.to_iso8601()

      week_shifts =
        Db.table("shifts")
        |> Query.where("employee_id", eid)
        |> Query.where("work_date", ">=", monday)
        |> Query.where("work_date", "<=", sunday)
        |> Query.get()

      week_hours =
        Enum.reduce(week_shifts, paid_hours(st, en, brk), fn ws, acc ->
          if ign != nil and to_int(ws["id"]) == ign do
            acc
          else
            acc + paid_hours(to_string(ws["start_time"]), to_string(ws["end_time"]), to_int(ws["break_mins"]))
          end
        end)

      cap = to_int(emp["max_hours_week"])

      warnings =
        if week_hours > cap do
          over = Float.round(week_hours - cap, 1)
          warnings ++ ["Exceeds #{emp["name"]}'s #{cap}h weekly cap by #{fmt_clean(over)}h (1.5× overtime applies)."]
        else
          warnings
        end

      %{"hard" => hard, "warnings" => warnings}
    end
  end

  @doc "Logs an audit trail entry."
  def audit(actor, action, summary) do
    Db.table("audit_logs")
    |> Query.insert(%{
      "actor_name" => to_string(actor),
      "action" => to_string(action),
      "summary" => to_string(summary),
      "created_at" => System.system_time(:second)
    })
  end

  @doc """
  Durable Queue handler: constraint-aware Auto-Fill for open shifts in a target week.
  Reports live progress to `_lyn_job_progress` & `Live` channel `job:{id}`.
  """
  def run_auto_schedule_job(payload, %Job{} = job) do
    monday = monday_of(to_string(payload["week"] || ""))
    sunday = monday |> Date.from_iso8601!() |> Date.add(6) |> Date.to_iso8601()
    actor = to_string(payload["actor"] || "Auto-Scheduler")

    Job.progress(job, 10, "Scanning open shifts for week of #{monday}...")

    open_shifts =
      Db.table("shifts")
      |> Query.where("work_date", ">=", monday)
      |> Query.where("work_date", "<=", sunday)
      |> Query.where_null("employee_id")
      |> Query.order_by("work_date", "ASC")
      |> Query.order_by("start_time", "ASC")
      |> Query.get()

    total = length(open_shifts)

    if total == 0 do
      result = %{
        "week" => monday,
        "assigned" => 0,
        "unfilled" => 0,
        "details" => []
      }

      Job.progress(job, 100, "All shifts in this week are already staffed!", result)
      result
    else
      employees =
        Db.table("employees")
        |> Query.where("active", 1)
        |> Query.order_by("id", "ASC")
        |> Query.get()

      {assigned, unfilled, details} =
        open_shifts
        |> Enum.with_index()
        |> Enum.reduce({0, 0, []}, fn {shift, idx}, {asgn, unf, dets} ->
          dept_id = to_int(shift["department_id"])
          hours = paid_hours(to_string(shift["start_time"]), to_string(shift["end_time"]), to_int(shift["break_mins"]))

          {best, _best_score} =
            Enum.reduce(employees, {nil, nil}, fn emp, {cur_best, cur_score} ->
              emp_id = to_int(emp["id"])

              check =
                check_conflicts(
                  emp_id,
                  to_string(shift["work_date"]),
                  to_string(shift["start_time"]),
                  to_string(shift["end_time"]),
                  to_int(shift["break_mins"])
                )

              if check["hard"] != [] do
                {cur_best, cur_score}
              else
                emp_shifts =
                  Db.table("shifts")
                  |> Query.where("employee_id", emp_id)
                  |> Query.where("work_date", ">=", monday)
                  |> Query.where("work_date", "<=", sunday)
                  |> Query.get()

                cur_hours =
                  Enum.reduce(emp_shifts, 0.0, fn es, h_acc ->
                    h_acc + paid_hours(to_string(es["start_time"]), to_string(es["end_time"]), to_int(es["break_mins"]))
                  end)

                same_dept_penalty = if to_int(emp["department_id"]) == dept_id, do: 0.0, else: 40.0
                warning_penalty = length(check["warnings"]) * 25.0
                overtime_penalty = if cur_hours + hours > to_int(emp["max_hours_week"]), do: 50.0, else: 0.0
                score = cur_hours + same_dept_penalty + warning_penalty + overtime_penalty

                if is_nil(cur_score) or score < cur_score do
                  {emp, score}
                else
                  {cur_best, cur_score}
                end
              end
            end)

          {asgn2, unf2, dets2} =
            if best != nil do
              Db.table("shifts")
              |> Query.where("id", to_int(shift["id"]))
              |> Query.update(%{
                "employee_id" => to_int(best["id"]),
                "status" => "draft",
                "notes" => String.trim("#{shift["notes"]} [Auto-filled]")
              })

              {asgn + 1, unf, dets ++ ["#{shift["work_date"]} #{shift["start_time"]}–#{shift["end_time"]} → #{best["name"]}"]}
            else
              {asgn, unf + 1, dets ++ ["#{shift["work_date"]} #{shift["start_time"]}–#{shift["end_time"]} → No conflict-free candidate"]}
            end

          pct = min(95, 15 + round((idx + 1) / total * 80))
          Job.progress(job, pct, "Evaluated #{idx + 1} / #{total} open shifts (#{asgn2} assigned)")
          {asgn2, unf2, dets2}
        end)

      audit(actor, "auto_schedule", "Auto-filled #{assigned}/#{total} open shifts for week of #{monday}")

      result = %{
        "week" => monday,
        "assigned" => assigned,
        "unfilled" => unfilled,
        "details" => details
      }

      Job.progress(job, 100, "Done: #{assigned} shift(s) assigned, #{unfilled} left open.", result)
      result
    end
  end

  @doc """
  Durable Queue handler: generates weekly payroll breakdown CSV (regular + 1.5x overtime)
  and saves it to `storage/exports/payroll-{jobId}.csv` for download.
  """
  def run_payroll_export_job(payload, %Job{} = job) do
    monday = monday_of(to_string(payload["week"] || ""))
    sunday = monday |> Date.from_iso8601!() |> Date.add(6) |> Date.to_iso8601()
    actor = to_string(payload["actor"] || "Payroll")

    Job.progress(job, 15, "Loading shifts & rates for week of #{monday}...")

    depts =
      Db.table("departments")
      |> Query.get()
      |> Map.new(&{to_int(&1["id"]), &1})

    employees =
      Db.table("employees")
      |> Query.where("active", 1)
      |> Query.order_by("department_id", "ASC")
      |> Query.order_by("name", "ASC")
      |> Query.get()

    shifts =
      Db.table("shifts")
      |> Query.where("work_date", ">=", monday)
      |> Query.where("work_date", "<=", sunday)
      |> Query.get()

    {hours_by_emp, count_by_emp} =
      Enum.reduce(shifts, {%{}, %{}}, fn s, {h_map, c_map} ->
        if is_nil(s["employee_id"]) do
          {h_map, c_map}
        else
          eid = to_int(s["employee_id"])
          hrs = paid_hours(to_string(s["start_time"]), to_string(s["end_time"]), to_int(s["break_mins"]))
          {Map.update(h_map, eid, hrs, &(&1 + hrs)), Map.update(c_map, eid, 1, &(&1 + 1))}
        end
      end)

    header = "Employee,Department,Role,Shifts,Regular Hours,Overtime Hours,Hourly Rate,Regular Pay,Overtime Pay,Total Pay"
    emp_count = max(1, length(employees))

    {rows, grand_total, total_ot} =
      employees
      |> Enum.with_index()
      |> Enum.reduce({[], 0.0, 0.0}, fn {emp, i}, {lines_acc, gt_acc, ot_acc} ->
        eid = to_int(emp["id"])
        hrs = Float.round(Map.get(hours_by_emp, eid, 0.0) * 1.0, 2)
        cap = to_float(emp["max_hours_week"])
        reg_hrs = min(hrs, cap)
        ot_hrs = max(0.0, Float.round(hrs - cap, 2))
        rate = to_float(emp["hourly_rate"])
        reg_pay = Float.round(reg_hrs * rate, 2)
        ot_pay = Float.round(ot_hrs * rate * @overtime_multiplier, 2)
        tot_pay = Float.round(reg_pay + ot_pay, 2)

        dept = Map.get(depts, to_int(emp["department_id"]))
        dept_name = to_string((dept && dept["name"]) || "General")

        line =
          Enum.join(
            [
              csv_quote(to_string(emp["name"])),
              csv_quote(dept_name),
              csv_quote(to_string(emp["title"])),
              Integer.to_string(Map.get(count_by_emp, eid, 0)),
              fmt_fixed(reg_hrs, 2),
              fmt_fixed(ot_hrs, 2),
              fmt_fixed(rate, 2),
              fmt_fixed(reg_pay, 2),
              fmt_fixed(ot_pay, 2),
              fmt_fixed(tot_pay, 2)
            ],
            ","
          )

        pct = min(90, 20 + round((i + 1) / emp_count * 70))
        Job.progress(job, pct, "Calculated payroll for #{emp["name"]} (#{i + 1}/#{emp_count})")

        {lines_acc ++ [line], gt_acc + tot_pay, ot_acc + ot_hrs}
      end)

    dir = export_dir()
    File.mkdir_p!(dir)
    file = Path.join(dir, "payroll-#{job.id}.csv")
    File.write!(file, Enum.join([header | rows], "\n") <> "\n")

    audit(actor, "payroll_export", "Exported weekly payroll CSV for #{monday} ($#{fmt_money(grand_total, 2)})")

    result = %{
      "week" => monday,
      "rows" => length(employees),
      "overtimeHours" => Float.round(total_ot, 2),
      "totalCost" => Float.round(grand_total, 2),
      "downloadUrl" => "/api/payroll/#{job.id}/download"
    }

    Job.progress(job, 100, "Payroll CSV ready for download.", result)
    result
  end

  def export_dir do
    base =
      case System.get_env("ROSTER_DATA_DIR") do
        d when is_binary(d) and d != "" -> d
        _ -> Path.expand("../storage", __DIR__)
      end

    Path.join(String.trim_trailing(base, "/"), "exports")
  end

  @doc "Built-in holiday reference for instant local /api/holidays endpoint (works offline too)."
  def holidays_for(year, country \\ "US") do
    y = to_int(year)
    c = country |> to_string() |> String.trim() |> String.upcase()

    by_country = %{
      "US" => [
        %{"date" => "#{y}-01-01", "localName" => "New Year's Day", "name" => "New Year's Day"},
        %{"date" => "#{y}-05-25", "localName" => "Memorial Day", "name" => "Memorial Day"},
        %{"date" => "#{y}-06-19", "localName" => "Juneteenth", "name" => "Juneteenth"},
        %{"date" => "#{y}-07-04", "localName" => "Independence Day", "name" => "Independence Day"},
        %{"date" => "#{y}-09-07", "localName" => "Labor Day", "name" => "Labor Day"},
        %{"date" => "#{y}-11-11", "localName" => "Veterans Day", "name" => "Veterans Day"},
        %{"date" => "#{y}-11-26", "localName" => "Thanksgiving Day", "name" => "Thanksgiving Day"},
        %{"date" => "#{y}-12-25", "localName" => "Christmas Day", "name" => "Christmas Day"}
      ],
      "PH" => [
        %{"date" => "#{y}-01-01", "localName" => "New Year's Day", "name" => "New Year's Day"},
        %{"date" => "#{y}-04-09", "localName" => "Araw ng Kagitingan", "name" => "Day of Valor"},
        %{"date" => "#{y}-05-01", "localName" => "Labor Day", "name" => "Labor Day"},
        %{"date" => "#{y}-06-12", "localName" => "Independence Day", "name" => "Independence Day"},
        %{"date" => "#{y}-11-30", "localName" => "Bonifacio Day", "name" => "Bonifacio Day"},
        %{"date" => "#{y}-12-25", "localName" => "Christmas Day", "name" => "Christmas Day"},
        %{"date" => "#{y}-12-30", "localName" => "Rizal Day", "name" => "Rizal Day"}
      ],
      "GB" => [
        %{"date" => "#{y}-01-01", "localName" => "New Year's Day", "name" => "New Year's Day"},
        %{"date" => "#{y}-05-04", "localName" => "Early May Bank Holiday", "name" => "Early May Bank Holiday"},
        %{"date" => "#{y}-08-31", "localName" => "Summer Bank Holiday", "name" => "Summer Bank Holiday"},
        %{"date" => "#{y}-12-25", "localName" => "Christmas Day", "name" => "Christmas Day"},
        %{"date" => "#{y}-12-26", "localName" => "Boxing Day", "name" => "Boxing Day"}
      ]
    }

    list = Map.get(by_country, c, by_country["US"])
    cur_mon = monday_of()
    cur_mon_dt = Date.from_iso8601!(cur_mon)
    cur_wed = Date.add(cur_mon_dt, 2) |> Date.to_iso8601()
    cur_sun = Date.add(cur_mon_dt, 6) |> Date.to_iso8601()

    has_current_week = Enum.any?(list, fn h -> h["date"] >= cur_mon and h["date"] <= cur_sun end)

    if not has_current_week and String.starts_with?(cur_wed, Integer.to_string(y)) do
      list ++ [%{"date" => cur_wed, "localName" => "Facility Safety Day (1.5×)", "name" => "Facility Safety Day"}]
    else
      list
    end
  end

  @doc "Seeds realistic departments, staff, 2-week shifts, open shifts, swaps, and time-off on first boot."
  def seed_if_empty do
    if (Db.table("departments") |> Query.count()) > 0 do
      :ok
    else
      demo_hash = Auth.hash("demo1234", iterations: 100_000)
      monday_dt = monday_of() |> Date.from_iso8601!()
      day = fn offset -> Date.add(monday_dt, offset) |> Date.to_iso8601() end
      now = System.system_time(:second)

      depts = [
        %{"code" => "ER", "name" => "Emergency Care", "color" => "#ef4444", "min_daily_staff" => 3, "weekly_budget" => 6200.0},
        %{"code" => "ICU", "name" => "Intensive Care", "color" => "#6366f1", "min_daily_staff" => 2, "weekly_budget" => 5400.0},
        %{"code" => "DESK", "name" => "Front Desk & Intake", "color" => "#0ea5e9", "min_daily_staff" => 2, "weekly_budget" => 3200.0},
        %{"code" => "PHARM", "name" => "Pharmacy", "color" => "#10b981", "min_daily_staff" => 2, "weekly_budget" => 4400.0},
        %{"code" => "OPS", "name" => "Logistics & Dispatch", "color" => "#f59e0b", "min_daily_staff" => 1, "weekly_budget" => 2800.0}
      ]

      dept_ids =
        Map.new(depts, fn d ->
          id = Db.table("departments") |> Query.insert_get_id(d) |> String.to_integer()
          {d["code"], id}
        end)

      staff = [
        {"ER", "Elena Vance", "elena@shiftgrid.io", "manager", "Operations Manager", 48.0, 40, "ACLS,Triage,Scheduling"},
        {"ER", "Marcus Reyes", "marcus@shiftgrid.io", "lead", "Charge Nurse", 42.0, 40, "ACLS,Trauma,PALS"},
        {"ER", "Priya Nair", "priya@shiftgrid.io", "staff", "ER RN", 36.0, 36, "ACLS,Triage"},
        {"ER", "Devon Brooks", "devon@shiftgrid.io", "staff", "ER Paramedic", 31.0, 40, "BLS,Trauma"},
        {"ICU", "Hannah Lind", "hannah@shiftgrid.io", "lead", "ICU Lead RN", 44.0, 40, "CCRN,Ventilator,ACLS"},
        {"ICU", "Kenji Sato", "kenji@shiftgrid.io", "staff", "Critical Care RN", 39.0, 36, "CCRN,ACLS"},
        {"ICU", "Sofia Morales", "sofia@shiftgrid.io", "staff", "Respiratory Therapist", 35.0, 40, "Ventilator,BLS"},
        {"DESK", "Liam O’Connor", "liam@shiftgrid.io", "staff", "Intake Coordinator", 24.0, 40, "Bilingual,EHR"},
        {"DESK", "Amara Okafor", "amara@shiftgrid.io", "staff", "Patient Access Lead", 27.0, 40, "EHR,Insurance"},
        {"PHARM", "Claire Chen", "claire@shiftgrid.io", "lead", "Clinical Pharmacist", 56.0, 40, "PharmD,Compounding"},
        {"PHARM", "Mateo Silva", "mateo@shiftgrid.io", "staff", "Pharmacy Tech", 26.0, 40, "CPhT,Inventory"},
        {"OPS", "Noah Keller", "noah@shiftgrid.io", "staff", "Supply Dispatcher", 25.0, 40, "ColdChain,Forklift"}
      ]

      emp_ids =
        Map.new(staff, fn {dept, name, email, role, title, rate, max_hrs, skills} ->
          id =
            Db.table("employees")
            |> Query.insert_get_id(%{
              "department_id" => dept_ids[dept],
              "name" => name,
              "email" => email,
              "password_hash" => demo_hash,
              "role" => role,
              "title" => title,
              "hourly_rate" => rate,
              "max_hours_week" => max_hrs,
              "skills" => skills,
              "active" => 1
            })
            |> String.to_integer()

          {email, id}
        end)

      seed_shifts = [
        # ER
        {"elena@shiftgrid.io", "ER", 0, "07:00", "15:30", 30, "morning", "published", "Ops review"},
        {"elena@shiftgrid.io", "ER", 1, "07:00", "15:30", 30, "morning", "published", ""},
        {"elena@shiftgrid.io", "ER", 2, "08:00", "16:30", 30, "morning", "published", ""},
        {"elena@shiftgrid.io", "ER", 3, "07:00", "15:30", 30, "morning", "draft", ""},
        {"marcus@shiftgrid.io", "ER", 0, "07:00", "19:30", 30, "morning", "published", "12h Trauma"},
        {"marcus@shiftgrid.io", "ER", 1, "07:00", "19:30", 30, "morning", "published", "12h Trauma"},
        {"marcus@shiftgrid.io", "ER", 2, "07:00", "19:30", 30, "morning", "published", ""},
        {"marcus@shiftgrid.io", "ER", 4, "07:00", "15:30", 30, "morning", "draft", "Overtime alert"},
        {"priya@shiftgrid.io", "ER", 0, "15:00", "23:30", 30, "afternoon", "published", ""},
        {"priya@shiftgrid.io", "ER", 1, "15:00", "23:30", 30, "afternoon", "published", ""},
        {"priya@shiftgrid.io", "ER", 3, "15:00", "23:30", 30, "afternoon", "published", ""},
        {"priya@shiftgrid.io", "ER", 5, "07:00", "15:30", 30, "morning", "draft", ""},
        {"devon@shiftgrid.io", "ER", 0, "23:00", "07:30", 30, "night", "published", "Night ER"},
        {"devon@shiftgrid.io", "ER", 2, "23:00", "07:30", 30, "night", "published", "Night ER"},
        {"devon@shiftgrid.io", "ER", 4, "23:00", "07:30", 30, "night", "draft", "Night ER"},
        # ICU
        {"hannah@shiftgrid.io", "ICU", 0, "07:00", "19:30", 30, "morning", "published", "ICU Lead"},
        {"hannah@shiftgrid.io", "ICU", 2, "07:00", "19:30", 30, "morning", "published", ""},
        {"hannah@shiftgrid.io", "ICU", 4, "07:00", "19:30", 30, "morning", "draft", ""},
        {"kenji@shiftgrid.io", "ICU", 1, "19:00", "07:30", 30, "night", "published", "ICU Night"},
        {"kenji@shiftgrid.io", "ICU", 3, "19:00", "07:30", 30, "night", "published", "ICU Night"},
        {"kenji@shiftgrid.io", "ICU", 5, "19:00", "07:30", 30, "night", "draft", ""},
        {"sofia@shiftgrid.io", "ICU", 0, "08:00", "16:30", 30, "morning", "published", "Vent rounds"},
        {"sofia@shiftgrid.io", "ICU", 2, "08:00", "16:30", 30, "morning", "published", ""},
        {"sofia@shiftgrid.io", "ICU", 3, "08:00", "16:30", 30, "morning", "draft", ""},
        # Front Desk
        {"liam@shiftgrid.io", "DESK", 0, "07:00", "15:30", 30, "morning", "published", ""},
        {"liam@shiftgrid.io", "DESK", 1, "07:00", "15:30", 30, "morning", "published", ""},
        {"liam@shiftgrid.io", "DESK", 2, "07:00", "15:30", 30, "morning", "published", ""},
        {"amara@shiftgrid.io", "DESK", 1, "13:00", "21:30", 30, "afternoon", "published", ""},
        {"amara@shiftgrid.io", "DESK", 3, "07:00", "15:30", 30, "morning", "draft", ""},
        {"amara@shiftgrid.io", "DESK", 4, "07:00", "15:30", 30, "morning", "draft", ""},
        # Pharmacy
        {"claire@shiftgrid.io", "PHARM", 0, "08:00", "16:30", 30, "morning", "published", ""},
        {"claire@shiftgrid.io", "PHARM", 1, "08:00", "16:30", 30, "morning", "published", ""},
        {"claire@shiftgrid.io", "PHARM", 2, "08:00", "16:30", 30, "morning", "published", ""},
        {"claire@shiftgrid.io", "PHARM", 3, "08:00", "16:30", 30, "morning", "draft", ""},
        {"mateo@shiftgrid.io", "PHARM", 0, "10:00", "18:30", 30, "afternoon", "published", ""},
        {"mateo@shiftgrid.io", "PHARM", 2, "10:00", "18:30", 30, "afternoon", "published", ""},
        {"mateo@shiftgrid.io", "PHARM", 4, "10:00", "18:30", 30, "afternoon", "draft", ""},
        # Logistics
        {"noah@shiftgrid.io", "OPS", 0, "06:00", "14:30", 30, "morning", "published", "Cold-chain delivery"},
        {"noah@shiftgrid.io", "OPS", 1, "06:00", "14:30", 30, "morning", "published", ""},
        {"noah@shiftgrid.io", "OPS", 3, "06:00", "14:30", 30, "morning", "draft", ""},
        {"noah@shiftgrid.io", "OPS", 4, "06:00", "14:30", 30, "morning", "draft", ""},
        # Open shifts ready for 1-click claiming OR Auto-Fill Open Shifts Queue Job!
        {nil, "ER", 2, "15:00", "23:30", 30, "afternoon", "open", "Urgent triage coverage"},
        {nil, "ER", 5, "15:00", "23:30", 30, "afternoon", "open", "Weekend ER"},
        {nil, "ICU", 6, "07:00", "19:30", 30, "morning", "open", "Sunday ICU"},
        {nil, "DESK", 5, "08:00", "16:30", 30, "morning", "open", "Saturday intake"},
        {nil, "PHARM", 5, "09:00", "17:30", 30, "morning", "open", "Weekend pharmacy"}
      ]

      shift_ids =
        Enum.map(seed_shifts, fn {email, dept_code, d_off, start_t, end_t, brk, type, status, notes} ->
          Db.table("shifts")
          |> Query.insert_get_id(%{
            "employee_id" => if(email != nil, do: emp_ids[email], else: nil),
            "department_id" => dept_ids[dept_code],
            "work_date" => day.(d_off),
            "start_time" => start_t,
            "end_time" => end_t,
            "break_mins" => brk,
            "shift_type" => type,
            "status" => status,
            "notes" => notes
          })
          |> String.to_integer()
        end)

      # Seed approved & pending time-off (includes an approved PTO so conflict engine can demonstrate blocking!)
      Db.table("time_off")
      |> Query.insert(%{
        "employee_id" => emp_ids["liam@shiftgrid.io"],
        "start_date" => day.(4),
        "end_date" => day.(5),
        "type" => "pto",
        "reason" => "Family wedding out of town",
        "status" => "approved",
        "reviewed_by" => "Elena Vance",
        "created_at" => now - 86_400 * 3
      })

      Db.table("time_off")
      |> Query.insert(%{
        "employee_id" => emp_ids["sofia@shiftgrid.io"],
        "start_date" => day.(5),
        "end_date" => day.(6),
        "type" => "pto",
        "reason" => "Personal weekend travel",
        "status" => "pending",
        "reviewed_by" => nil,
        "created_at" => now - 7200
      })

      Db.table("time_off")
      |> Query.insert(%{
        "employee_id" => emp_ids["mateo@shiftgrid.io"],
        "start_date" => day.(8),
        "end_date" => day.(9),
        "type" => "sick",
        "reason" => "Dental surgery follow-up",
        "status" => "pending",
        "reviewed_by" => nil,
        "created_at" => now - 3600
      })

      # Seed pending shift swap requests
      Db.table("swap_requests")
      |> Query.insert(%{
        "shift_id" => Enum.at(shift_ids, 10),
        "requester_id" => emp_ids["priya@shiftgrid.io"],
        "target_employee_id" => emp_ids["devon@shiftgrid.io"],
        "reason" => "Childcare conflict Thursday evening",
        "status" => "pending",
        "reviewed_by" => nil,
        "created_at" => now - 5400
      })

      Db.table("swap_requests")
      |> Query.insert(%{
        "shift_id" => Enum.at(shift_ids, 27),
        "requester_id" => emp_ids["amara@shiftgrid.io"],
        "target_employee_id" => emp_ids["liam@shiftgrid.io"],
        "reason" => "Evening certification class",
        "status" => "pending",
        "reviewed_by" => nil,
        "created_at" => now - 1800
      })

      audit("Elena Vance", "seed", "Initialized ShiftGrid workspace with 5 departments, 12 staff, and weekly schedule.")
      :ok
    end
  end

  defp csv_quote(v) do
    "\"" <> String.replace(v, "\"", "\"\"") <> "\""
  end

  defp fmt_fixed(n, decimals) do
    :erlang.float_to_binary(to_float(n), decimals: decimals)
  end

  defp fmt_money(n, decimals) do
    fixed = fmt_fixed(abs(to_float(n)), decimals)
    neg = if to_float(n) < 0, do: "-", else: ""

    case String.split(fixed, ".") do
      [int_part, frac_part] -> neg <> group_thousands(int_part) <> "." <> frac_part
      [int_part] -> neg <> group_thousands(int_part)
    end
  end

  defp group_thousands(digits) do
    digits
    |> String.reverse()
    |> String.graphemes()
    |> Enum.chunk_every(3)
    |> Enum.map_join(",", &Enum.join/1)
    |> String.reverse()
  end

  defp fmt_clean(f) when is_float(f) do
    if f == Float.floor(f), do: Integer.to_string(trunc(f)), else: :erlang.float_to_binary(f, decimals: 1)
  end

  defp fmt_clean(v), do: to_string(v)

  defp to_int(v) when is_integer(v), do: v
  defp to_int(v) when is_float(v), do: trunc(v)

  defp to_int(v) when is_binary(v) do
    case Integer.parse(String.trim(v)) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp to_int(_), do: 0

  defp to_float(v) when is_float(v), do: v
  defp to_float(v) when is_integer(v), do: v * 1.0

  defp to_float(v) when is_binary(v) do
    case Float.parse(String.trim(v)) do
      {f, _} -> f
      :error -> 0.0
    end
  end

  defp to_float(_), do: 0.0
end
