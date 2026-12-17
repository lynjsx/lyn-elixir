# ShiftGrid — Zero-JS Employee Shift Roster & Scheduling (Lyn Elixir Showcase)

A complex, full-stack Employee Shift Roster Management & Scheduling application built **100% in pure Elixir (`.lynx`) and CSS** — **zero JavaScript files, zero `<script>` tags, zero `async`/`await`, zero Node.js**.

## Run Locally

```bash
./bin/lynx serve examples/roster --port 8080
```

Then open:
- **App:** http://127.0.0.1:8080
- **Lyn Studio (DB, Queue, Auth Impersonator, Profiler):** http://127.0.0.1:8080/_lyn/studio

Demo password for all accounts: `demo1234` (auto-signed-in as Operations Manager `Elena Vance`; use **Switch Role** in the sidebar to test Lead/Staff permissions or **Sign Out** to visit `/login`).

## Lyn Capabilities Demonstrated

| Feature | Where Used |
| --- | --- |
| **Zero-`async`/`await` Server Functions** | All mutations (`save_shift`, `claim_open_shift`, `publish_week`, `review_swap`, etc.) called as plain synchronous Elixir inside event handlers |
| **Reactive `call()` Wrapper** | `{data, status, err, loading, run, progress} = call(...)` for `/api/roster/forecast`, `/api/holidays`, live external `https://date.nager.at/api/v3/PublicHolidays/...` sync, and Queue job dispatch/drain |
| **Reactive `Page.*` APIs** | Reactive `Page.title()` (live open-shift & pending counts), reactive `Page.head()` (dark-mode `<meta name="theme-color">` & theme `<style>`), reactive `Page.path()` (active sidebar nav across SPA navigations), `Page.redirect("/login")` |
| **Shallow SPA URL Updates + `lyn:popstate`** | Department filters (`?dept=ER`), employee search (`?q=...`), and Grid/Coverage view toggles (`?view=coverage`) update the URL via `navigate(..., shallow: true, replace: true)` without refetching HTML |
| **Realtime `live()` Subscriptions** | Auto-tracked `live(Actions.list_week_roster(...))`, `live(Actions.list_requests())`, `live(Actions.list_staff_directory())`, `live(Actions.get_analytics(...))`, `live(Actions.pending_approvals_count())`, and `live("job:#{jobId}", Actions.get_job_progress(jobId))` |
| **Durable Queue + Live Job Progress** | Constraint-aware **Auto-Fill Open Shifts** (`auto_schedule_week`) & **Weekly Payroll CSV Export** (`export_payroll_csv`) with real-time progress bars on `/jobs/{jobId}` |
| **SQLite + Migrations + ActiveRecord ORM** | 6 normalized tables (`departments`, `employees`, `shifts`, `swap_requests`, `time_off`, `audit_logs`), transactional saves, overlap/PTO/rest-gap/overtime compliance engine |
| **Shared `context()` Across Islands** | Persistent dark/light theme (`context("theme", "light")`) and global toast banner (`context("toast", "")`) |
| **Z-Index Layer Manager** | `ZIndex.layer("toast")`, `ZIndex.next("modal")`, `ZIndex.release("modal", ...)` for Shift & Employee modals |
| **Auth, Gates & Studio Impersonation** | Role-based `manage_roster` gate, `Auth.hash`/`verify`, 1-click role switcher, and Lyn Studio account impersonation |
| **REST Endpoints (`@route`)** | `/api/health`, `/api/holidays`, `/api/roster/forecast`, `/api/payroll/{jobId}/download` |
