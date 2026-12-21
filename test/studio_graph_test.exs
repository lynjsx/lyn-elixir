defmodule Lyn.StudioGraphTest do
  @moduledoc "The component graph Lyn Studio draws: props, what renders what, pages, layouts and contexts."
  use ExUnit.Case, async: false

  alias Lyn.Http.{App, Request}
  alias Lyn.Project
  alias Lyn.Runtime.{ComponentRegistry, ServerRegistry}
  alias Lyn.State

  setup do
    State.reset_all()
    base = Path.join(System.tmp_dir!(), "lyn_graph_#{System.unique_integer([:positive])}") |> Path.expand()

    write(base, %{
      "lyn.json" => ~s({"sources": {"ui": "Pg.Ui"}, "bootstrap": "boot.exs"}),
      "boot.exs" => """
      alias Lyn.Context
      Context.define("locale", fn -> "en" end)
      Lyn.Context.define("cart", fn -> [] end)
      """,
      "ui/components/card.lynx" => """
      def Card(title :: string, count \\\\ 0, children \\\\ nil) do
        locale = Context.get("locale")
        <div><h2>{title} {locale}</h2>{count}{children}</div>
      end

      def Unused() do
        <p>x</p>
      end
      """,
      "ui/pages/layout.lynx" => """
      def Layout(children \\\\ nil) do
        cart = context("cart", [])
        <main><span>{length(cart)}</span>{children}</main>
      end
      """,
      "ui/pages/index.lynx" => """
      def Index() do
        cart = context("cart", [])
        <section>
          <Card title="Cart" count={length(cart)}>
            <button onClick={fn -> cart = cart ++ [1] end}>Add</button>
          </Card>
          {for i <- [1, 2], do: <Card title={i} key={i} />}
          <Missing />
        </section>
      end
      """
    })

    on_exit(fn ->
      State.reset_all()
      ComponentRegistry.reset()
      ServerRegistry.reset()
      File.rm_rf!(base)
    end)

    {:ok, base: base}
  end

  defp write(base, files) do
    for {name, text} <- files do
      path = Path.join(base, name)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, text)
    end
  end

  test "props, what renders what, pages, layouts and contexts", %{base: base} do
    graph = Project.graph(Project.from_dir(base))
    assert graph["problems"] == []
    by_id = Map.new(graph["components"], &{&1["id"], &1})
    assert by_id |> Map.keys() |> Enum.sort() == ["Pg.Ui.Components.Card", "Pg.Ui.Components.Unused", "Pg.Ui.Pages.Index", "Pg.Ui.Pages.Layout"]
    assert Enum.map(graph["components"], & &1["file"]) == ["ui/components/card.lynx", "ui/components/card.lynx", "ui/pages/index.lynx", "ui/pages/layout.lynx"]

    card = by_id["Pg.Ui.Components.Card"]
    assert card["kind"] == "component"
    assert card["line"] == 1
    assert card["route"] == nil

    assert card["props"] == [
             %{"name" => "title", "type" => "string", "required" => true, "default" => nil},
             %{"name" => "count", "type" => "", "required" => false, "default" => "0"},
             %{"name" => "children", "type" => "", "required" => false, "default" => "nil"}
           ]

    assert card["contexts"] == [%{"id" => "server:locale", "key" => "locale", "kind" => "server", "access" => "read"}]
    assert by_id["Pg.Ui.Components.Unused"]["line"] == 6

    index = by_id["Pg.Ui.Pages.Index"]
    assert index["kind"] == "page"
    assert index["route"] == "/"
    assert index["layouts"] == ["Pg.Ui.Pages.Layout"]

    # Tags inside {...} count too; one that no file defines has no component
    assert index["renders"] == [
             %{"component" => "Pg.Ui.Components.Card", "tag" => "Card", "props" => ["title", "count", "children"], "line" => 4},
             %{"component" => "Pg.Ui.Components.Card", "tag" => "Card", "props" => ["title"], "line" => 7},
             %{"component" => nil, "tag" => "Missing", "props" => [], "line" => 8}
           ]

    # A handler binds the variable again: the page writes the context
    assert index["contexts"] == [%{"id" => "client:cart", "key" => "cart", "kind" => "client", "access" => "write", "variable" => "cart"}]

    layout = by_id["Pg.Ui.Pages.Layout"]
    assert layout["kind"] == "layout"
    assert layout["layouts"] == []
    assert [%{"id" => "client:cart", "access" => "read"}] = layout["contexts"]

    contexts = Map.new(graph["contexts"], &{&1["id"], &1})
    assert Enum.map(graph["contexts"], & &1["id"]) == ["client:cart", "server:cart", "server:locale"]
    assert contexts["client:cart"]["default"] == "[]"
    assert contexts["client:cart"]["readers"] == ["Pg.Ui.Pages.Index", "Pg.Ui.Pages.Layout"]
    # (what the server defines is the first value of context("cart"))
    assert contexts["client:cart"]["writers"] == ["Pg.Ui.Pages.Index", "boot.exs"]
    assert contexts["server:locale"]["writers"] == ["boot.exs"]
    assert contexts["server:locale"]["readers"] == ["Pg.Ui.Components.Card"]
    assert contexts["server:locale"]["default"] == nil
  end

  test "a file that can't be read is reported, and the rest is still drawn", %{base: base} do
    write(base, %{"ui/components/broken.lynx" => "def Broken() do\n  <div>\nend\n"})
    graph = Project.graph(Project.from_dir(base))
    assert [%{"file" => "ui/components/broken.lynx", "line" => line, "message" => message}] = graph["problems"]
    assert is_integer(line) and message =~ "Unclosed"
    assert length(graph["components"]) == 4
  end

  test "Studio has the Components tab with the shared view, and the endpoint answers" do
    proj = Project.from_dir("examples/site")
    Project.boot(proj)
    app = App.new(proj) |> App.hot()

    page = App.handle(app, Request.new(method: "GET", path: "/_lyn/studio", raw_peer: "127.0.0.1", headers: %{"host" => "127.0.0.1:8080"}))
    assert page.status == 200
    assert page.body =~ ~s(data-tab="graph")
    assert page.body =~ "window.LynGraph = { mount, layout };"
    assert page.body =~ "LynGraph.mount(box, data)"

    hdrs = %{"host" => "127.0.0.1:8080", "x-lyn-studio" => "1", "sec-fetch-site" => "same-origin"}
    resp = App.handle(app, Request.new(method: "GET", path: "/_lyn/studio/api/graph", raw_peer: "127.0.0.1", headers: hdrs))
    assert resp.status == 200
    data = JSON.decode!(resp.body)
    assert Enum.count(data["components"], &(&1["kind"] == "page")) >= 4
    assert Enum.any?(data["contexts"], &(&1["id"] == "client:cart"))
    assert data["problems"] == []

    no_hdr = App.handle(app, Request.new(method: "GET", path: "/_lyn/studio/api/graph", raw_peer: "127.0.0.1", headers: %{"host" => "127.0.0.1:8080"}))
    assert no_hdr.status == 403
    remote = App.handle(app, Request.new(method: "GET", path: "/_lyn/studio/api/graph", raw_peer: "203.0.113.5", headers: hdrs))
    assert remote.status == 403
  end
end
