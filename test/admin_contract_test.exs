defmodule Lyn.AdminContractTest do
  @moduledoc "The Admin Console's API answers as docs/studio-api.md of lyn-php says, whatever it is asked."
  use ExUnit.Case, async: false

  import Lyn.Test.FullApp

  alias Lyn.{Auth, Db, Permissions}
  alias Lyn.Admin.Access
  alias Lyn.Auth.{RateLimiter, Session}
  alias Lyn.Config.Env
  alias Lyn.Db.Query
  alias Lyn.Dev.PortInfo
  alias Lyn.Http.UploadedFile
  alias Lyn.Test.{Contract, DevApp, LynxCode}
  alias Lyn.Testing.{AppTester, TestResponse}

  @actions ~w(schema docs invoke rbac rbac/permissions rbac/roles rbac/groups rbac/inspect login logout dev-login)

  setup do
    {dir, app, client} = make()
    {:ok, dir: dir, app: app, client: client}
  end

  defp ready(client) do
    studio(client, "migrations/run", %{})
    fill()
    client
  end

  defp sign_in(client, id \\ 1) do
    admin(client, "dev-login", %{"id" => id})["user"]
  end

  defp login(client, body, headers \\ %{}) do
    response = call(client, "/_lyn/admin/api/login", Map.merge(admin_headers(), headers), body)
    {TestResponse.status(response), TestResponse.json(response), response}
  end

  defp row(name), do: Db.table("users") |> Query.where("name", name) |> Query.first()
  defp change(name, values), do: Db.table("users") |> Query.where("name", name) |> Query.update(values)

  defp item(schema, title), do: Enum.find(schema["items"], &(&1["title"] == title)) || flunk("no item #{title}: #{inspect(Enum.map(schema["items"], & &1["title"]))}")

  # The page as it is served: `{status, which page}`
  defp page(client, path \\ "", headers \\ %{}) do
    response = call(client, "/_lyn/admin" <> path, Map.merge(%{"accept" => "text/html"}, headers), nil)
    body = TestResponse.body(response)

    which =
      cond do
        body =~ "Application Admin Console</title>" -> :console
        body =~ "<title>Sign In — " -> :login
        body =~ "<title>Access Denied — " -> :forbidden
        true -> :other
      end

    {TestResponse.status(response), which}
  end

  defp upload(client, path, text, fields, headers) do
    client = Enum.reduce(cookies(), client, fn {name, value}, client -> AppTester.with_cookie(client, name, value) end)
    file = UploadedFile.fake("members.csv", text, "text/csv")
    AppTester.post_multipart(client, path, fields, %{"file" => file}, Map.merge(admin_headers() |> Map.delete("content-type"), headers))
  end

  describe "an app with something for every part of the page" do
    test "answers every action in the shape of the contract", %{client: client} do
      # Without accounts there is nobody to sign in as: the developer is in
      assert %{"loggedIn" => false, "user" => nil, "loginAvailable" => false, "mode" => "dev-loopback"} = admin(client, "schema")
      assert %{"permissions" => [_ | _], "roles" => [], "groups" => [], "users" => []} = admin(client, "rbac")
      assert page(client) == {200, :console}

      # With accounts, one of them has to
      ready(client)
      assert {401, "Unauthenticated"} = refused(client, :admin, "schema")
      assert page(client) == {200, :login}
      assert %{"id" => 1, "name" => "Ada", "email" => "ada@example.com", "role" => "admin"} == sign_in(client)
      assert page(client) == {200, :console}

      schema = admin(client, "schema")
      assert %{"loggedIn" => true, "loginAvailable" => true, "user" => %{"id" => 1, "role" => "admin"}, "studioUrl" => "/_lyn/studio", "rpcPath" => "/_lyn/rpc", "prefix" => "/_lyn/admin"} = schema
      assert schema["features"] == PortInfo.admin_features()
      assert schema["features"] == ~w(groups login devLogin rbac rbac.inspect docs csv.import csv.export)
      assert schema["framework"] == PortInfo.framework()
      assert %{"total" => 5, "groups" => 1, "endpoints" => 2, "rpcs" => 0, "adminRpcs" => 3, "byType" => %{"stats" => 1, "table" => 1, "import" => 1, "form" => 1, "action" => 1}} = schema["counts"]
      assert [%{"name" => "Notes", "slug" => "notes", "icon" => "table", "order" => 2, "description" => "What people wrote", "count" => 5, "types" => %{"form" => 1}}] = schema["groups"]

      sweep = item(schema, "Sweep")
      assert %{"id" => "registered:sweep", "kind" => "admin_rpc", "discovery" => "registered", "type" => "action", "confirm" => "Sure?", "danger" => true, "path" => nil} = sweep

      assert [%{"name" => "days", "valueType" => "float", "input" => "number", "min" => 1, "max" => 30, "step" => 1, "default" => 7, "help" => "How old", "placeholder" => "7", "source" => "arg"}] =
               sweep["params"] |> Enum.map(&Map.update!(&1, "valueType", fn type -> if type in ["int", "float", "mixed"], do: "float", else: type end))

      find = item(schema, "Find")
      assert %{"kind" => "endpoint", "id" => "endpoint:GET:/api/admin/teams/{team}/notes", "placeholders" => ["team"], "columns" => ["id"], "description" => "Searches in titles"} = find
      assert [%{"source" => "path", "required" => true}, %{"source" => "query", "input" => "select", "options" => [%{"value" => "a", "label" => "A"}]}, %{"required" => false}] = find["params"]
      assert %{"hasUpload" => true, "ability" => "staff", "params" => [%{"source" => "file", "input" => "file"}, %{"input" => "checkbox", "valueType" => "bool"}]} = item(schema, "Import")
      assert %{"groupOrder" => 2, "order" => 5, "autoLoad" => true, "icon" => "stats"} = item(schema, "Counts")

      # Running them
      run = fn title, args -> admin(client, "invoke", %{"id" => item(schema, title)["id"], "args" => args}) end
      assert %{"status" => 200, "result" => %{"days" => 3}, "durationMs" => ms} = run.("Sweep", %{"days" => 3})
      assert is_number(ms)
      assert %{"result" => %{"notes" => 2}} = run.("Counts", %{})
      assert %{"result" => %{"items" => [%{"title" => "First"}], "team" => "a/b c", "kind" => "a"}} = run.("Find", %{"team" => "a/b c", "q" => "irs"})
      assert %{"result" => %{"title" => "Second"}} = run.("Rename", %{"id" => 1, "title" => "Second"})

      # Access Control: nothing, one of each, and what they add up to
      assert %{"permission" => %{"key" => "notes.clean"}} = admin(client, "rbac/permissions", %{"key" => "notes.clean", "label" => "Clean", "category" => "Notes", "description" => "Tidy up"})
      assert %{"role" => %{"id" => role, "slug" => "desk", "permissions" => ["cards.see", "notes.clean"]}} = admin(client, "rbac/roles", %{"name" => "Desk", "description" => "At the desk", "permissions" => ["notes.clean", "cards.see"]})
      assert %{"group" => %{"id" => group, "memberCount" => 1, "effectivePermissions" => [_, _]}} = admin(client, "rbac/groups", %{"name" => "Mornings", "description" => "", "roleIds" => [role], "memberIds" => ["2"]})
      rbac = admin(client, "rbac")
      assert %{"dbAvailable" => true, "groups" => [%{"roles" => [%{"slug" => "desk"}]}], "users" => [%{"name" => "Ada", "role" => "admin"}, _, %{"name" => "Cy", "role" => ""}]} = rbac
      kinds = for permission <- rbac["permissions"], source <- permission["sources"], uniq: true, do: source["kind"]
      assert Enum.sort(kinds) == ~w(component_attr custom jsx_flow jsx_tag)
      assert %{"isCustom" => true, "label" => "Clean"} = Enum.find(rbac["permissions"], &(&1["key"] == "notes.clean"))
      assert %{"role" => %{"groupIds" => [^group], "groupCount" => 1, "name" => "Front desk"}} = admin(client, "rbac/roles", %{"id" => role, "name" => "Front desk", "permissions" => ["notes.clean"]})

      seen = admin(client, "rbac/inspect?userId=2&check=notes.clean")
      assert %{"user" => %{"id" => 2, "name" => "Bob"}, "groups" => [%{"name" => "Mornings"}], "roles" => [%{"sources" => ["group: Mornings"]}], "check" => %{"key" => "notes.clean", "allowed" => true}} = seen
      assert Map.keys(seen["user"]) -- ~w(id name email role) == []
      refute Map.has_key?(admin(client, "rbac/inspect?userId=2"), "check")
      assert %{"check" => %{"allowed" => false}} = admin(client, "rbac/inspect?userId=3&check=notes.clean")
      assert %{"rbacSummary" => %{"roles" => 1, "groups" => 1}} = admin(client, "schema")

      # (what is deleted is in the body, or in the query)
      assert %{"deleted" => true} = admin(client, "rbac/groups", {:delete, %{"id" => group}})
      assert %{"deleted" => false} = admin(client, "rbac/groups", {:delete, %{"id" => group}})
      assert %{"deleted" => true} = admin(client, "rbac/roles?id=#{role}", {:delete, ""})
      assert %{"deleted" => true} = admin(client, "rbac/permissions?key=notes.clean", {:delete, ""})
      assert %{"deleted" => false} = admin(client, "rbac/permissions", {:delete, %{"key" => "notes.clean"}})

      docs = admin(client, "docs")
      assert Enum.map(docs["sections"], & &1["id"]) == ~w(quickstart discovery attributes groups types fields csv rbac security)

      assert %{"user" => %{"name" => "Ada"}} = admin(client, "login", %{"email" => "ada@example.com", "password" => "Ada knows"})
      assert %{"ok" => true} = admin(client, "logout", %{})

      # Everything in the contract was in some answer, and there is no action without one
      assert Enum.filter(Contract.unseen(), &String.starts_with?(&1, "admin ")) == []
      assert Contract.actions("admin") == Enum.sort(@actions)
    end

    test "says what is wrong with a call to one", %{client: client} do
      ready(client) |> sign_in()
      schema = admin(client, "schema")
      rename = item(schema, "Rename")["id"]

      failed = fn body ->
        response = call(client, "/_lyn/admin/api/invoke", admin_headers(), body)
        {TestResponse.status(response), TestResponse.json(response)}
      end

      assert {422, %{"ok" => false, "status" => 422, "error" => "" <> _, "errors" => %{"title" => [_ | _]}, "durationMs" => _}} = failed.(%{"id" => rename, "args" => %{"id" => 1, "title" => "x"}})
      assert {400, %{"error" => missing}} = failed.(%{"id" => rename, "args" => %{"id" => 1}})
      assert missing =~ "title"
      assert {400, %{"error" => wrong}} = failed.(%{"id" => rename, "args" => %{"id" => "first", "title" => "Long enough"}})
      assert wrong =~ "id"
      assert {400, %{"error" => "Specify an admin item id"}} = failed.(%{})
      assert {404, %{"error" => "Unknown admin action 'rpc:nope'"}} = failed.(%{"id" => "rpc:nope"})
      assert {422, %{"error" => "\"args\" must be an object" <> _}} = failed.(%{"id" => rename, "args" => [1, "x"]})
      assert {422, %{"error" => "\"id\" must be " <> _}} = failed.(%{"id" => [5]})
      assert {400, %{"error" => "A file is sent to the endpoint itself: POST /api/admin/notes/import" <> _}} = failed.(%{"id" => item(schema, "Import")["id"], "args" => %{}})
    end

    test "gives a failing panel's message in development only", %{client: client} do
      ready(client) |> sign_in()
      Lyn.Admin.register("broken", fn -> raise "The printer is on fire" end, group: "Notes", type: :action, title: "Broken")
      Lyn.Admin.register("limited", fn -> raise Lyn.Runtime.RpcError.new("Not today", 409, %{"until" => "Monday"}) end, group: "Notes", type: :action, title: "Limited")
      run = fn id -> call(client, "/_lyn/admin/api/invoke", admin_headers(), %{"id" => id}) |> TestResponse.json() end
      assert %{"ok" => false, "status" => 500, "error" => "The printer is on fire"} = run.("registered:broken")
      assert %{"ok" => false, "status" => 409, "error" => "Not today", "data" => %{"until" => "Monday"}} = run.("registered:limited")
    end

    test "takes a file at the endpoint's own address, from the console's page only", %{client: client} do
      ready(client)
      path = "/api/admin/notes/import"
      assert TestResponse.status(upload(client, path, "title\nOne\n", %{}, %{})) in [401, 403]
      sign_in(client)
      assert %{"size" => 10, "dry_run" => true} = client |> upload(path, "title\nOne\n", %{"dry_run" => "1"}, %{}) |> TestResponse.json()
      assert client |> upload(path, "title\nOne\n", %{}, %{"x-lyn-admin" => ""}) |> TestResponse.status() == 403
      assert client |> upload(path, "title\nOne\n", %{}, %{"sec-fetch-site" => "cross-site"}) |> TestResponse.status() == 403
    end
  end

  # The first code of a section
  defp sample(section) do
    %{"html" => html} = Enum.find(PortInfo.admin_docs()["sections"], &(&1["id"] == section))
    [_, code] = Regex.run(~r/<pre>(.*?)<\/pre>/s, html)
    code |> String.replace(~r/<[^>]+>/, "") |> LynxCode.unescape()
  end

  describe "the CSV import of the documentation" do
    test "works as it says: a try, the import, quoted cells and the rows it leaves out", %{dir: dir} do
      {_, _, client} =
        make(%{
          "lyn.json" => ~s({"sources": {"ui": "Csv.Ui"}, "bootstrap": "app/boot.exs", "database": "database/app.sqlite"}),
          # (the first sample of the documentation goes there)
          "app/boot.exs" => sample("quickstart"),
          "ui/api/import_members.lynx" => sample("csv"),
          "database/migrations/2026_01_01_000001_users.exs" => """
          %{up: fn -> Lyn.Db.statement("CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT, password TEXT, role TEXT, title TEXT)") end, down: fn -> Lyn.Db.statement("DROP TABLE users") end}
          """
        })

      studio(client, "migrations/run", %{})
      for {name, role} <- [{"Ada", "admin"}, {"Bob", "staff"}, {"Cy", nil}], do: Db.table("users") |> Query.insert(%{"name" => name, "email" => String.downcase(name) <> "@example.com", "role" => role})
      sign_in(client)
      assert %{"hasUpload" => true, "type" => "import", "columns" => ["name", "email", "role", "title"]} = item(admin(client, "schema"), "Import Members CSV")

      csv = "\uFEFFName,Email,Role,Title\r\n\"Smith, Jane\",JANE@example.com,lead,\"The \"\"boss\"\"\"\r\n\r\nNo Mail,nothing,,\r\nAda again,ada@example.com,,\r\nJosé 🍵,jose@example.com,,\r\n"
      path = "/api/admin/users/import"
      tried = client |> upload(path, csv, %{"dry_run" => "1"}, %{}) |> TestResponse.json()
      assert %{"dry_run" => true, "total_rows" => 4, "imported" => 2, "skipped" => 2, "created" => [%{"id" => nil, "name" => "Smith, Jane"}, _]} = tried
      assert Db.table("users") |> Query.count() == 3

      done = client |> upload(path, csv, %{}, %{}) |> TestResponse.json()
      assert %{"dry_run" => false, "imported" => 2, "errors" => [%{"row" => 4, "reason" => "Invalid name or email"}, %{"row" => 5, "reason" => "Email already exists"}]} = done
      assert %{"name" => "Smith, Jane", "email" => "jane@example.com", "role" => "lead", "title" => "The \"boss\"", "password" => password} = row("Smith, Jane")
      assert password =~ "pbkdf2" or String.length(password) > 40
      assert %{"role" => "member"} = row("José 🍵")

      # Twice brings nobody in twice
      assert %{"imported" => 0, "skipped" => 4} = client |> upload(path, csv, %{}, %{}) |> TestResponse.json()
      assert client |> upload(path, "name,email\n", %{}, %{}) |> TestResponse.status() == 422
      assert client |> upload(path, "", %{}, %{}) |> TestResponse.status() == 422
      File.rm_rf!(dir)
    end
  end

  describe "what each action asks of a call" do
    test "the console's header, its own page, and the right method", %{client: client} do
      ready(client) |> sign_in()

      for action <- @actions do
        bare = AppTester.get(client, "/_lyn/admin/api/#{action}")
        # (someone who isn't signed in is told that first)
        assert {action, TestResponse.status(bare) in [401, 403]} == {action, true}
        assert {action, {403, "Missing X-Lyn-Admin header"}} == {action, refused(client, :admin, action, nil, %{"x-lyn-admin" => ""})}
        assert {action, {403, "Missing X-Lyn-Admin header"}} == {action, refused(client, :admin, action, nil, %{"x-lyn-admin" => "yes"})}
        for site <- ["cross-site", "same-site", <<255>>, "same-origin, cross-site"], do: assert({action, {403, "Cross-site requests to Lyn Admin are not allowed"}} == {action, refused(client, :admin, action, nil, %{"sec-fetch-site" => site})})
        for origin <- ["http://evil.example", "http://127.0.0.1:81", "https://localhost", "junk", <<255, 0>>], do: assert({action, origin, 403} == {action, origin, client |> refused(:admin, action, nil, %{"origin" => origin}) |> elem(0)})
        # (which ends the quick sign-in that was used there)
        assert {403, _} = refused(client, :admin, action, nil, %{"host" => "evil.example"})
        assert {401, _} = refused(client, :admin, "schema")
        sign_in(client)
      end

      for {action, allowed, method} <- [
            {"schema", "GET", "POST"},
            {"docs", "GET", "POST"},
            {"rbac", "GET", "POST"},
            {"rbac/inspect", "GET", "DELETE"},
            {"invoke", "POST", "GET"},
            {"rbac/roles", "POST, DELETE", "GET"},
            {"rbac/groups", "POST, DELETE", "PUT"},
            {"rbac/permissions", "POST, DELETE", "PATCH"},
            {"login", "POST", "GET"},
            {"logout", "POST", "GET"},
            {"dev-login", "POST", "GET"}
          ] do
        response = call(client, "/_lyn/admin/api/" <> action, admin_headers(), {method, %{}})
        assert {action, TestResponse.status(response), TestResponse.header(response, "allow")} == {action, 405, allowed}
      end

      for action <- ["nope", "rbac/nope", "schema/x", "rbacs", ""], do: assert({action, {404, "Unknown admin API endpoint"}} == {action, refused(client, :admin, action)})
      assert {404, :other} = page(client, "/nope")
      response = call(client, "/_lyn/admin/login", %{}, {"POST", ""})
      assert {405, "GET, HEAD"} == {TestResponse.status(response), TestResponse.header(response, "allow")}
      response = call(client, "/_lyn/admin", %{}, {"POST", ""})
      assert {405, "GET, HEAD"} == {TestResponse.status(response), TestResponse.header(response, "allow")}
      for path <- ["", "/login"], do: assert({200, ""} == client |> call("/_lyn/admin" <> path, %{}, {"HEAD", ""}) |> then(&{TestResponse.status(&1), TestResponse.body(&1)}))
    end

    test "a body that is an object, with fields of their types", %{client: client} do
      ready(client) |> sign_in()

      for action <- ~w(invoke rbac/permissions rbac/roles rbac/groups login dev-login), body <- ["[]", "[1]", "null", "5", "\"x\"", "{", "{\"a\":}", "\xFF\xFE", "{\"id\": 1} x"] do
        assert {action, body, 400} == {action, body, client |> refused(:admin, action, body) |> elem(0)}
      end

      wrong = [
        {"invoke", "id", [[], %{}, true]},
        {"rbac/permissions", "key", [[], %{}, true]},
        {"rbac/permissions", "label", [[], %{}]},
        {"rbac/permissions", "description", [["x"], %{}]},
        {"rbac/roles", "name", [[], %{}, true]},
        {"rbac/roles", "permissions", ["x", %{"a" => 1}, [[]], [%{}], [true]]},
        {"rbac/roles", "id", [[], %{}, true, 1.5]},
        {"rbac/groups", "roleIds", ["1", %{}, [[]], [1.5], [true]]},
        {"rbac/groups", "memberIds", ["1", %{}, [[]], [nil]]},
        {"login", "email", [[], %{}, true]},
        {"login", "password", [[], %{}, true]},
        {"dev-login", "id", [[], %{}, true, 1.5]}
      ]

      base = %{"name" => "A name", "key" => "a.key", "email" => "ada@example.com", "password" => "x", "id" => nil}

      for {action, field, values} <- wrong, value <- values do
        RateLimiter.reset()
        {status, message} = refused(client, :admin, action, Map.put(base, field, value))
        assert {action, field, value, 422} == {action, field, value, status}
        assert {action, field, message, true} == {action, field, message, message =~ "\"#{field}\""}
      end

      # Nothing of that was saved
      assert %{"roles" => [], "groups" => []} = admin(client, "rbac")
    end
  end

  describe "Access Control" do
    setup %{client: client} do
      ready(client) |> sign_in()
      :ok
    end

    test "refuses what it can't save, and says why", %{client: client} do
      for {action, body, status} <- [
            {"rbac/permissions", %{}, 422},
            {"rbac/permissions", %{"key" => "  "}, 422},
            {"rbac/permissions", %{"key" => "two words"}, 422},
            {"rbac/permissions", {:delete, %{}}, 400},
            {"rbac/roles", %{}, 422},
            {"rbac/roles", %{"name" => ""}, 422},
            {"rbac/roles", %{"id" => 999, "name" => "Ghost"}, 422},
            {"rbac/roles", {:delete, %{}}, 400},
            {"rbac/roles", {:delete, ""}, 400},
            {"rbac/groups", %{"name" => " "}, 422},
            {"rbac/groups", {:delete, %{"id" => nil}}, 400},
            {"rbac/inspect", nil, 400},
            {"rbac/inspect?userId=%20", nil, 400},
            {"rbac/inspect?userId=99", nil, 404},
            {"rbac/inspect?userId=1x", nil, 404},
            {"rbac/inspect?userId=%00", nil, 404},
            {"rbac/inspect?userId=%F0%9F%8D%B5", nil, 404},
            {"rbac/inspect?userId[]=1", nil, 400}
          ] do
        {got, message} = refused(client, :admin, action, body)
        assert {action, body, status} == {action, body, got}
        assert is_binary(message) and message != ""
      end

      assert %{"roles" => [], "groups" => []} = admin(client, "rbac")
    end

    test "keeps names as they were typed, and slugs apart", %{client: client} do
      names = ["Zoë & Söhne", "</script><b>", "🍵", "a\nb", "R&D"]
      slugs = for name <- names, do: admin(client, "rbac/roles", %{"name" => name, "permissions" => []})["role"]["slug"]
      assert length(Enum.uniq(slugs)) == length(names)
      # A name that gives a slug that is taken needs one of its own
      assert {422, "Role slug '" <> _} = refused(client, :admin, "rbac/roles", %{"name" => "R D"})
      assert %{"role" => %{"slug" => "r-d-2"}} = admin(client, "rbac/roles", %{"name" => "'\"\\", "slug" => "R D 2"})
      names = ["'\"\\" | names]
      assert Enum.sort(for role <- admin(client, "rbac")["roles"], do: role["name"]) == Enum.sort(names)
    end

    test "deletes a role that a group has, and an account that is gone from a group's list", %{client: client} do
      %{"role" => %{"id" => role}} = admin(client, "rbac/roles", %{"name" => "Gone soon", "permissions" => ["a.b"]})
      %{"group" => %{"id" => group}} = admin(client, "rbac/groups", %{"name" => "Left over", "roleIds" => [role], "memberIds" => ["2", "2", "3"]})
      assert %{"groups" => [%{"memberCount" => 2}]} = admin(client, "rbac")
      Db.table("users") |> Query.where("id", 3) |> Query.delete()
      admin(client, "rbac/roles", {:delete, %{"id" => role}})
      assert %{"roles" => [], "groups" => [%{"id" => ^group, "roleIds" => [], "effectivePermissions" => []}]} = admin(client, "rbac")
      assert %{"group" => _} = admin(client, "rbac/groups", %{"id" => group, "name" => "Left over", "roleIds" => [], "memberIds" => []})
    end

    test "is for administrators and holders of admin.rbac, who give no more than they have", %{app: app} do
      Permissions.create_role("Clerk", permissions: ["admin.rbac", "notes.*"])
      %{"id" => clerk} = Permissions.list_roles() |> hd()
      Permissions.create_user_group("Clerks", role_ids: [clerk], member_ids: ["2"])
      # (an ability lets staff in; the console's own guard is of no use then)
      app = Lyn.Http.App.admin(app, ability: "staff")
      client = AppTester.new(app)
      cookies(%{})
      assert {200, %{"user" => %{"name" => "Cy"}}, _} = put_elem(login(client, %{"email" => "bob@example.com", "password" => "Bob knows"}), 1, %{"user" => %{"name" => "Cy"}})
      assert %{"mode" => "guarded", "user" => %{"name" => "Bob"}} = admin(client, "schema")
      assert %{"role" => %{"id" => id}} = admin(client, "rbac/roles", %{"name" => "Readers", "permissions" => ["notes.read"]})
      assert {403, message} = refused(client, :admin, "rbac/roles", %{"name" => "Owners", "permissions" => ["notes.read", "money.move"]})
      assert message =~ "'money.move'"
      assert {403, _} = refused(client, :admin, "rbac/roles", %{"name" => "All", "permissions" => ["*"]})
      assert {403, _} = refused(client, :admin, "rbac/permissions", %{"key" => "money.count"})
      assert {403, _} = refused(client, :admin, "rbac/permissions", {:delete, %{"key" => "money.move"}})
      money = Permissions.create_role("Money", permissions: ["money.move"])["id"]
      assert {403, _} = refused(client, :admin, "rbac/roles", %{"id" => money, "name" => "Money", "permissions" => []})
      assert {403, _} = refused(client, :admin, "rbac/roles", {:delete, %{"id" => money}})
      assert {403, _} = refused(client, :admin, "rbac/groups", %{"name" => "Mine", "roleIds" => [money], "memberIds" => ["2"]})
      assert %{"deleted" => true} = admin(client, "rbac/roles", {:delete, %{"id" => id}})

      # Somebody who may come in, but not here
      Permissions.update_role(clerk, name: "Clerk", permissions: ["notes.*"])
      assert %{"mode" => "guarded"} = admin(client, "schema")
      for {action, body} <- [{"rbac", nil}, {"rbac/inspect?userId=1", nil}, {"rbac/roles", %{"name" => "x"}}, {"rbac/groups", {:delete, %{"id" => 1}}}], do: assert({403, "Access Control is for" <> _} = refused(client, :admin, action, body))
    end
  end

  describe "without a database" do
    test "the console answers, and saves nothing" do
      {_, _, client} = make(%{"lyn.json" => ~s({"sources": {"ui": "Bare.Ui"}}), "ui/.gitkeep" => ""})
      assert %{"items" => [], "groups" => [], "counts" => %{"total" => 0, "byType" => types}, "loggedIn" => false} = admin(client, "schema")
      assert types == %{}
      assert %{"dbAvailable" => false, "roles" => [], "permissions" => [], "users" => []} = admin(client, "rbac")
      assert {404, _} = refused(client, :admin, "rbac/inspect?userId=1")
      for {action, body} <- [{"rbac/roles", %{"name" => "x"}}, {"rbac/groups", %{"name" => "x"}}, {"rbac/permissions", %{"key" => "x.y"}}], do: assert({422, "Connect a database first" <> _} = refused(client, :admin, action, body))
      for action <- ["rbac/roles", "rbac/groups"], do: assert(%{"deleted" => false} = admin(client, action, {:delete, %{"id" => 1}}))
      assert {400, "No authentication backend configured" <> _} = refused(client, :admin, "login", %{"email" => "a", "password" => "b"})
      assert {403, _} = refused(client, :admin, "dev-login", %{"id" => 1})
      assert %{"ok" => true} = client |> call("/_lyn/admin/api/logout", admin_headers(), %{}) |> TestResponse.json()
    end
  end

  describe "signing in" do
    setup %{client: client} do
      ready(client)
      :ok
    end

    test "with an account's password", %{client: client} do
      assert {200, %{"ok" => true, "user" => user}, response} = login(client, %{"email" => " ADA@example.com ", "password" => "Ada knows"})
      assert user == %{"id" => 1, "name" => "Ada", "email" => "ada@example.com", "role" => "admin"}
      assert [cookie] = TestResponse.cookies(response)
      assert cookie =~ "HttpOnly" and cookie =~ "SameSite=Lax"
      assert %{"loggedIn" => true} = admin(client, "schema")
      # Another session each time
      before = cookies()
      assert {200, _, _} = login(client, %{"username" => "ada@example.com", "password" => "Ada knows"})
      refute cookies() == before

      assert %{"ok" => true} = client |> call("/_lyn/admin/api/logout", admin_headers(), %{}) |> TestResponse.json()
      assert {401, _} = refused(client, :admin, "schema")
      # (what was signed out isn't signed in with the old cookie either)
      cookies(before)
      assert {401, _} = refused(client, :admin, "schema")
    end

    test "is refused with the reason that helps, and no more than that", %{client: client} do
      for body <- [%{}, %{"email" => "ada@example.com"}, %{"password" => "x"}, %{"email" => " ", "password" => "x"}, %{"email" => nil, "password" => nil}] do
        assert {422, %{"ok" => false, "error" => "Email/username and password are required."}, _} = login(client, body)
        RateLimiter.reset()
      end

      wrong = {401, %{"ok" => false, "error" => "Invalid email/username or password."}}

      for {identity, password} <- [{"ada@example.com", "wrong"}, {"nobody@example.com", "x"}, {"a\0da@example.com", "Ada knows"}, {"' OR 1=1 --", "x"}, {"🍵", "🍵"}, {String.duplicate("x", 5000), "x"}] do
        {status, json, _} = login(client, %{"email" => identity, "password" => password})
        assert {status, json} == wrong
        RateLimiter.reset()
      end

      assert {403, %{"error" => "This account isn't an administrator's" <> _}, _} = login(client, %{"email" => "bob@example.com", "password" => "Bob knows"})
      assert {401, _} = refused(client, :admin, "schema")
    end

    test "is slowed down, for an address and for an account", %{client: client} do
      attempt = fn n, email -> client |> AppTester.with_ip("10.0.0.#{n}") |> then(&login_from(&1, email)) end
      # (from elsewhere, a console needs something that says who may come in)
      Env.set("LYN_ADMIN_PASSWORD", "a long enough password")

      assert Enum.map(1..11, fn _ -> attempt.(1, "admin") end) |> Enum.map(&elem(&1, 0)) == List.duplicate(401, 10) ++ [429]
      {429, wait} = attempt.(1, "somebody else")
      assert String.to_integer(wait) in 1..60
      RateLimiter.reset()
      codes = for n <- 1..21, do: attempt.(n, "admin") |> elem(0)
      assert codes == List.duplicate(401, 20) ++ [429]
      {429, wait} = attempt.(30, "ADMIN")
      assert String.to_integer(wait) in 1..300
      assert {401, _} = attempt.(31, "root")
    end

    test "the developer's, without a password, is only for administrators at this computer", %{client: client, app: app} do
      assert %{"name" => "Ada"} = sign_in(client, "1")
      cookies(%{})
      assert {422, "Specify an admin account id"} = refused(client, :admin, "dev-login", %{})
      for id <- [2, 3, 99, "abc", -1, "1 OR 1=1", "🍵"], do: assert({id, {403, "Admin account not found or does not have an admin role"}} == {id, refused(client, :admin, "dev-login", %{"id" => id})})
      assert {403, _} = refused(client, :admin, "dev-login", %{"id" => 1}, %{"host" => "shop.example"})
      assert {403, _} = refused(client, :admin, "dev-login", %{"id" => 1}, %{"x-forwarded-for" => "203.0.113.9"})
      assert {403, _} = client |> AppTester.with_ip("192.168.1.20") |> refused(:admin, "dev-login", %{"id" => 1})

      # As soon as something says who may come in, it is gone, and so is its session
      sign_in(client)
      assert %{"loggedIn" => true} = admin(client, "schema")

      for {name, change} <- [
            {"a password", fn -> Env.set("LYN_ADMIN_PASSWORD", "a long enough password") && app end},
            {"an ability", fn -> Lyn.Http.App.admin(app, ability: "nobody has this") end},
            {"an authenticator", fn -> Lyn.Http.App.admin(app, authenticate: fn _, _ -> nil end) end}
          ] do
        client = AppTester.new(change.())
        assert {name, 403} == {name, client |> refused(:admin, "dev-login", %{"id" => 1}) |> elem(0)}
        assert {name, true} == {name, client |> refused(:admin, "schema") |> elem(0) |> Kernel.in([401, 403])}
        Env.reset()
        # (it was ended, so that isn't undone by taking the rule away)
        assert {name, 401} == {name, app |> AppTester.new() |> refused(:admin, "schema") |> elem(0)}
        cookies(%{})
        sign_in(AppTester.new(app))
        assert {name, true} == {name, admin(AppTester.new(app), "schema")["loggedIn"]}
      end
    end
  end

  describe "a session" do
    setup %{client: client} do
      ready(client)
      :ok
    end

    test "that isn't one opens nothing", %{client: client} do
      sign_in(client)
      [{name, id}] = Map.to_list(cookies())
      flipped = String.replace_prefix(id, String.first(id), if(String.first(id) == "a", do: "b", else: "a"))

      for value <- [flipped, String.upcase(id), String.slice(id, 0, 32), id <> "0", "", "../../etc/passwd", String.duplicate("0", 64), "%00", "🍵"] do
        cookies(%{name => value})
        assert {value, {401, "Unauthenticated"}} == {value, refused(client, :admin, "schema")}
      end

      cookies(%{name => id})
      assert %{"loggedIn" => true} = admin(client, "schema")
    end

    test "is over when its time is", %{client: client} do
      sign_in(client)
      [{_, id}] = Map.to_list(cookies())
      store = %module{} = Session.store()
      Session.load_from_request(%{cookies: %{Session.cookie_name() => id}})
      assert module.update(store, Lyn.Auth.Store.hash(id), Session.all(), System.system_time(:second) - 1)
      Lyn.State.reset_request_state()
      assert {401, "Unauthenticated"} = refused(client, :admin, "schema")
      assert page(client) == {200, :login}
    end

    test "is over when the account is gone, is no administrator any more, or has another password", %{client: client} do
      for {why, change, back} <- [
            {"another role", fn -> change("Ada", %{"role" => "staff"}) end, fn -> change("Ada", %{"role" => "admin"}) end},
            {"no role", fn -> change("Ada", %{"role" => nil}) end, fn -> change("Ada", %{"role" => "admin"}) end},
            {"another password", fn -> change("Ada", %{"password" => Auth.hash("new")}) end, fn -> change("Ada", %{"password" => Auth.hash("Ada knows")}) end},
            {"no account", fn -> Db.table("users") |> Query.where("id", 1) |> Query.delete() end, fn -> :ok end}
          ],
          way <- [:quick, :password] do
        cookies(%{})
        if row("Ada") == nil, do: Db.statement("INSERT INTO users (id, name, email, password, role) VALUES (1, 'Ada', 'ada@example.com', ?, 'admin')", [Auth.hash("Ada knows")])
        RateLimiter.reset()
        if way == :quick, do: sign_in(client), else: assert({200, _, _} = login(client, %{"email" => "ada@example.com", "password" => "Ada knows"}))
        assert %{"loggedIn" => true} = admin(client, "schema")
        change.()
        assert {why, way, {401, "Unauthenticated"}} == {why, way, refused(client, :admin, "schema")}
        # ... and stays so, also when that is taken back
        back.()
        assert {why, way, 401} == {why, way, client |> refused(:admin, "schema") |> elem(0)}
      end
    end

    test "without a mark, from before there were marks, is over", %{client: client} do
      sign_in(client)
      [{_, id}] = Map.to_list(cookies())
      assert %{"loggedIn" => true} = admin(client, "schema")

      for session <- [%{"kind" => "quick", "id" => 1}, %{"kind" => "users", "id" => 1}, %{"kind" => "users", "id" => 1, "mark" => nil}, %{"user" => %{"id" => 1, "role" => "admin"}}, %{"kind" => "env", "user" => %{"role" => "admin"}}, "admin", true, []] do
        Lyn.State.reset_request_state()
        Session.load_from_request(%{cookies: %{Session.cookie_name() => id}})
        Session.put("_lyn_admin_auth", session)
        Session.save()
        Lyn.State.reset_request_state()
        assert {session, {401, "Unauthenticated"}} == {session, refused(client, :admin, "schema")}
      end
    end
  end

  describe "in production" do
    test "the console is there only for whom the app names, and tells nobody why", %{client: client} do
      ready(client) |> sign_in()
      Env.set("LYN_ENV", "production")
      Env.set("APP_KEY", String.duplicate("0123456789abcdef", 4))
      assert {status, _} = refused(client, :admin, "schema")
      assert status in [401, 403]
      assert client |> refused(:admin, "dev-login", %{"id" => 1}) |> elem(0) == 403
      {status, which} = page(client)
      assert status == 403 and which == :forbidden
      assert Access.env_credentials?() == false
    end

    test "a failing panel says nothing of the reason", %{dir: dir} do
      Env.set("LYN_ENV", "production")
      Env.set("APP_KEY", String.duplicate("0123456789abcdef", 4))
      app = dir |> Lyn.Project.from_dir() |> Lyn.Http.App.new() |> Lyn.Http.App.admin(guard: fn _ -> true end)
      Lyn.Admin.register("broken", fn -> raise "secret path /srv" end, group: "Notes", type: :action, title: "Broken")
      response = call(AppTester.new(app), "/_lyn/admin/api/invoke", admin_headers(), %{"id" => "registered:broken"})
      assert %{"ok" => false, "status" => 500, "error" => "Internal Server Error"} = TestResponse.json(response)
      assert is_binary(DevApp.folder(%{}))
    end
  end

  defp login_from(client, email) do
    response = AppTester.request(client, "POST", "/_lyn/admin/api/login", JSON.encode!(%{"email" => email, "password" => "guess"}), admin_headers())
    {TestResponse.status(response), TestResponse.header(response, "retry-after")}
  end
end
