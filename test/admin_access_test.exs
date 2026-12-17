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
        assert AppTester.get(customer, "/_lyn/admin") |> TestResponse.header("location") == "/_lyn/admin/login"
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
      assert schema_status(root) in [401, 403]
      Db.table("users") |> Query.where("name", "root") |> Query.update(%{"role" => "admin"})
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

      assert client |> dev.(%{"id" => row("mia")["id"]}) |> TestResponse.status() == 404
      assert client |> AppTester.with_ip("10.0.0.9") |> dev.(%{}) |> TestResponse.status() == 403
      assert client |> AppTester.with_header("host", "rebound.example") |> dev.(%{}) |> TestResponse.status() == 403

      production()
      Env.set("LYN_ADMIN_PASSWORD", "a-good-password")
      assert client |> dev.(%{}) |> TestResponse.status() == 403
      assert schema_status(root) == 401
    end

    test "signs nobody in to the app when there is no administrator to pick", %{project: project} do
      Db.table("users") |> Query.where("role", "admin") |> Query.delete()
      client = project |> App.new() |> App.admin(allow_loopback_dev: true) |> AppTester.new()
      response = AppTester.post(client, "/_lyn/admin/api/dev-login", %{}, @admin_headers)
      dev = with_session(client, response)
      assert schema_status(dev) == 200
      refute TestResponse.body(ops(dev, "guarded")) =~ "mia"
    end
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
    end
  end

  defp invoke(client, id, args \\ %{}) do
    response = AppTester.post(client, "/_lyn/admin/api/invoke", %{"id" => id, "args" => args}, @admin_headers)
    assert TestResponse.status(response) == 200, TestResponse.body(response)
    TestResponse.json(response)["result"]
  end
end
