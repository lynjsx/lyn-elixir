defmodule Lyn.AdminSchemaTest do
  @moduledoc "What the console's page reads is what the server sends."
  use ExUnit.Case, async: false

  alias Lyn.{Admin, Project, State}
  alias Lyn.Http.{App, Request}
  alias Lyn.Testing.{AppTester, TestResponse}

  @headers %{"x-lyn-admin" => "1"}
  @page File.read!(Path.expand("../priv/ui/admin.html", __DIR__))

  setup do
    State.reset_all()
    dir = Path.join(System.tmp_dir!(), "lyn_admin_schema_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ui/admin"))
    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "SchemaTest.Ui"}}))

    File.write!(Path.join(dir, "ui/admin/panels.lynx"), """
    @admin group: "Orders", type: :form, fields: %{
      "status" => %{"options" => ["open", "paid"]},
      "place" => %{"type" => "select", "options" => %{"de" => "Germany"}},
      "total" => %{"options" => [%{"value" => 5, "label" => "Five"}], "min" => 1}
    }
    def create_order(total :: float, count :: integer, note, status :: string \\\\ "open", place \\\\ "de", tags :: list \\\\ [], vip :: boolean \\\\ false, city :: string | nil \\\\ nil) do
      %{"total" => total, "count" => count, "note" => note, "status" => status, "place" => place, "tags" => tags, "vip" => vip, "city" => city}
    end

    @admin group: "Orders", type: :action
    @route "/api/orders/{id}/lines/{line}", method: :delete
    def drop_line(id :: integer, line :: integer, why :: string \\\\ "") do
      %{"id" => id, "line" => line, "why" => why}
    end

    @admin group: "Orders", type: :import, columns: ["name"]
    @route "/api/orders/import", method: :post
    def take_file(file :: UploadedFile) do
      file.name
    end

    @auth "admin"
    def admin_ping(text :: string \\\\ "hi") do
      text
    end

    def admin_total(numbers :: list), do: Enum.sum(numbers)
    """)

    # A page that calls the function opens it to RPC, and so to the console
    File.mkdir_p!(Path.join(dir, "ui/pages"))

    File.write!(Path.join(dir, "ui/pages/ping.lynx"), """
    alias SchemaTest.Ui.Admin

    def Ping() do
      <button onClick={fn -> Admin.admin_ping("a") end}>Ping</button>
    end
    """)

    on_exit(fn ->
      State.reset_all()
      File.rm_rf!(dir)
    end)

    client = dir |> Project.from_dir() |> App.new(rpc_path: "/rpc") |> App.admin() |> AppTester.new()
    {:ok, client: client}
  end

  defp schema(client), do: client |> AppTester.get("/_lyn/admin/api/schema", @headers) |> TestResponse.assert_ok!() |> TestResponse.json()
  defp item(schema, id), do: Enum.find(schema["items"], &(&1["id"] == id)) || flunk("no #{id}")
  defp param(item, name), do: Enum.find(item["params"], &(&1["name"] == name))

  test "a group doesn't get the address of one of the page's own tabs", %{client: client} do
    for name <- ["Overview", "RBAC", "Docs", "R&D", "R D"], do: Admin.register("in #{name}", fn _ -> :ok end, group: name)
    slugs = Map.new(schema(client)["groups"], &{&1["name"], &1["slug"]})
    assert %{"Overview" => "overview-2", "RBAC" => "rbac-2", "Docs" => "docs-2", "Orders" => "orders"} = slugs
    assert Enum.sort([slugs["R&D"], slugs["R D"]]) == ["r-d", "r-d-2"]
  end

  test "JSON that is more than 64 levels deep is refused", %{client: client} do
    ask = fn levels -> client |> AppTester.request("POST", "/_lyn/admin/api/rbac/roles", String.duplicate("[", levels) <> String.duplicate("]", levels), Map.put(@headers, "content-type", "application/json")) end
    nested = fn levels -> ~s({"id":"x","args":) <> String.duplicate("[", levels - 1) <> String.duplicate("]", levels - 1) <> "}" end
    for levels <- [2, 65, 5000], do: assert(TestResponse.status(ask.(levels)) == 400)
    assert %Lyn.Http.JsonBody{} = Lyn.Http.JsonBody.of(Request.new(body: nested.(64)))
    for levels <- [65, 5000], do: assert_raise(Lyn.Http.JsonBody.Error, fn -> Lyn.Http.JsonBody.of(Request.new(body: nested.(levels))) end)
  end

  test "has every field that the page uses", %{client: client} do
    Admin.register("flush", fn _ -> :ok end, fields: %{"tag" => %{"options" => ["all", "routes"]}})
    schema = schema(client)
    used = fn name -> ~r/\b#{name}\??\.([a-zA-Z]+)/ |> Regex.scan(@page, capture: :all_but_first) |> List.flatten() |> Enum.uniq() end

    # (a language version of one port, which the framework's runtimeVersion took over)
    missing = used.("schema") -- (Map.keys(schema) ++ ["phpVersion", "luaVersion"])
    assert missing == [], "schema lacks #{inspect(missing)}"
    assert used.("schema\\.counts") -- Map.keys(schema["counts"]) == []
    for item <- schema["items"], do: assert(used.("it") -- Map.keys(item) == [], "#{item["id"]} lacks #{inspect(used.("it") -- Map.keys(item))}")

    # `p` is a parameter in forms and a permission in Access Control
    for item <- schema["items"], p <- item["params"] do
      assert used.("p") -- (Map.keys(p) ++ ~w(key description category sources isCustom)) == []
    end
  end

  test "counts", %{client: client} do
    Admin.register("flush", fn _ -> :ok end)
    assert %{"total" => 5, "endpoints" => 2, "rpcs" => 1, "adminRpcs" => 2, "groups" => 2, "byType" => %{"form" => _}} = schema(client)["counts"]
  end

  test "parameters say how the page should send them", %{client: client} do
    form = client |> schema() |> item("admin_rpc:SchemaTest.Ui.Admin.create_order")
    assert form["submitLabel"] == "Submit"
    assert form["fn"] == "SchemaTest.Ui.Admin.create_order"
    assert %{"valueType" => "float", "required" => true, "min" => 1, "step" => "any", "options" => [%{"value" => "5", "label" => "Five"}]} = param(form, "total")
    assert %{"valueType" => "int", "step" => "1", "input" => "number"} = param(form, "count")
    assert %{"required" => true, "nullable" => false} = param(form, "note")
    assert %{"input" => "select", "options" => [%{"value" => "open", "label" => "open"}, %{"value" => "paid", "label" => "paid"}]} = param(form, "status")
    assert %{"options" => [%{"value" => "de", "label" => "Germany"}], "nullable" => false, "default" => "de"} = param(form, "place")
    assert %{"valueType" => "array", "input" => "json"} = param(form, "tags")
    assert %{"input" => "checkbox"} = param(form, "vip")
    assert %{"nullable" => true} = param(form, "city")
  end

  test "addresses with parts, uploads and functions found by name can be called", %{client: client} do
    schema = schema(client)
    assert schema["rpcPath"] == "/rpc"
    assert schema["mode"] == "dev-loopback"
    assert item(schema, "endpoint:DELETE:/api/orders/{id}/lines/{line}")["placeholders"] == ["id", "line"]
    assert item(schema, "endpoint:POST:/api/orders/import")["hasUpload"] == true
    ping = item(schema, "rpc:SchemaTest.Ui.Admin.admin_ping")
    assert %{"kind" => "rpc", "fn" => "SchemaTest.Ui.Admin.admin_ping", "hasUpload" => false, "discovery" => "convention"} = ping
  end

  test "a helper that no page calls is never guessed from its name", %{client: client} do
    refute client |> schema() |> Map.fetch!("items") |> Enum.any?(&(&1["fn"] =~ "admin_total"))
  end

  test "registered functions may describe their arguments with fields", %{client: client} do
    Admin.register("flush", fn args -> args end, submit_label: "Go", fields: [{"tag", %{"options" => ["all"], "default" => "all"}}, {"days", %{"type" => "number"}}])
    flush = client |> schema() |> item("registered:flush")
    assert flush["submitLabel"] == "Go"
    assert [%{"name" => "tag", "label" => "Tag", "input" => "select", "default" => "all"}, %{"name" => "days", "valueType" => "float"}] = flush["params"]
  end
end
