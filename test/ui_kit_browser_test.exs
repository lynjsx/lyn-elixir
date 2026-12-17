defmodule Lyn.UiKitBrowserTest do
  @moduledoc "The ready-made components, worked on as a visitor does."
  use ExUnit.Case, async: false

  alias Lyn.{Project, State}
  alias Lyn.Http.App
  alias Lyn.Testing.{AppTester, TestResponse}
  alias Lyn.Ui.UiKit

  @node System.find_executable("node")
  @moduletag skip: if(@node, do: false, else: "needs node")

  setup do
    State.reset_all()
    dir = Path.join(System.tmp_dir!(), "lyn_uikit_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ui/pages"))
    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "KitTest.Ui"}, "navigation": "ssr"}))
    for item <- UiKit.catalog(), do: UiKit.add(item["name"], Path.join(dir, "ui/components"))

    on_exit(fn ->
      State.reset_all()
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  defp drive(dir, markup, steps) do
    File.write!(Path.join(dir, "ui/pages/index.lynx"), "def Index() do\n  <main>#{markup}</main>\nend\n")
    html = dir |> Project.from_dir() |> App.new() |> AppTester.new() |> AppTester.get("/") |> TestResponse.assert_ok!() |> TestResponse.body()
    page = Path.join(dir, "page.html")
    File.write!(page, html)
    {out, 0} = System.cmd(@node, [Path.join(__DIR__, "js/drive_page.mjs"), page | steps])
    %{"texts" => texts, "errors" => errors} = JSON.decode!(out)
    assert errors == []
    texts
  end

  test "DataTable sorts and turns pages without ids, and numbers as numbers", %{dir: dir} do
    rows = ~s([%{"name" => "b", "price" => 10.5}, %{"name" => "C", "price" => 2}, %{"name" => "a", "price" => 100}])
    columns = ~s([%{"key" => "name", "label" => "Name"}, %{"key" => "price", "label" => "Price"}])
    markup = ~s(<DataTable rows={#{rows}} columns={#{columns}} per_page={2} />)

    steps = ["text tr", "click th 1", "text tr", "click th 1", "text tr", "click th 0", "click th 0", "text tr", "click button 1", "text tr"]
    shown = for [_header | rows] <- drive(dir, markup, steps), do: Enum.map(rows, &String.replace(&1, ~r/\s+/, ""))
    assert shown == [["b10.5", "C2"], ["C2", "b10.5"], ["a100", "b10.5"], ["C2", "b10.5"], ["a100"]]
  end

  test "CrudPanel gives a new row an id that no other has", %{dir: dir} do
    markup = ~s(<CrudPanel title="Tags" columns={[%{"key" => "name", "label" => "Name"}]} initial_rows={[%{"id" => 1, "name" => "red"}, %{"id" => 2, "name" => "green"}]} />)
    # Delete the first, add one, then delete that one: the green one has to stay
    [[_header | rows]] = drive(dir, markup, ["click button 1", "type input 1 blue", "click button 0", "click button 2", "text tr"])
    assert [row] = rows
    assert row =~ "green"
  end

  test "VirtualList and Pagination run without errors", %{dir: dir} do
    rows = "Enum.map(1..50, fn i -> %{\"id\" => i, \"line\" => \"line \#{i}\"} end)"
    markup = ~s(<VirtualList rows={#{rows}} columns={[%{"key" => "line", "label" => "Line"}]} /><Pagination page={2} last_page={5} total={90} />)
    assert [[_ | _]] = drive(dir, markup, ["type input 0 49", "text section"])
  end
end
