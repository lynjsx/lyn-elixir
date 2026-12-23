defmodule Lyn.DemoAppsTest do
  @moduledoc """
  End-to-end integration tests verifying all 7 `phpeir`-parity demo apps:
  1. `examples/app.lynx` — Lyn Showcase
  2. `examples/board` — Team Task Board
  3. `examples/site` — Multi-page Tea Shop Site
  4. `examples/forum` — Agora Community Forum (SQLite FTS5, Markdown, Mod Console, API v1, RSS)
  5. `examples/coop` — Bayfront Cooperative (14 SQLite tables, 15 pages, 9 portals, API v1, CSV ledger)
  6. `examples/roster` — ShiftGrid Staff Scheduling (6 SQLite tables, conflicts, auto-schedule & payroll queue)
  7. `examples/kanban` — SprintFlow Flagship Kanban (8 SQLite tables, DnD move/reorder, Admin Console, RBAC, Studio)
  """
  use ExUnit.Case, async: false

  # Each test compiles a whole app: over a minute on a busy CI computer
  @moduletag timeout: 300_000

  alias Lyn.{Admin, Auth, Db, Live, Permissions, Project, Queue, Schedule, State, Storage}
  alias Lyn.Auth.Session
  alias Lyn.Config.Env
  alias Lyn.Http.{App, Request}
  alias Lyn.Mail.Mailer
  alias Lyn.Runtime.{ComponentRegistry, ServerRegistry}
  alias Lyn.Testing.{AppTester, TestResponse}

  setup do
    reset_all()
    on_exit(fn -> reset_all() end)
    :ok
  end

  defp reset_all do
    State.reset_request_state()
    Env.reset()
    Db.reset()
    Auth.reset()
    Admin.reset()
    Permissions.reset()
    Live.reset()
    Queue.reset()
    Schedule.reset()
    Mailer.reset()
    Storage.reset()
    ComponentRegistry.reset()
    ServerRegistry.reset()
    Session.reset()
    State.clear_global(:project)
  end

  defp with_temp_env(var_name, fun) do
    dir = Path.join(System.tmp_dir!(), "lynx_demo_test_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    prev = System.get_env(var_name)
    System.put_env(var_name, dir)

    try do
      fun.(dir)
    after
      Db.reset()
      if prev, do: System.put_env(var_name, prev), else: System.delete_env(var_name)
      File.rm_rf!(dir)
    end
  end

  test "1. examples/app.lynx single-file showcase SSR + direct server RPC" do
    proj = Project.from_file("examples/app.lynx")
    Project.boot(proj)
    t = AppTester.new(App.new(proj))

    resp = AppTester.get(t, "/")
    assert TestResponse.status(resp) == 200
    body = TestResponse.body(resp)
    assert String.contains?(body, "Lyn Showcase")
    assert String.contains?(body, "Reactive Counter")
    assert String.contains?(body, "Interactive Todo List")
    assert String.contains?(body, "Server Function (RPC)")

    rpc = AppTester.rpc(t, "App.ping_server", ["Ada"])
    assert TestResponse.status(rpc) == 200
    assert String.contains?(TestResponse.json(rpc)["result"], "received \"Ada\"")
  end

  test "2. examples/board team task board SSR + verbatim board.css + interactive island" do
    proj = Project.from_dir("examples/board")
    Project.boot(proj)
    t = AppTester.new(App.new(proj))

    resp = AppTester.get(t, "/")
    assert TestResponse.status(resp) == 200
    body = TestResponse.body(resp)
    assert String.contains?(body, "Sprint board")
    assert String.contains?(body, "Sign-up form")
    assert String.contains?(body, "/board.css")

    css = AppTester.get(t, "/board.css")
    assert TestResponse.status(css) == 200
    assert String.contains?(TestResponse.header(css, "content-type") || "", "text/css")
    assert byte_size(TestResponse.body(css)) == 2370
  end

  test "3. examples/site multi-page tea shop, dynamic product detail, /products/tea redirect, /about, and 404" do
    proj = Project.from_dir("examples/site")
    Project.boot(proj)
    t = AppTester.new(App.new(proj))

    home = AppTester.get(t, "/")
    assert TestResponse.status(home) == 200
    assert String.contains?(TestResponse.body(home), "Tea shop")
    assert String.contains?(TestResponse.body(home), "Tea, and things to make it in.")

    products = AppTester.get(t, "/products")
    assert TestResponse.status(products) == 200
    assert String.contains?(TestResponse.body(products), "Green tea")

    detail = AppTester.get(t, "/products/green-tea")
    assert TestResponse.status(detail) == 200
    assert String.contains?(TestResponse.body(detail), "Green tea")

    redir = AppTester.get(t, "/products/tea")
    assert TestResponse.status(redir) == 302
    assert TestResponse.header(redir, "location") == "/products/green-tea"

    about = AppTester.get(t, "/about")
    assert TestResponse.status(about) == 200
    assert String.contains?(TestResponse.body(about), "About")

    nf = AppTester.get(t, "/no-such-page")
    assert TestResponse.status(nf) == 404
    assert String.contains?(TestResponse.body(nf), "Nothing here")

    css = AppTester.get(t, "/site.css")
    assert TestResponse.status(css) == 200
    assert byte_size(TestResponse.body(css)) == 743
  end

  test "4. examples/forum Agora community forum SSR + FTS5 search + API v1 + RSS feed" do
    with_temp_env("FORUM_DATA_DIR", fn _dir ->
      proj = Project.from_dir("examples/forum")
      Project.boot(proj)
      t = AppTester.new(App.new(proj))

      for path <- ["/", "/categories", "/tags", "/leaderboard", "/search?q=sqlite", "/login", "/signup"] do
        r = AppTester.get(t, path)
        assert TestResponse.status(r) == 200, "Expected 200 for #{path}, got #{TestResponse.status(r)}"
      end

      home = AppTester.get(t, "/")
      assert String.contains?(TestResponse.body(home), "Agora")
      assert String.contains?(TestResponse.body(home), "/style.css")

      css = AppTester.get(t, "/style.css")
      assert TestResponse.status(css) == 200
      assert byte_size(TestResponse.body(css)) == 55_345

      api_threads = AppTester.get(t, "/api/v1/threads")
      assert TestResponse.status(api_threads) == 200
      payload = TestResponse.json(api_threads)
      assert is_list(payload["threads"]) and length(payload["threads"]) >= 5

      api_search = AppTester.get(t, "/api/v1/search?q=sqlite")
      assert TestResponse.status(api_search) == 200
      assert is_list(TestResponse.json(api_search)["results"])

      rss = AppTester.get(t, "/feed.xml")
      assert TestResponse.status(rss) == 200
      assert String.contains?(TestResponse.body(rss), "<rss")

      nf = AppTester.get(t, "/does-not-exist")
      assert TestResponse.status(nf) == 404
    end)
  end

  test "5. examples/coop Bayfront Cooperative auth + portals + API v1 + ledger CSV" do
    with_temp_env("COOP_DATA_DIR", fn _dir ->
      proj = Project.from_dir("examples/coop")
      Project.boot(proj)
      t = AppTester.new(App.new(proj))

      # Unauthenticated redirects to /login
      guest_home = AppTester.get(t, "/")
      assert TestResponse.status(guest_home) == 302
      assert TestResponse.header(guest_home, "location") == "/login"

      login_page = AppTester.get(t, "/login")
      assert TestResponse.status(login_page) == 200
      assert String.contains?(TestResponse.body(login_page), "BayaniCoop Portal")

      css = AppTester.get(t, "/style.css")
      assert TestResponse.status(css) == 200
      assert byte_size(TestResponse.body(css)) == 10_311

      # Public API v1 endpoints
      summary = AppTester.get(t, "/api/v1/summary")
      assert TestResponse.status(summary) == 200
      assert is_map(TestResponse.json(summary))

      quote_r = AppTester.get(t, "/api/v1/loan-quote?configId=1&principal=20000&termMonths=12")
      assert TestResponse.status(quote_r) == 200
      assert length(TestResponse.json(quote_r)["schedule"]) == 12

      # Sign in via RPC and verify signed-in portal routes
      signin = AppTester.rpc(t, "Coop.Ui.Actions.Auth.sign_in", ["elena@coop.local", "coop1234"])
      assert TestResponse.status(signin) == 200

      t_authed =
        Enum.reduce(signin.response.cookies, t, fn hdr, acc ->
          [pair | _] = String.split(hdr, ";", parts: 2)
          [k, v] = String.split(pair, "=", parts: 2)
          AppTester.with_cookie(acc, String.trim(k), String.trim(v))
        end)

      for path <- ["/", "/balances", "/savings", "/loans", "/appliances", "/store", "/raffles", "/approvals", "/employees", "/board", "/petty-cash"] do
        r = AppTester.get(t_authed, path)
        assert TestResponse.status(r) == 200, "Expected 200 for #{path}, got #{TestResponse.status(r)}"
      end

      csv = AppTester.get(t_authed, "/export/ledger.csv")
      assert TestResponse.status(csv) == 200
      assert String.contains?(TestResponse.header(csv, "content-type") || "", "text/csv")
    end)
  end

  test "6. examples/roster ShiftGrid scheduling, forecast API, and payroll CSV queue job" do
    with_temp_env("ROSTER_DATA_DIR", fn _dir ->
      proj = Project.from_dir("examples/roster")
      Project.boot(proj)
      t = AppTester.new(App.new(proj))

      for path <- ["/", "/requests", "/staff", "/analytics", "/login"] do
        r = AppTester.get(t, path)
        assert TestResponse.status(r) == 200, "Expected 200 for #{path}, got #{TestResponse.status(r)}"
      end

      home = AppTester.get(t, "/")
      assert String.contains?(TestResponse.body(home), "ShiftGrid")
      assert String.contains?(TestResponse.body(home), "/style.css")

      css = AppTester.get(t, "/style.css")
      assert TestResponse.status(css) == 200
      assert byte_size(TestResponse.body(css)) == 17_915

      health = AppTester.get(t, "/api/health")
      assert TestResponse.status(health) == 200
      assert TestResponse.json(health)["app"] == "ShiftGrid"
      assert TestResponse.json(health)["employees"] == 12

      forecast = AppTester.get(t, "/api/roster/forecast")
      assert TestResponse.status(forecast) == 200
      assert TestResponse.json(forecast)["openCount"] >= 1

      # Queue payroll export job, process worker, inspect job monitor & download CSV
      week_start = apply(Roster.App.Scheduler, :monday_of, [])
      job_rpc = AppTester.rpc(t, "Roster.Ui.Actions.RosterActions.dispatch_payroll_export", [week_start])
      assert TestResponse.status(job_rpc) == 200
      job_id = TestResponse.json(job_rpc)["result"]["jobId"]
      assert is_integer(job_id) and job_id > 0

      work_rpc = AppTester.rpc(t, "Roster.Ui.Actions.RosterActions.process_queued_jobs", [3])
      assert TestResponse.status(work_rpc) == 200

      job_page = AppTester.get(t, "/jobs/#{job_id}")
      assert TestResponse.status(job_page) == 200
      assert String.contains?(TestResponse.body(job_page), "COMPLETED")

      csv = AppTester.get(t, "/api/payroll/#{job_id}/download")
      assert TestResponse.status(csv) == 200
      assert String.contains?(TestResponse.header(csv, "content-type") || "", "text/csv")
    end)
  end

  test "7. examples/kanban flagship SprintFlow board: SSR, DnD RPC move/reorder, Admin Console, RBAC & Studio" do
    with_temp_env("KANBAN_DATA_DIR", fn _dir ->
      proj = Project.from_dir("examples/kanban")
      Project.boot(proj)
      app = App.new(proj) |> App.hot() |> App.admin(title: "SprintFlow Admin", allow_loopback_dev: true)
      t = AppTester.new(app)

      for path <- ["/", "/?project=API", "/?project=MOB", "/sprints", "/team", "/insights", "/login"] do
        r = AppTester.get(t, path)
        assert TestResponse.status(r) == 200, "Expected 200 for #{path}, got #{TestResponse.status(r)}"
      end

      home = AppTester.get(t, "/")
      assert String.contains?(TestResponse.body(home), "SprintFlow Core")
      assert String.contains?(TestResponse.body(home), "SFL-108")
      assert String.contains?(TestResponse.body(home), "data-col-id")
      assert String.contains?(TestResponse.body(home), "data-task-id")

      css = AppTester.get(t, "/style.css")
      assert TestResponse.status(css) == 200
      assert byte_size(TestResponse.body(css)) == 19_277

      metrics = AppTester.get(t, "/api/projects/metrics?project=SFL")
      assert TestResponse.status(metrics) == 200
      assert TestResponse.json(metrics)["totalTasks"] == 16

      # Studio overview
      st = App.handle(app, Request.new(method: "GET", path: "/_lyn/studio/api/overview", raw_peer: "127.0.0.1", headers: %{"host" => "127.0.0.1:8080", "x-lyn-studio" => "1", "sec-fetch-site" => "same-origin"}))
      assert st.status == 200
      assert JSON.decode!(st.body)["endpoints"] >= 10

      # Admin Console login + schema + RBAC
      hdrs = %{"host" => "127.0.0.1:8080", "x-lyn-admin" => "1", "sec-fetch-site" => "same-origin", "content-type" => "application/json"}
      admin = Lyn.Auth.impersonatable_accounts() |> Enum.find(&(&1["role"] == "admin"))
      login = App.handle(app, Request.new(method: "POST", path: "/_lyn/admin/api/dev-login", raw_peer: "127.0.0.1", headers: hdrs, body: JSON.encode!(%{"id" => admin["id"]})))
      assert login.status == 200

      cookies =
        Map.new(login.cookies, fn h ->
          [pair | _] = String.split(h, ";", parts: 2)
          [k, v] = String.split(pair, "=", parts: 2)
          {String.trim(k), String.trim(v)}
        end)

      schema_r = App.handle(app, Request.new(method: "GET", path: "/_lyn/admin/api/schema", raw_peer: "127.0.0.1", headers: hdrs, cookies: cookies))
      assert schema_r.status == 200
      schema = JSON.decode!(schema_r.body)
      assert schema["counts"]["total"] >= 10

      rbac_r = App.handle(app, Request.new(method: "GET", path: "/_lyn/admin/api/rbac", raw_peer: "127.0.0.1", headers: hdrs, cookies: cookies))
      assert rbac_r.status == 200
      rbac = JSON.decode!(rbac_r.body)
      assert length(rbac["roles"]) == 4

      # RPC quick_create_task + move_kanban_task (cross-column & reorder)
      board = apply(Kanban.Ui.Actions.KanbanActions, :load_kanban_board, ["SFL"])
      col1 = Enum.at(board["columns"], 0)["id"]
      col5 = Enum.at(board["columns"], 4)["id"]
      first_task = Enum.find(board["tasks"], &(&1["column_id"] == col1))

      create_rpc = AppTester.rpc(t, "Kanban.Ui.Actions.KanbanActions.quick_create_task", [board["project"]["id"], col1, "Ship Elixir parity", board["activeSprintId"]])
      assert TestResponse.status(create_rpc) == 200
      assert String.starts_with?(TestResponse.json(create_rpc)["result"]["code"], "SFL-")

      move_rpc = AppTester.rpc(t, "Kanban.Ui.Actions.KanbanActions.move_kanban_task", [first_task["id"], col5, 0])
      assert TestResponse.status(move_rpc) == 200
      assert TestResponse.json(move_rpc)["result"]["moved"] == true
      assert TestResponse.json(move_rpc)["result"]["columnName"] == "Done"
    end)
  end
end
