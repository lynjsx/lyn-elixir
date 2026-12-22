defmodule Lyn.AdminPanelsTest do
  @moduledoc "What the console shows and runs: panels' options, answers of every kind, services elsewhere, and who may use what."
  use ExUnit.Case, async: false

  import Lyn.Test.FullApp

  alias Lyn.{Admin, Auth, Project}
  alias Lyn.Admin.{AdminPanel, Discovery, SignIn}
  alias Lyn.Cli.UiScaffold
  alias Lyn.Config.Env
  alias Lyn.Http.{App, Response}
  alias Lyn.Runtime.{RpcError, ServerRegistry}
  alias Lyn.Service.Mesh
  alias Lyn.Testing.{AppTester, TestResponse}

  defmodule Gadget do
    use Lyn.Db.Model, table: "gadgets", fillable: ["title", "price", "extra"], hidden: ["secret"], casts: %{"price" => :float, "extra" => :json}
  end

  defmodule Bare do
    use Lyn.Db.Model, table: "bares"
  end

  @files %{
    "lyn.json" => ~s({"sources": {"ui": "Panels.Ui"}}),
    "ui/api/panels.lynx" => """
    @route "/api/admin/users/{id}", method: :delete
    def remove_user(id :: integer), do: %{"gone" => id}

    @route "/api/admin"
    def home(), do: "home"

    @route "/admin/{id}"
    def one(id), do: id

    @admin title: "Billing", service: "x"
    @service "billing"
    def bill(n :: integer), do: n

    @admin title: "Hidden", hidden: true
    def hidden(), do: 1

    @admin type: :custom, title: "Odd", group: "日本"
    def odd(token :: string, homepage_url :: string \\\\ "", date :: string \\\\ "", mail_body \\\\ nil), do: [token, homepage_url, date, mail_body]

    def open_one(), do: "open"
    """,
    "ui/pages/index.lynx" => """
    def Index() do
      said = state("")
      <main>
        <button onClick={fn -> said = Panels.Ui.Api.open_one() end}>{said}</button>
        <button onClick={fn -> said = Panels.Ui.Api.odd("x") end}>odd</button>
      </main>
    end
    """
  }

  setup do
    {dir, app, client} = make(@files)
    {:ok, dir: dir, app: app, client: client, project: Project.from_dir(dir)}
  end

  defp invoke(client, id, args \\ %{}) do
    response = call(client, "/_lyn/admin/api/invoke", admin_headers(), %{"id" => id, "args" => args})
    {TestResponse.status(response), TestResponse.json(response)}
  end

  test "options that aren't any, or of another type, are refused when the app is made", %{project: project} do
    for {opts, why} <- [{[abilty: "admin"], "no option :abilty"}, {[guard: fn -> true end], "guard: takes a function with 1"}, {[guard: true], "guard: takes a function"}, {[authenticate: fn _ -> true end], "authenticate: takes a function with 2 or 3"}] do
      assert assert_raise(ArgumentError, fn -> AdminPanel.new(project, opts) end).message =~ why
    end

    assert %{prefix: "/_lyn/admin", title: "Lyn Admin"} = AdminPanel.new(project, prefix: "/", ability: nil)
    assert %{prefix: "/desk", ability: "staff"} = AdminPanel.new(project, prefix: "desk/", ability: :staff)
    assert AdminPanel.prefix() == "/_lyn/admin"
    assert "table" in Admin.types()
    for {id, handler} <- [{" ", fn -> 1 end}, {"x", fn _, _, _ -> 1 end}], do: assert_raise(ArgumentError, fn -> Admin.register(id, handler) end)
    assert_raise ArgumentError, ~r/Invalid admin type "tabel"/, fn -> Admin.register("x", fn -> 1 end, type: "tabel") end
    assert_raise ArgumentError, fn -> Admin.group(" ") end
  end

  test "a registered function may take nothing, its arguments, or the request too, and answer with anything", %{client: client} do
    Admin.register("none", fn -> "nothing" end)
    Admin.register("both", fn args, req -> [args["a"], req.method] end)
    Admin.register("page", fn -> Response.json(%{"made" => 1}, 201) end)
    Admin.register("empty", fn -> Response.new(204, %{}, nil) end)
    Admin.register("refuses", fn -> Response.json(%{"error" => "No paper"}, 409) end)
    Admin.register("breaks", fn -> Response.text("oh", 502) end)
    Admin.register("rpc", fn -> raise RpcError, message: "Too soon", status: 425, data: %{"wait" => 3} end)
    Admin.register("odd", fn -> %{pid: {self(), <<255>>}, big: 9_007_199_254_740_993} end)
    Admin.register("mapped", fn -> raise KeyError, key: "x", term: %{} end)
    Admin.register("throws", fn -> raise "Boom é </script>" end)

    assert {200, %{"ok" => true, "status" => 200, "result" => "nothing", "durationMs" => _}} = invoke(client, "registered:none")
    assert {200, %{"result" => ["x\n🍵", "POST"]}} = invoke(client, "registered:both", %{"a" => "x\n🍵"})
    assert {200, %{"status" => 201, "result" => %{"made" => 1}}} = invoke(client, "registered:page")
    assert {200, %{"status" => 204, "result" => ""}} = invoke(client, "registered:empty")
    assert {409, %{"ok" => false, "error" => "No paper", "result" => %{"error" => "No paper"}}} = invoke(client, "registered:refuses")
    assert {502, %{"error" => "The function answered with 502", "result" => "oh"}} = invoke(client, "registered:breaks")
    assert {425, %{"error" => "Too soon", "data" => %{"wait" => 3}}} = invoke(client, "registered:rpc")
    assert {200, %{"result" => %{"big" => "9007199254740993", "pid" => "" <> _}}} = invoke(client, "registered:odd")
    assert {500, %{"error" => "Boom é </script>"}} = invoke(client, "registered:throws")
    assert {500, %{"error" => "key \"x\" not found" <> _}} = invoke(client, "registered:mapped")
    ServerRegistry.configure(exception_mapper: fn e -> if is_struct(e, KeyError), do: %RpcError{message: "Not there", status: 404} end)
    assert {404, %{"error" => "Not there"} = answer} = invoke(client, "registered:mapped")
    refute Map.has_key?(answer, "data")
    assert {404, %{"error" => "Unknown admin action 'registered:gone'"}} = invoke(client, "registered:gone")
  end

  test "a function of a service that runs elsewhere is called there, with its refusals", %{client: client} do
    me = self()

    sender = fn request ->
      send(me, {:sent, JSON.decode!(request.body)})
      {status, body} = Process.get(:answer)
      {:ok, %{status: status, body: JSON.encode!(body)}}
    end

    Env.set("INTERNAL_SERVICE_KEY", String.duplicate("s", 40))
    Mesh.configure("gateway", %{"billing" => ["https://billing.example/_lyn/rpc"]}, http_sender: sender)
    id = "admin_rpc:Panels.Ui.Api.bill"
    Process.put(:answer, {200, %{"ok" => true, "result" => 42}})
    assert {200, %{"result" => 42}} = invoke(client, id, %{"n" => 1})
    assert_received {:sent, %{"fn" => "Panels.Ui.Api.bill", "args" => %{"n" => 1}}}
    Process.put(:answer, {402, %{"ok" => false, "error" => "Pay first", "data" => %{"due" => 5}}})
    assert {402, %{"error" => "Pay first", "data" => %{"due" => 5}}} = invoke(client, id, %{"n" => 1})
  end

  test "the app's own rule for calls holds in the console too", %{client: client} do
    ServerRegistry.configure(guard: fn fqn, _args -> fqn != "Panels.Ui.Api.odd" end)
    assert {403, %{"error" => "Forbidden"}} = invoke(client, "admin_rpc:Panels.Ui.Api.odd", %{"token" => "x"})
    ServerRegistry.configure(guard: nil)
    assert {200, %{"result" => _}} = invoke(client, "admin_rpc:Panels.Ui.Api.odd", %{"token" => "x"})
    assert {404, _} = invoke(client, "admin_rpc:Panels.Ui.Api.hidden")
  end

  test "what isn't marked is found by its address, all of it when asked, and nothing when told not to", %{project: project} do
    Project.boot(project)
    find = fn opts -> Discovery.find(project, opts) |> elem(1) |> Map.new(&{&1["fn"] |> String.split(".") |> List.last(), &1}) end
    found = find.([])
    assert %{"group" => "Users", "groupSlug" => "users", "danger" => true, "confirm" => "Are you sure" <> _, "type" => "action", "placeholders" => ["id"], "discovery" => "convention", "params" => [%{"source" => "path", "input" => "number"}]} = found["remove_user"]
    assert %{"group" => "General", "type" => "table"} = found["home"]
    assert %{"group" => "General", "params" => [%{"valueType" => "mixed"}]} = found["one"]
    refute Map.has_key?(found, "open_one")
    odd = found["odd"]
    assert %{"group" => "日本", "groupSlug" => "general-2", "submitLabel" => "Execute", "autoLoad" => false} = odd
    assert Enum.map(odd["params"], & &1["input"]) == ["password", "url", "date", "textarea"]

    assert %{"kind" => "rpc", "discovery" => "convention"} = find.(include_all: true)["open_one"]
    assert find.(auto_discover: false) |> Map.keys() |> Enum.sort() == ["bill", "odd"]
    assert find.(show: fn item -> item["title"] == "Billing" end) |> Map.keys() == ["bill"]
  end

  test "something that breaks before a panel runs is a 500, whose reason only a developer sees", %{client: client} do
    Admin.register("bad", fn -> 1 end, order: {:not, "a number"}, fields: %{"x" => 7})
    assert {500, "" <> _} = refused(client, :admin, "schema")
  end

  describe "who gets in" do
    defp desk(project, opts), do: project |> App.new() |> App.admin(opts) |> AppTester.new()
    defp get(client, path, headers), do: AppTester.get(client, path, headers)

    test "without the console's own login page, the app's is where a visitor goes", %{project: project} do
      client = desk(project, ability: "staff", built_in_login: false)
      response = get(client, "/_lyn/admin", %{"accept" => "text/html"})
      assert {TestResponse.status(response), TestResponse.header(response, "location")} == {302, Auth.login_redirect()}
      assert get(client, "/_lyn/admin", %{"accept" => "application/json"}) |> TestResponse.status() == 401
    end

    test "a panel's ability counts for a guard's visitor without an account as the guard says", %{project: project} do
      Admin.register("money", fn -> 5 end, ability: "money")
      Admin.register("free", fn -> 6 end, ability: "")
      client = desk(project, guard: fn req -> req.headers["x-key"] == "k" end)
      headers = Map.put(admin_headers(), "x-key", "k")
      schema = client |> get("/_lyn/admin/api/schema", headers) |> TestResponse.json()
      assert Enum.any?(schema["items"], &(&1["title"] == "Money"))
      assert client |> get("/_lyn/admin/api/schema", admin_headers()) |> TestResponse.status() == 403
      run = fn id -> AppTester.request(client, "POST", "/_lyn/admin/api/invoke", JSON.encode!(%{"id" => id}), headers) |> TestResponse.json() end
      assert {run.("registered:money")["result"], run.("registered:free")["result"]} == {5, 6}
      # A function that is for the console only, over RPC: the guard decides there too
      rpc = fn headers -> AppTester.request(client, "POST", "/_lyn/rpc", ~s({"fn":"Panels.Ui.Api.odd","args":["x"]}), Map.merge(%{"x-lyn-rpc" => "1", "content-type" => "application/json"}, headers)) |> TestResponse.status() end
      assert {rpc.(%{}), rpc.(%{"x-key" => "k"})} == {403, 200}
    end

    test "an account with an odd role is none's administrator, and the page gets it as text" do
      refute Lyn.Admin.Access.admin_role?(%{"role" => ["admin"]})
      assert Lyn.Admin.Access.admin_role?(%{"role" => " Admin "})
      assert %{"id" => 1, "name" => "Ada", "email" => nil, "role" => "[1]"} = SignIn.shown(%{"id" => 1, "full_name" => "Ada", "role" => [1], "password" => "x"})
    end
  end

  describe "a CRUD page" do
    test "of a model that is loaded has the fields it may set", %{project: project, client: client} do
      Lyn.Db.connect("sqlite::memory:")
      result = UiScaffold.generate_crud("Lyn.AdminPanelsTest.Gadget", project)
      assert %{"table" => "gadgets", "component" => "Panels.Ui.Pages.Gadgets"} = result
      assert Enum.map(result["fields"], &{&1["name"], &1["type"]}) == [{"title", "string"}, {"price", "float"}, {"extra", "string"}]
      assert %{"table" => "bares", "fields" => [%{"name" => "name"}, %{"name" => "status"}]} = UiScaffold.generate_crud("Lyn.AdminPanelsTest.Bare", project)
      Lyn.Db.statement("CREATE TABLE categories (id INTEGER PRIMARY KEY, title TEXT)")
      assert %{"table" => "categories", "path" => path} = UiScaffold.generate_crud("categories", project)
      assert File.read!(path) =~ "def save_category("
      assert %{"ok" => true} = studio(client, "ui/crud", %{"model" => "Order"}) |> Map.take(["ok"])
    end
  end
end
