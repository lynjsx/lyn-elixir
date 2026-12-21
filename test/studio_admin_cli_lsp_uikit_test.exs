defmodule Lyn.StudioAdminCliLspUiKitTest do
  use ExUnit.Case, async: false

  alias Lyn.Admin
  alias Lyn.Admin.AdminPanel
  alias Lyn.Auth
  alias Lyn.Auth.Session
  alias Lyn.Cli.Application, as: CLI
  alias Lyn.Config.Env
  alias Lyn.Db
  alias Lyn.Db.{Schema, Table}
  alias Lyn.Dev.{ErrorPage, Hmr}
  alias Lyn.Http.{App, Request}
  alias Lyn.Lsp.Server, as: LspServer
  alias Lyn.Permissions
  alias Lyn.Project
  alias Lyn.Runtime.{ComponentRegistry, ServerRegistry}
  alias Lyn.State
  alias Lyn.Ui.UiKit

  setup do
    State.reset_request_state()
    Env.reset()
    Db.disconnect()
    Auth.reset()
    Admin.reset()
    Permissions.reset()
    ComponentRegistry.reset()
    ServerRegistry.reset()
    Session.reset()

    on_exit(fn ->
      State.reset_request_state()
      Env.reset()
      Db.disconnect()
      Auth.reset()
      Admin.reset()
      Permissions.reset()
      ComponentRegistry.reset()
      ServerRegistry.reset()
      Session.reset()
    end)

    :ok
  end

  describe "Studio (/_lyn/studio), HMR & ErrorPage" do
    test "H-01: refuses production, non-loopback peer, DNS rebinding Host, and cross-site calls" do
      proj = Project.from_dir("examples/board")
      Project.boot(proj)
      app = App.new(proj) |> App.hot()

      r_remote = Request.new(method: "GET", path: "/_lyn/studio", raw_peer: "203.0.113.5", ip: "203.0.113.5", headers: %{"host" => "localhost"})
      assert App.handle(app, r_remote).status == 403

      r_rebind = Request.new(method: "GET", path: "/_lyn/studio", raw_peer: "127.0.0.1", headers: %{"host" => "evil.com"})
      assert App.handle(app, r_rebind).status == 403

      r_ok = Request.new(method: "GET", path: "/_lyn/studio", raw_peer: "127.0.0.1", headers: %{"host" => "127.0.0.1:8080"})
      resp = App.handle(app, r_ok)
      assert resp.status == 200
      assert String.contains?(resp.body, "Studio")

      api_hdrs = %{"host" => "127.0.0.1:8080", "x-lyn-studio" => "1", "sec-fetch-site" => "same-origin"}
      ov = App.handle(app, Request.new(method: "GET", path: "/_lyn/studio/api/overview", raw_peer: "127.0.0.1", headers: api_hdrs))
      assert ov.status == 200
      assert JSON.decode!(ov.body)["pages"] == 1

      # .env: a secret's middle is hidden in the overview; Unmask and Copy fetch it with a POST from Studio's page only
      secret = "sk_live_0123456789abcdef3f9a"
      Env.set("STRIPE_SECRET", secret)
      Env.set("APP_NAME", "Board")
      System.put_env("LYN_TEST_PROCESS_ONLY_KEY", "from-process")
      on_exit(fn -> System.delete_env("LYN_TEST_PROCESS_ONLY_KEY") end)
      ov2 = App.handle(app, Request.new(method: "GET", path: "/_lyn/studio/api/overview", raw_peer: "127.0.0.1", headers: api_hdrs))
      env_rows = Map.new(JSON.decode!(ov2.body)["env"], &{&1["key"], &1})
      assert env_rows["STRIPE_SECRET"] == %{"key" => "STRIPE_SECRET", "value" => "sk_l••••••••3f9a", "masked" => true}
      assert env_rows["APP_NAME"]["masked"] == false and env_rows["APP_NAME"]["value"] == "Board"
      refute String.contains?(ov2.body, secret)

      reveal = fn method, hdrs, key ->
        App.handle(app, Request.new(method: method, path: "/_lyn/studio/api/env/reveal", raw_peer: "127.0.0.1",
          headers: Map.put(hdrs, "content-type", "application/json"), body: JSON.encode!(%{"key" => key})))
      end
      shown = reveal.("POST", api_hdrs, "STRIPE_SECRET")
      assert shown.status == 200
      assert JSON.decode!(shown.body) == %{"key" => "STRIPE_SECRET", "value" => secret}
      assert reveal.("GET", api_hdrs, "STRIPE_SECRET").status == 405
      assert reveal.("POST", Map.delete(api_hdrs, "x-lyn-studio"), "STRIPE_SECRET").status == 403
      assert reveal.("POST", Map.put(api_hdrs, "sec-fetch-site", "cross-site"), "STRIPE_SECRET").status == 403
      assert reveal.("POST", Map.put(api_hdrs, "origin", "https://evil.example"), "STRIPE_SECRET").status == 403
      assert reveal.("POST", api_hdrs, "LYN_TEST_PROCESS_ONLY_KEY").status == 404
      assert reveal.("POST", api_hdrs, "NOT_LOADED_ANYWHERE").status == 404

      rt = App.handle(app, Request.new(method: "GET", path: "/_lyn/studio/api/routes", raw_peer: "127.0.0.1", headers: api_hdrs))
      assert rt.status == 200

      diag = App.handle(app, Request.new(method: "GET", path: "/_lyn/studio/api/diagnostics", raw_peer: "127.0.0.1", headers: api_hdrs))
      assert diag.status == 200

      no_hdr = App.handle(app, Request.new(method: "GET", path: "/_lyn/studio/api/overview", raw_peer: "127.0.0.1", headers: %{"host" => "127.0.0.1:8080"}))
      assert no_hdr.status == 403

      Env.set("LYN_ENV", "production")
      assert_raise RuntimeError, ~r/production/, fn -> App.hot(App.new(proj)) end
    end

    test "HMR JSON & SSE responses and ErrorPage redacts sensitive headers" do
      proj = Project.from_dir("examples/board")
      hmr = Hmr.new(proj)
      resp = Hmr.response(hmr, Request.new(method: "GET", path: "/_lyn/hmr"))
      assert resp.status == 200
      hmr_json = JSON.decode!(resp.body)
      assert is_binary(hmr_json["code"]) and is_binary(hmr_json["css"])

      sse = Hmr.response(hmr, Request.new(method: "GET", path: "/_lyn/hmr", headers: %{"accept" => "text/event-stream"}))
      assert String.contains?(sse.headers["Content-Type"], "text/event-stream")

      err_req = Request.new(method: "GET", path: "/", headers: %{"authorization" => "Bearer top-secret", "cookie" => "sid=secret123"})
      err_resp = ErrorPage.render(%RuntimeError{message: "boom"}, [], err_req, proj)
      assert err_resp.status == 500
      refute String.contains?(err_resp.body, "top-secret")
      refute String.contains?(err_resp.body, "secret123")
    end
  end

  describe "Application Admin Console (/_lyn/admin) & RBAC APIs" do
    test "fail-closed in prod, dev-login, schema discovery, invoke, and RBAC CRUD APIs" do
      Db.connect("sqlite::memory:")
      Permissions.ensure_tables()

      Schema.create("users", fn t ->
        t
        |> Table.id()
        |> Table.string("name")
        |> Table.string("email")
        |> Table.unique_col()
        |> Table.string("password")
        |> Table.string("role")
        |> Table.default("member")
      end)

      Db.table("users")
      |> Lyn.Db.Query.insert(%{
        "name" => "Root",
        "email" => "root@test.local",
        "password" => Auth.hash("pw123456"),
        "role" => "admin"
      })

      proj = Project.from_dir("examples/board")
      Project.boot(proj)

      Admin.group("Ops", slug: "ops", icon: "activity")
      Admin.register("ping", fn %{"msg" => m} -> %{"echo" => m} end, group: "ops", label: "Ping", display: "json")

      Env.set("LYN_ENV", "production")
      prod_panel = AdminPanel.new(proj)
      assert AdminPanel.handle(prod_panel, Request.new(method: "GET", path: "/_lyn/admin", raw_peer: "127.0.0.1")).status == 403
      Env.reset()

      app = App.new(proj) |> App.admin(title: "Test Admin", allow_loopback_dev: true)
      hdrs = %{"host" => "127.0.0.1:8080", "x-lyn-admin" => "1", "sec-fetch-site" => "same-origin", "content-type" => "application/json"}

      assert App.handle(app, Request.new(method: "GET", path: "/_lyn/admin", raw_peer: "127.0.0.1", headers: %{"host" => "127.0.0.1:8080"})).status == 302
      assert App.handle(app, Request.new(method: "GET", path: "/_lyn/admin/api/schema", raw_peer: "127.0.0.1", headers: hdrs)).status == 401

      login_resp = App.handle(app, Request.new(method: "POST", path: "/_lyn/admin/api/dev-login", raw_peer: "127.0.0.1", headers: hdrs, body: "{}"))
      assert login_resp.status == 200
      cookies = extract_cookies(login_resp.cookies)

      schema_resp = App.handle(app, Request.new(method: "GET", path: "/_lyn/admin/api/schema", raw_peer: "127.0.0.1", headers: hdrs, cookies: cookies))
      assert schema_resp.status == 200
      schema = JSON.decode!(schema_resp.body)
      assert Enum.any?(schema["items"], &(&1["id"] == "registered:ping"))

      inv_resp = App.handle(app, Request.new(method: "POST", path: "/_lyn/admin/api/invoke", raw_peer: "127.0.0.1", headers: hdrs, cookies: cookies, body: JSON.encode!(%{"id" => "registered:ping", "args" => %{"msg" => "hi"}})))
      assert inv_resp.status == 200
      assert JSON.decode!(inv_resp.body)["result"] == %{"echo" => "hi"}

      role_resp = App.handle(app, Request.new(method: "POST", path: "/_lyn/admin/api/rbac/roles", raw_peer: "127.0.0.1", headers: hdrs, cookies: cookies, body: JSON.encode!(%{"name" => "QA", "permissions" => ["tasks.read"]})))
      assert role_resp.status == 200
      assert JSON.decode!(role_resp.body)["role"]["permissionCount"] == 1
    end
  end

  describe "UiKit, LSP & CLI" do
    test "UiKit lists all 4 built-in components and copies them into a project" do
      cat = UiKit.catalog()
      names = Enum.map(cat, & &1["name"])

      for expected <- ~w(DataTable Pagination VirtualList CrudPanel) do
        assert expected in names
      end

      tmp = Path.join(System.tmp_dir!(), "lyn_uikit_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf!(tmp) end)

      path = UiKit.add("DataTable", Path.join(tmp, "ui/components"))
      assert File.regular?(path)
    end

    test "LSP 3.17 handles initialize, didOpen diagnostics, completion, and documentSymbol" do
      st = %{docs: %{}, shutdown: false, exit: false}
      {[init_resp], st} = LspServer.handle_message(%{"jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => %{}}, st)
      assert init_resp["result"]["capabilities"]["hoverProvider"] == true

      uri = "file:///tmp/demo.lynx"
      good_src = "def greet(name) do\n  \"hi \#{name}\"\nend\n\ndef Demo() do\n  c = state(0)\n  <button onClick={fn -> c = c + 1 end}>{c}</button>\nend\n"
      {[diags], st} = LspServer.handle_message(%{"jsonrpc" => "2.0", "method" => "textDocument/didOpen", "params" => %{"textDocument" => %{"uri" => uri, "text" => good_src}}}, st)
      assert diags["params"]["diagnostics"] == []

      {[syms], st} = LspServer.handle_message(%{"jsonrpc" => "2.0", "id" => 2, "method" => "textDocument/documentSymbol", "params" => %{"textDocument" => %{"uri" => uri}}}, st)
      assert length(syms["result"]) == 2

      {[comp], _st} = LspServer.handle_message(%{"jsonrpc" => "2.0", "id" => 3, "method" => "textDocument/completion", "params" => %{"textDocument" => %{"uri" => uri}, "position" => %{"line" => 5, "character" => 2}}}, st)
      assert is_list(comp["result"]["items"])
    end

    test "CLI scaffolds all 4 presets, checks, makes resources, and generates service keys" do
      tmp = Path.join(System.tmp_dir!(), "lyn_cli_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      on_exit(fn -> File.rm_rf!(tmp) end)

      for preset <- ~w(minimal default api saas) do
        app_dir = Path.join(tmp, "proj_#{preset}")
        assert 0 == CLI.run(["new", app_dir, "--preset=#{preset}"])
        assert File.regular?(Path.join(app_dir, "lyn.json"))
        assert 0 == CLI.run(["check", app_dir])
      end

      app_dir = Path.join(tmp, "proj_default")
      assert 0 == CLI.run(["make", "Reports", "--page", app_dir])
      assert 0 == CLI.run(["make", "Badge", app_dir])
      assert 0 == CLI.run(["make:model", "Invoice", app_dir])
      assert 0 == CLI.run(["service:keygen"])
    end
  end

  defp extract_cookies(list) do
    Map.new(list, fn header ->
      [pair | _] = String.split(header, ";", parts: 2)
      [k, v] = String.split(pair, "=", parts: 2)
      {String.trim(k), String.trim(v)}
    end)
  end
end
