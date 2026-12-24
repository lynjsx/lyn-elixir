defmodule Lyn.RpcCallableTest do
  @moduledoc """
  POST /_lyn/rpc answers for the functions browser code calls, and for no others: what else a .lynx file defines is
  unknown to it, for a visitor and for who is signed in.
  """
  use ExUnit.Case, async: false

  alias Lyn.{Admin, Auth, Permissions, Project, State}
  alias Lyn.Auth.Session
  alias Lyn.Config.Env
  alias Lyn.Http.App
  alias Lyn.Runtime.{ComponentRegistry, ServerRegistry}
  alias Lyn.Testing.{AppTester, TestResponse}

  @page """
  alias Call.Ui.Actions.Orders
  alias Call.Ui.Helpers

  def greet(name :: string), do: "hi " <> name
  def rows(n), do: [n]
  def price(n), do: n * 2
  def through_call(x), do: x
  def own_helper(x), do: greet(x)
  def find(id), do: "one " <> to_string(id)
  def find(id, everything), do: ran("find/2 " <> to_string(id) <> to_string(everything))
  @route "/api/report"
  def report(), do: "the report"
  def delete_everything(), do: ran("delete_everything")
  def admin_ping(), do: ran("admin_ping")
  def named_in_text(), do: ran("named_in_text")
  defp private_one(), do: ran("private_one")

  @admin title: "Purge"
  def purge(), do: ran("purge")

  @auth
  def mine(), do: "mine"

  def ran(what) do
    send(:rpc_callable_test, {:ran, what})
    what
  end

  def Index() do
    msg = state(own_helper("a") <> private_one())
    n = state(1)
    live_rows = live("orders", rows(1))
    {data, _, _, _, run, _} = call(fn -> through_call(1) end, lazy: true)
    later = fn -> Orders.pay(n) end

    <main>
      <button onClick={fn -> msg = greet("a") end}>{msg}</button>
      <button onClick={fn -> mine() end}>{length(live_rows)}{data}</button>
      <button onClick={fn -> msg = find(3) end}>x</button>
      <button onClick={fn -> later.() end}>{price(n)}</button>
      <button onClick={run}>{~s|window.__lyn.callServer("Call.Ui.Pages.named_in_text", [])|}</button>
      <p>{Helpers.shown("x")}</p>
    </main>
  end
  """

  @orders """
  defmodule Call.Ui.Actions.Orders do
    def pay(n), do: n + 1
    def refund_all(), do: send(:rpc_callable_test, {:ran, "refund_all"})
  end
  """

  @helpers """
  defmodule Call.Ui.Helpers do
    def shown(x), do: x
  end
  """

  setup do
    reset()
    Process.register(self(), :rpc_callable_test)
    dir = Path.join(System.tmp_dir!(), "lyn_callable_#{System.unique_integer([:positive])}")
    write = fn path, code -> path = Path.join(dir, path); File.mkdir_p!(Path.dirname(path)); File.write!(path, code) end
    write.("lyn.json", ~s({"sources": {"ui": "Call.Ui"}, "bootstrap": "app/boot.exs"}))
    write.("ui/pages/index.lynx", @page)
    write.("ui/actions/orders.lynx", @orders)
    write.("ui/helpers.lynx", @helpers)
    write.("app/boot.exs", "defmodule Call.Boot do\n  def wipe(), do: send(:rpc_callable_test, {:ran, \"wipe\"})\nend\n")

    proj = Project.from_dir(dir)
    assert Project.boot(proj).errors == []

    on_exit(fn ->
      reset()
      File.rm_rf!(dir)
    end)

    app = App.new(proj)
    visitor = AppTester.new(app)
    user = AppTester.acting_as(visitor, %{"id" => 1, "name" => "Mia", "role" => "admin"})
    {:ok, app: app, visitor: visitor, user: user, write: write, dir: dir}
  end

  defp reset do
    State.reset_request_state()
    Env.reset()
    Auth.reset()
    Admin.reset()
    Permissions.reset()
    Session.reset()
    ComponentRegistry.reset()
    ServerRegistry.reset()
    State.clear_global(:project)
  end

  defp rpc(client, name, args \\ []), do: client |> AppTester.rpc(name, args) |> then(&{TestResponse.status(&1), TestResponse.json(&1)})

  # As for a function that was never there
  defp unknown?(client, name) do
    {status, json} = rpc(client, name)
    {404, %{"error" => for_unknown}} = rpc(client, "Call.Ui.Pages.never_there")
    status == 404 and json == %{"ok" => false, "error" => String.replace(for_unknown, "Call.Ui.Pages.never_there", name)}
  end

  test "what the page calls answers: from a handler, markup, live(), call() and another file", %{visitor: visitor, user: user} do
    for client <- [visitor, user] do
      assert {200, %{"result" => "hi a"}} = rpc(client, "Call.Ui.Pages.greet", ["a"])
      assert {200, %{"result" => 4}} = rpc(client, "Call.Ui.Pages.price", [2])
      assert {200, %{"result" => [3]}} = rpc(client, "Call.Ui.Pages.rows", [3])
      assert {200, %{"result" => 7}} = rpc(client, "Call.Ui.Pages.through_call", [7])
      assert {200, %{"result" => 2}} = rpc(client, "Call.Ui.Actions.Orders.pay", [1])
    end

    assert {401, _} = rpc(visitor, "Call.Ui.Pages.mine")
    assert {200, %{"result" => "mine"}} = rpc(user, "Call.Ui.Pages.mine")
  end

  test "nothing else does, anonymous or signed in, alone or in a batch", %{visitor: visitor, user: user} do
    closed =
      ~w(delete_everything report admin_ping purge private_one own_helper named_in_text ran Index index.C)
      |> Enum.map(&"Call.Ui.Pages.#{&1}")
      |> Kernel.++(~w(Call.Ui.Actions.Orders.refund_all Call.Ui.Helpers.shown Call.Boot.wipe Boot.wipe))
      |> Kernel.++(~w(System.halt Elixir.System.halt File.rm_rf File.cwd! Kernel.self erlang.halt Call.Ui.Pages.IndexLynx.delete_everything))

    for client <- [visitor, user], name <- closed do
      assert unknown?(client, name), name
    end

    batch = for name <- closed, do: %{"fn" => name, "args" => []}
    response = AppTester.post(user, "/_lyn/rpc", %{"batch" => batch}, %{"x-lyn-rpc" => "1", "content-type" => "application/json"})
    assert Enum.all?(TestResponse.json(response)["results"], &(&1["ok"] == false and &1["status"] == 404))
    refute_received {:ran, _}
  end

  test "of a name with several arities, only the called one", %{visitor: visitor, user: user} do
    for client <- [visitor, user] do
      assert {200, %{"result" => "one 3"}} = rpc(client, "Call.Ui.Pages.find", [3])
      assert {400, %{"error" => "Too many arguments" <> _}} = rpc(client, "Call.Ui.Pages.find", [3, true])
      assert {400, %{"error" => "Unknown named argument" <> _}} = rpc(client, "Call.Ui.Pages.find", %{"id" => 3, "everything" => true})
    end

    refute_received {:ran, _}
    assert visitor |> AppTester.get("/api/report") |> TestResponse.status() == 200
  end

  test "a called function answers to its own name only", %{visitor: visitor} do
    for name <- ["call.ui.pages.greet", "Call.Ui.Pages.GREET", "Elixir.Call.Ui.Pages.greet", "Call\\Ui\\Pages\\greet", "greet", "Pages.greet", " Call.Ui.Pages.greet", "Call.Ui.Pages.greet\n"] do
      assert {404, _} = rpc(visitor, name, ["a"])
    end
  end

  test "losing its last caller closes a function, gaining one opens it, and so does removing the caller's file", %{app: app, visitor: visitor, write: write, dir: dir} do
    write.("ui/pages/two.lynx", ~s|alias Call.Ui.Actions.Orders\ndef Two() do\n  n = state(0)\n  <button onClick={fn -> n = Orders.pay(n) end}>{n}</button>\nend\n|)
    write.("ui/pages/index.lynx", "def delete_everything(), do: \"asked\"\ndef Index() do\n  m = state(\"\")\n  <button onClick={fn -> m = delete_everything() end}>{m}</button>\nend\n")
    later = fn -> AppTester.new(app) end

    assert {200, %{"result" => "asked"}} = rpc(visitor, "Call.Ui.Pages.delete_everything")
    assert {200, _} = rpc(later.(), "Call.Ui.Actions.Orders.pay", [1])
    assert unknown?(later.(), "Call.Ui.Pages.greet")

    File.rm!(Path.join(dir, "ui/pages/two.lynx"))
    assert unknown?(later.(), "Call.Ui.Actions.Orders.pay")
  end

  test "the console runs what is marked @admin, also when no page calls it, and finds nothing else by its name", %{app: app} do
    hot = App.hot(app)
    console = AppTester.new(hot)
    headers = %{"x-lyn-admin" => "1", "sec-fetch-site" => "same-origin", "content-type" => "application/json"}
    schema = console |> AppTester.get("/_lyn/admin/api/schema", headers) |> TestResponse.assert_ok!() |> TestResponse.json()

    # (what isn't "admin_rpc" the console's page would ask for at /_lyn/rpc)
    assert [%{"kind" => "admin_rpc", "id" => id}] = Enum.filter(schema["items"], &(&1["fn"] == "Call.Ui.Pages.purge"))
    ran = AppTester.post(console, "/_lyn/admin/api/invoke", %{"id" => id, "args" => %{}}, headers)
    assert %{"ok" => true, "result" => "purge"} = TestResponse.json(ran)
    assert_received {:ran, "purge"}
    assert unknown?(console, "Call.Ui.Pages.purge")

    # A helper with neither an address nor a page that calls it stays a helper, whatever its name
    refute Enum.any?(schema["items"], &(&1["fn"] == "Call.Ui.Pages.admin_ping"))

    for id <- ["admin_rpc:Call.Ui.Pages.admin_ping", "rpc:Call.Ui.Pages.admin_ping"] do
      assert console |> AppTester.post("/_lyn/admin/api/invoke", %{"id" => id, "args" => %{}}, headers) |> TestResponse.status() == 404
    end

    assert unknown?(console, "Call.Ui.Pages.admin_ping")

    refused = AppTester.post(AppTester.with_ip(console, "203.0.113.9"), "/_lyn/admin/api/invoke", %{"id" => "admin_rpc:Call.Ui.Pages.purge", "args" => %{}}, headers)
    assert TestResponse.status(refused) in [401, 403]
    refute_received {:ran, _}
  end
end
