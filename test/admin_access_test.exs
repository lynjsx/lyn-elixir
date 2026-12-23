defmodule Lyn.AdminAccessTest do
  @moduledoc "Who gets into /_lyn/admin, and who may call what is marked @admin."
  use ExUnit.Case, async: false

  alias Lyn.{Admin, Auth, Db, Permissions, Project, State}
  alias Lyn.Auth.Session
  alias Lyn.Config.Env
  alias Lyn.Db.{Query, Schema, Table}
  alias Lyn.Http.App
  alias Lyn.Testing.{AppTester, TestResponse}

  @admin_headers %{"x-lyn-admin" => "1", "sec-fetch-site" => "same-origin"}
  @iterations 100_000

  setup do
    reset()
    Auth.configure(pbkdf2_iterations: @iterations)
    Db.connect("sqlite::memory:")

    Schema.create("users", fn t ->
      t |> Table.id() |> Table.string("name") |> Table.string("email") |> Table.string("password") |> Table.string("role")
    end)

    for {name, role} <- [{"root", "admin"}, {"mia", "member"}, {"sam", "support"}] do
      Db.table("users")
      |> Query.insert(%{"name" => name, "email" => "#{name}@x.io", "password" => Auth.hash("pw-#{name}"), "role" => role})
    end

    dir = Path.join(System.tmp_dir!(), "lyn_admin_access_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ui/api"))
    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "AdmTest.Ui"}, "pages": false}))

    File.write!(Path.join(dir, "ui/api/ops.lynx"), """
    @admin group: "Ops", type: :action, title: "Purge"
    def purge(days :: integer \\\\ 30) do
      %{"purged" => days, "by" => (Auth.user() || %{})["name"]}
    end

    @admin group: "Ops", type: :action, title: "Purge over REST"
    @route "/api/ops/purge", method: :post
    def purge_rest(days :: integer \\\\ 30) do
      %{"purged" => days}
    end

    @admin group: "Ops", type: :stats, title: "Guarded"
    @auth "admin"
    def guarded() do
      %{"by" => Auth.user()["name"]}
    end

    @admin group: "Ops", type: :stats, title: "Finance", ability: "finance"
    def finance() do
      %{"ok" => true}
    end

    @admin hidden: true
    def not_an_admin_function() do
      "open"
    end

    @admin group: "Ops", type: :stats, title: "Status", public: true
    @route "/api/status"
    def status_page() do
      %{"up" => true}
    end

    def ordinary() do
      "open"
    end

    # What a page calls is open to RPC; the rest isn't known there, whoever asks
    def Calls() do
      <p onClick={fn ->
        purge(1)
        guarded()
        finance()
        not_an_admin_function()
        status_page()
        ordinary()
      end}>x</p>
    end
    """)

    on_exit(fn ->
      reset()
      File.rm_rf!(dir)
    end)

    {:ok, project: Project.from_dir(dir)}
  end

  defp reset do
    Db.reset()
    Auth.reset()
    Admin.reset()
    Permissions.reset()
    Session.reset()
    Env.reset()
    State.reset_all()
  end

  defp production do
    Env.set("LYN_ENV", "production")
    Env.set("APP_KEY", String.duplicate("0123456789abcdef", 4))
  end

  defp row(name), do: Db.table("users") |> Query.where("name", name) |> Query.first()

  # A client with the cookies of a sign-in to the app itself, as a customer has them
  defp signed_in(client, name) do
    State.reset_request_state()
    Auth.login(row(name))
    AppTester.with_cookie(client, Session.cookie_name(), Session.id())
  end

  defp login(client, identity, password) do
    r = AppTester.post(client, "/_lyn/admin/api/login", %{"identity" => identity, "password" => password}, @admin_headers)
    {TestResponse.status(r), with_session(client, r)}
  end

  defp with_session(client, response) do
    Enum.reduce(TestResponse.cookies(response), client, fn header, acc ->
      [name, value] = header |> String.split(";", parts: 2) |> hd() |> String.split("=", parts: 2)
      AppTester.with_cookie(acc, name, value)
    end)
  end

  defp schema(client), do: AppTester.get(client, "/_lyn/admin/api/schema", @admin_headers)
  defp schema_status(client), do: client |> schema() |> TestResponse.status()

  defp add_role(client, name, permissions) do
    client
    |> AppTester.post("/_lyn/admin/api/rbac/roles", %{"name" => name, "permissions" => permissions}, @admin_headers)
    |> TestResponse.status()
  end

  defp ops(client, name, args \\ []), do: AppTester.rpc(client, "AdmTest.Ui.Api.#{name}", args)

  describe "entering the console" do
    test "with a password from the environment, signing in to the app isn't enough", %{project: project} do
      production()
      Env.set("LYN_ADMIN_PASSWORD_HASH", Auth.hash("rootroot"))
      client = project |> App.new() |> App.admin(title: "X") |> AppTester.new()

      for name <- ["mia", "sam", "root"] do
        customer = signed_in(client, name)
        assert schema_status(customer) == 401
        assert add_role(customer, "Boss", ["*"]) == 401
        page = AppTester.get(customer, "/_lyn/admin")
        assert TestResponse.status(page) == 200 and TestResponse.body(page) =~ "Sign In"
      end

      assert {401, _} = login(client, "admin", "wrong")
      assert {200, admin} = login(client, "admin", "rootroot")
      assert schema_status(admin) == 200
      assert add_role(admin, "Boss", ["*"]) == 200
      assert %{"by" => "Admin"} = invoke(admin, "admin_rpc:AdmTest.Ui.Api.purge")
    end

    test "with authenticate: alone, only who it accepts gets in", %{project: project} do
      production()
      check = fn email, password -> if password == "letmein", do: %{"email" => email, "name" => "Staff"}, else: false end
      client = project |> App.new() |> App.admin(authenticate: check) |> AppTester.new()

      assert client |> signed_in("mia") |> schema_status() == 401
      assert {401, _} = login(client, "mia@x.io", "pw-mia")
      assert {200, staff} = login(client, "staff@x.io", "letmein")
      assert schema_status(staff) == 200
    end

    test "with an ability, only those who have it", %{project: project} do
      production()
      Auth.define_gate("console", fn user -> user["role"] == "support" end)
      client = project |> App.new() |> App.admin(ability: "console") |> AppTester.new()

      assert client |> signed_in("sam") |> schema_status() == 200
      assert client |> signed_in("mia") |> schema_status() == 403
      # A role that is called admin has no say when the app names an ability
      assert client |> signed_in("root") |> schema_status() == 403
      assert {403, refused} = login(client, "mia@x.io", "pw-mia")
      assert schema_status(refused) in [401, 403]
      assert {200, sam} = login(client, "sam@x.io", "pw-sam")
      assert schema_status(sam) == 200
    end

    test "with only the users table, an account has to be an administrator's", %{project: project} do
      client = project |> App.new() |> App.admin() |> AppTester.new()

      assert client |> signed_in("mia") |> schema_status() == 401
      assert {403, _} = login(client, "mia@x.io", "pw-mia")
      assert {200, root} = login(client, "root@x.io", "pw-root")
      assert schema_status(root) == 200
    end

    test "nobody, while the database with the accounts can't be read", %{project: project} do
      file = Path.join(System.tmp_dir!(), "lyn_admin_broken_#{System.unique_integer([:positive])}.sqlite")
      File.write!(file, "this is no database, as its first bytes say " <> String.duplicate("x", 200))
      on_exit(fn -> File.rm(file) end)
      me = self()
      Lyn.Runtime.ServerRegistry.configure(logger: fn e, context -> send(me, {:logged, context, e}) end)

      for options <- [[allow_loopback_dev: true], []] do
        t = AppTester.new(project |> App.new() |> App.admin(options))
        # Somebody signed in before it broke, as its administrator
        Db.connect("sqlite:#{file}.fine")
        Schema.create("users", fn u -> u |> Table.id() |> Table.string("email") |> Table.string("password") |> Table.string("role") end, if_not_exists: true)
        Db.connect("sqlite:" <> file)

        for {method, path, body} <- [{:get, "schema", nil}, {:get, "docs", nil}, {:get, "rbac", nil}, {:post, "invoke", %{"id" => "x"}}, {:post, "login", %{"email" => "root@x.io", "password" => "pw-root"}}, {:post, "dev-login", %{"id" => 1}}] do
          response = if method == :get, do: AppTester.get(t, "/_lyn/admin/api/" <> path, @admin_headers), else: AppTester.post(t, "/_lyn/admin/api/" <> path, body, @admin_headers)
          assert {path, 503} == {path, TestResponse.status(response)}
          assert %{"ok" => false, "error" => "The database can't be reached" <> _ = why} = TestResponse.json(response)
          refute why =~ "file is not a database"
          assert_received {:logged, _, %Db.Error{}}
        end

        page = AppTester.get(t, "/_lyn/admin")
        assert TestResponse.status(page) == 403
        assert TestResponse.body(page) =~ "The database can&#039;t be reached"
        refute TestResponse.body(page) =~ "file is not a database"
        # The sign-in page itself needs no accounts
        assert t |> AppTester.get("/_lyn/admin/login") |> TestResponse.status() == 200
      end

      File.rm("#{file}.fine")

      # What doesn't need the accounts goes on: a password of its own, or the app's choice to ask for none
      open = project |> App.new() |> App.admin(allow_loopback_dev: true, require_login: false) |> AppTester.new() |> AppTester.get("/_lyn/admin/api/schema", @admin_headers)
      assert %{"rbacSummary" => %{"permissions" => 0, "roles" => 0, "groups" => 0}} = open |> TestResponse.assert_ok!() |> TestResponse.json()
      Env.set("LYN_ADMIN_PASSWORD", "long-enough-password")
      t = AppTester.new(App.admin(App.new(project), []))
      assert t |> AppTester.get("/_lyn/admin/api/schema", @admin_headers) |> TestResponse.status() == 401
      signed_in = AppTester.post(t, "/_lyn/admin/api/login", %{"email" => "admin", "password" => "long-enough-password"}, @admin_headers)
      assert TestResponse.status(signed_in) == 200
      [cookie | _] = TestResponse.cookies(signed_in)
      ["lyn_session", id] = cookie |> String.split(";") |> hd() |> String.split("=")
      t = AppTester.with_cookie(t, "lyn_session", id)
      assert t |> AppTester.get("/_lyn/admin/api/schema", @admin_headers) |> TestResponse.status() == 200
      rbac = AppTester.get(t, "/_lyn/admin/api/rbac", @admin_headers)
      assert TestResponse.status(rbac) == 503
      assert TestResponse.json(rbac)["error"] =~ "roles and accounts can't be shown"
    end

    test "without a login and a gate, only from the same machine", %{project: project} do
      Db.reset()
      client = project |> App.new() |> App.admin() |> AppTester.new()
      assert schema_status(client) == 200
      assert client |> AppTester.with_ip("192.168.1.50") |> schema_status() == 403
    end

    test "a session ends with the right it came from", %{project: project} do
      client = project |> App.new() |> App.admin() |> AppTester.new()
      {200, root} = login(client, "root@x.io", "pw-root")

      Db.table("users") |> Query.where("name", "root") |> Query.update(%{"role" => "member"})
      assert schema_status(root) == 401
      Db.table("users") |> Query.where("name", "root") |> Query.update(%{"role" => "admin"})
      # (it is over, not on hold)
      assert schema_status(root) == 401
      {200, root} = login(client, "root@x.io", "pw-root")
      assert schema_status(root) == 200
      Db.table("users") |> Query.where("name", "root") |> Query.update(%{"password" => Auth.hash("new")})
      assert schema_status(root) == 401

      Env.set("LYN_ADMIN_PASSWORD", "one-password")
      {200, env} = login(client, "admin", "one-password")
      assert schema_status(env) == 200
      Env.set("LYN_ADMIN_PASSWORD", "another-one")
      assert schema_status(env) == 401
    end
  end

  describe "the localhost sign-in" do
    test "isn't there in production, from elsewhere, or under another name", %{project: project} do
      client = project |> App.new() |> App.admin(allow_loopback_dev: true) |> AppTester.new()
      dev = fn c, body -> AppTester.post(c, "/_lyn/admin/api/dev-login", body, @admin_headers) end

      response = dev.(client, %{"id" => row("root")["id"]})
      assert TestResponse.status(response) == 200
      root = with_session(client, response)
      assert schema_status(root) == 200

      assert client |> dev.(%{"id" => row("mia")["id"]}) |> TestResponse.status() == 403
      assert client |> dev.(%{}) |> TestResponse.status() == 422
      assert client |> AppTester.with_ip("10.0.0.9") |> dev.(%{}) |> TestResponse.status() == 403
      assert client |> AppTester.with_header("host", "rebound.example") |> dev.(%{}) |> TestResponse.status() == 403

      production()
      Env.set("LYN_ADMIN_PASSWORD", "a-good-password")
      assert client |> dev.(%{}) |> TestResponse.status() == 403
      assert schema_status(root) == 401
    end

    test "signs nobody in when there is no administrator to pick", %{project: project} do
      Db.table("users") |> Query.where("role", "admin") |> Query.delete()
      client = project |> App.new() |> App.admin(allow_loopback_dev: true) |> AppTester.new()

      for body <- [%{}, %{"id" => nil}, %{"id" => row("mia")["id"]}, %{"id" => 99}] do
        response = AppTester.post(client, "/_lyn/admin/api/dev-login", body, @admin_headers)
        assert TestResponse.status(response) in [403, 422]
        assert client |> with_session(response) |> schema_status() == 401
      end
    end
  end

  test "a sign-in to the console gets a session with a new id: whoever knew the old one isn't signed in", %{project: project} do
    client = project |> App.new() |> App.admin() |> AppTester.new()
    State.reset_request_state()
    Session.put("cart", [1])
    old = Session.id()
    known = AppTester.with_cookie(client, Session.cookie_name(), old)
    response = AppTester.post(known, "/_lyn/admin/api/login", %{"identity" => "root@x.io", "password" => "pw-root"}, @admin_headers)
    assert TestResponse.status(response) == 200
    assert Enum.any?(TestResponse.cookies(response), &String.starts_with?(&1, Session.cookie_name() <> "="))
    assert known |> with_session(response) |> schema_status() == 200
    refute schema_status(known) == 200
    State.reset_request_state()
  end

  describe "roles and permissions in the console" do
    test "need more than entering it", %{project: project} do
      Auth.define_gate("console", fn user -> user["role"] in ["support", "admin"] end)
      client = project |> App.new() |> App.admin(ability: "console") |> AppTester.new()
      sam = signed_in(client, "sam")

      assert schema_status(sam) == 200
      assert AppTester.get(sam, "/_lyn/admin/api/rbac", @admin_headers) |> TestResponse.status() == 403
      assert add_role(sam, "support", ["*"]) == 403
      assert client |> signed_in("root") |> add_role("Helper", ["orders.*"]) == 200

      # Somebody who manages roles hands out only what they hold
      role = Permissions.create_role("Support", slug: "support", permissions: ["admin.rbac", "orders.*"])
      admin_role = Permissions.create_role("Administrator", slug: "admin", permissions: ["*"])
      assert add_role(sam, "Orders", ["orders.refund"]) == 200
      assert add_role(sam, "Everything", ["*"]) == 403
      assert add_role(sam, "Reports", ["orders.refund", "reports.view"]) == 403

      change = fn c, path, body -> AppTester.post(c, "/_lyn/admin/api/rbac/#{path}", body, @admin_headers) |> TestResponse.status() end
      assert change.(sam, "roles", %{"id" => admin_role["id"], "name" => "Administrator", "permissions" => []}) == 403
      assert change.(sam, "groups", %{"name" => "Us", "roleIds" => [admin_role["id"]], "memberIds" => ["3"]}) == 403
      assert change.(sam, "groups", %{"name" => "Us", "roleIds" => [role["id"]], "memberIds" => ["3"]}) == 200
      assert Permissions.get_role(admin_role["id"])["permissions"] == ["*"]

      # Nor may they change or delete a group that has more, not even to take it away
      chiefs = Permissions.create_user_group("Chiefs", role_ids: [admin_role["id"]], member_ids: ["1"])
      assert change.(sam, "groups", %{"id" => chiefs["id"], "name" => "Chiefs", "roleIds" => [], "memberIds" => ["3"]}) == 403
      assert change.(sam, "groups", %{"id" => chiefs["id"], "name" => "Us too", "roleIds" => [role["id"]], "memberIds" => []}) == 403
      delete = fn path, id -> sam |> AppTester.request("DELETE", "/_lyn/admin/api/rbac/#{path}", JSON.encode!(%{"id" => id}), @admin_headers) |> TestResponse.status() end
      assert delete.("groups", chiefs["id"]) == 403
      assert delete.("roles", admin_role["id"]) == 403
      assert %{"name" => "Chiefs", "roleIds" => [_], "memberIds" => ["1"]} = Permissions.get_user_group(chiefs["id"])
      assert Permissions.get_role(admin_role["id"]) != nil
    end
  end

  describe "a function marked @admin without a guard of its own" do
    test "is refused to everyone but the console, over RPC and REST", %{project: project} do
      production()
      Env.set("LYN_ADMIN_PASSWORD", "a-good-password")
      client = project |> App.new() |> App.admin() |> AppTester.new()

      for c <- [client, signed_in(client, "mia"), signed_in(client, "root")] do
        assert TestResponse.status(ops(c, "purge", [1])) in [401, 403]
        assert TestResponse.status(AppTester.post(c, "/api/ops/purge", %{"days" => 1})) in [401, 403]
        batch = AppTester.post(c, "/_lyn/rpc", %{"batch" => [%{"fn" => "AdmTest.Ui.Api.purge", "args" => [1]}]}, %{"x-lyn-rpc" => "1"})
        assert [%{"ok" => false}] = TestResponse.json(batch)["results"]
        assert c |> ops("ordinary") |> TestResponse.status() == 200
        assert c |> ops("not_an_admin_function") |> TestResponse.status() == 200
        assert c |> ops("status_page") |> TestResponse.status() == 200
        assert c |> AppTester.get("/api/status") |> TestResponse.status() == 200
      end

      {200, admin} = login(client, "admin", "a-good-password")
      assert %{"purged" => 2, "by" => "Admin"} = invoke(admin, "admin_rpc:AdmTest.Ui.Api.purge", %{"days" => 2})
      rest = AppTester.post(admin, "/api/ops/purge", %{"days" => 3}, @admin_headers)
      assert TestResponse.json(rest) == %{"purged" => 3}
    end

    test "is refused when there is no console at all", %{project: project} do
      client = project |> App.new() |> AppTester.new()
      assert client |> ops("purge", [1]) |> TestResponse.status() == 403
      assert client |> signed_in("root") |> ops("purge", [1]) |> TestResponse.status() == 403
    end

    test "asks for its ability as well", %{project: project} do
      Auth.define_gate("finance", fn user -> user["name"] == "root" end)
      Auth.define_gate("console", fn user -> user["role"] != "member" end)
      client = project |> App.new() |> App.admin(ability: "console") |> AppTester.new()

      sam = signed_in(client, "sam")
      refute TestResponse.body(schema(sam)) =~ "Finance"
      assert sam |> ops("finance") |> TestResponse.status() == 403
      root = signed_in(client, "root")
      assert TestResponse.body(schema(root)) =~ "Finance"
      assert invoke(root, "admin_rpc:AdmTest.Ui.Api.finance") == %{"ok" => true}
    end

    test "reaches a service only with the console's word for it", %{project: project} do
      Env.set("INTERNAL_SERVICE_KEY", String.duplicate("s", 40))
      client = project |> App.new() |> AppTester.new()
      Lyn.Service.Mesh.configure("billing", %{})
      payload = JSON.encode!(%{"fn" => "AdmTest.Ui.Api.purge", "args" => [1]})

      call = fn opts ->
        token = Lyn.Service.ServiceAuth.issue("billing", payload, [caller: "gateway"] ++ opts)
        headers = %{"authorization" => "Bearer #{token}", "x-lyn-rpc" => "1", "content-type" => "application/json"}
        client |> AppTester.post("/_lyn/rpc", payload, headers) |> TestResponse.status()
      end

      assert call.([]) == 403
      assert call.(user: row("root")) == 403
      assert call.(console: true) == 200
    end

    test "shows as guarded in Studio, and one that is public as open", %{project: project} do
      client = project |> App.new() |> App.hot() |> AppTester.new()
      matrix = client |> AppTester.get("/_lyn/studio/api/middlewares") |> TestResponse.json() |> Map.get("routes")
      guarded = Map.new(matrix, &{{&1["kind"], &1["symbol"] |> String.split(".") |> List.last()}, &1["protected"]})
      assert guarded[{"rpc", "purge"}] and guarded[{"endpoint", "purge_rest"}] and guarded[{"rpc", "guarded"}]
      refute guarded[{"endpoint", "status_page"}] or guarded[{"rpc", "ordinary"}]
    end

    test "can still be called by the app's own code", %{project: project} do
      Project.boot(project)
      assert apply(AdmTest.Ui.Api.OpsLynx, :purge, [4])["purged"] == 4
    end
  end

  defp invoke(client, id, args \\ %{}) do
    response = AppTester.post(client, "/_lyn/admin/api/invoke", %{"id" => id, "args" => args}, @admin_headers)
    assert TestResponse.status(response) == 200, TestResponse.body(response)
    TestResponse.json(response)["result"]
  end
end
