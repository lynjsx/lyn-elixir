defmodule Lyn.CrudTest do
  @moduledoc "Pages that `lynx make:crud` and Studio's CRUD generator write: they fit the table, compile, and do what they say."
  use ExUnit.Case, async: false

  alias Lyn.Cli.UiScaffold
  alias Lyn.{Db, Project}
  alias Lyn.Db.Query
  alias Lyn.Test.DevApp
  alias Lyn.Testing.{AppTester, TestResponse}

  @node System.find_executable("node")

  setup do
    DevApp.reset()
    dir = DevApp.folder(%{"lyn.json" => ~s({"sources": {"ui": "Crud.Ui"}, "pages": "ui/pages"}), "ui/pages/index.lynx" => "def Index() do\n  <p>home</p>\nend\n"})
    Db.connect("sqlite::memory:")
    {:ok, dir: dir, project: Project.from_dir(dir)}
  end

  defp sql(text), do: Db.exec_raw(text)
  defp make(project, name, opts \\ []), do: UiScaffold.generate_crud(name, project, opts)
  defp names(result), do: Enum.map(result["fields"], & &1["name"])

  defp call(app, name, args) do
    response = AppTester.rpc(app, "Crud.Ui.Pages." <> name, args)
    answer = TestResponse.json(response)
    {TestResponse.status(response), if(answer["ok"], do: answer["result"], else: answer["error"])}
  end

  defp drive(url, path, steps) do
    {out, 0} = System.cmd(@node, [Path.join(__DIR__, "js/drive_live.mjs"), url, path | steps])
    %{"texts" => texts, "errors" => errors} = JSON.decode!(out)
    assert errors == []
    texts
  end

  describe "the table" do
    test "that is there is used as it is, singular or plural, and gets no second one", %{project: project} do
      sql("CREATE TABLE person (id INTEGER PRIMARY KEY, name TEXT NOT NULL, note TEXT); CREATE TABLE children (id INTEGER PRIMARY KEY, nick TEXT); CREATE TABLE news (id INTEGER PRIMARY KEY, title TEXT)")
      before = Db.select("SELECT name FROM sqlite_master ORDER BY name")
      assert %{"table" => "person", "component" => "Crud.Ui.Pages.Persons", "route" => "/persons"} = person = make(project, "Person")
      assert names(person) == ["name", "note"]
      assert %{"table" => "children", "component" => "Crud.Ui.Pages.Children", "route" => "/children"} = make(project, "children")
      assert %{"table" => "news", "route" => "/news"} = make(project, "News")
      assert Db.select("SELECT name FROM sqlite_master ORDER BY name") == before
      assert Project.check(project).problems == []
    end

    test "of something new has the fields that were given, or two to begin with", %{project: project} do
      assert %{"table" => "categories", "route" => "/categories"} = result = make(project, "Category")
      assert names(result) == ["name", "status"]
      result = make(project, "BlogPost", fields: "title:string, views:int, rate:float, live:bool, mail:email, body:text:nullable, id:int, odd type:what")
      assert %{"table" => "blog_posts", "route" => "/blog-posts"} = result
      assert Enum.map(result["fields"], &{&1["name"], &1["type"], &1["required"]}) ==
               [{"title", "string", true}, {"views", "int", true}, {"rate", "float", true}, {"live", "bool", true}, {"mail", "email", true}, {"body", "text", false}, {"oddtype", "string", true}]
    end

    test "that a page can't be written for says why, and writes nothing", %{project: project, dir: dir} do
      sql(~s|CREATE TABLE "order-items" (id INTEGER PRIMARY KEY); CREATE TABLE "a""b" (id INTEGER PRIMARY KEY); CREATE TABLE no_id (code TEXT)|)

      for {name, why} <- [
            {"order-items", ~r/letters, digits and underscores/},
            {"no_id", ~r/no id column/},
            {"1x", ~r/Invalid model name/},
            {"", ~r/Invalid model name/},
            {"../../x", ~r/Invalid model name|only have/},
            {"</script>", ~r/Invalid model name|only have/},
            {"Größe", ~r/only have|Invalid/},
            {"a\0b", ~r/only have|Invalid/},
            {String.duplicate("x", 129), ~r/129 characters long/}
          ] do
        assert_raise ArgumentError, why, fn -> make(project, name) end
      end

      assert_raise ArgumentError, ~r/201 fields/, fn -> make(project, "Wide", fields: Enum.map_join(1..201, ",", &"f#{&1}")) end
      assert_raise ArgumentError, ~r/characters long/, fn -> make(project, "Long", fields: String.duplicate("f", 129)) end
      assert File.ls!(Path.join(dir, "ui/pages")) == ["index.lynx"]
    end

    test "with columns whose names code can't have leaves them out", %{project: project} do
      sql(~s|CREATE TABLE odd (id INTEGER PRIMARY KEY, "first name" TEXT, "x</script>" TEXT, ok TEXT, "größe" TEXT)|)
      assert project |> make("odd") |> names() == ["ok"]
    end
  end

  describe "the page" do
    test "isn't written over another, unless told to, and one that can't work here isn't kept", %{project: project, dir: dir} do
      make(project, "Task")
      page = Path.join(dir, "ui/pages/tasks.lynx")
      assert_raise ArgumentError, ~r/already exists/, fn -> make(project, "Task") end
      File.write!(page, "def Tasks() do\n  <p>mine</p>\nend\n")
      assert_raise ArgumentError, ~r/already exists/, fn -> make(project, "Task") end
      assert File.read!(page) =~ "mine"
      make(project, "Task", force: true)
      refute File.read!(page) =~ "mine"

      # Another file has the component: two of a name can't be
      File.mkdir_p!(Path.join(dir, "ui/pages"))
      File.write!(Path.join(dir, "ui/pages/shop.lynx"), "def Orders() do\n  <p>shop</p>\nend\n")
      assert_raise ArgumentError, ~r/not kept/, fn -> make(project, "Order") end
      refute File.exists?(Path.join(dir, "ui/pages/orders.lynx"))
      assert Project.check(project).problems == []
    end

    test "is at the address of the project's own pages folder" do
      dir = DevApp.folder(%{"lyn.json" => ~s({"sources": {"lib/web": "Shop"}, "pages": "lib/web/screens"}), "lib/web/screens/index.lynx" => "def Index() do\n  <p>x</p>\nend\n"})
      result = dir |> Project.from_dir() |> make("Item")
      assert result["path"] == Path.join(dir, "lib/web/screens/items.lynx")
      assert %{"component" => "Shop.Screens.Items", "route" => "/items"} = result
    end

    test "saves, changes, finds, sorts and deletes rows", %{project: project} do
      sql("CREATE TABLE products (id INTEGER PRIMARY KEY, title TEXT NOT NULL, price REAL, stock INT, live BOOLEAN NOT NULL DEFAULT 1)")
      make(project, "Product")
      app = project |> Lyn.Http.App.new() |> AppTester.new()
      odd = "Tee \"</script>\" 日本 \u{1F375}\nline"

      assert {200, true} = call(app, "save_product", [%{"title" => odd, "price" => "2.5", "stock" => "", "live" => false}])
      assert {200, true} = call(app, "save_product", [%{"title" => "Zimt", "price" => "", "stock" => "7"}])
      assert {422, _} = call(app, "save_product", [%{"title" => ""}])
      assert {422, _} = call(app, "save_product", [%{"title" => "x", "price" => "cheap"}])
      assert {200, %{"items" => [%{"title" => ^odd, "price" => 2.5, "stock" => nil, "live" => 0} = tea, %{"title" => "Zimt", "stock" => 7}], "total" => 2}} = call(app, "list_products", ["", "title", "asc", 1])

      # A column that isn't one of the page's sorts by id: it is never put into the SQL
      assert {200, %{"items" => [%{"id" => 2}, %{"id" => 1}]}} = call(app, "list_products", ["", "title; DROP TABLE products", "x", 1])
      assert {200, %{"items" => [%{"id" => 1}]}} = call(app, "list_products", ["日本", "id", "DESC", 1])
      assert {200, true} = call(app, "save_product", [Map.put(tea, "title", "Tea")])
      assert {200, true} = call(app, "delete_product", [2])
      assert {200, false} = call(app, "delete_product", [2])
      assert [%{"title" => "Tea", "price" => 2.5}] = Db.select("SELECT * FROM products")
      assert app |> AppTester.get("/products") |> TestResponse.assert_ok!() |> TestResponse.body() =~ "Tea"
    end

    test "gives new rows ids in a table that doesn't count by itself", %{project: project} do
      sql("CREATE TABLE tags (id TEXT PRIMARY KEY, name TEXT NOT NULL) WITHOUT ROWID")
      make(project, "tags")
      app = project |> Lyn.Http.App.new() |> AppTester.new()
      for name <- ["b", "a"], do: assert({200, true} = call(app, "save_tag", [%{"name" => name}]))
      assert {200, %{"items" => [%{"id" => first, "name" => "a"}, %{"id" => second}]}} = call(app, "list_tags", ["", "name", "ASC", 1])
      assert is_binary(first) and first != "" and first != second
      assert {200, true} = call(app, "save_tag", [%{"id" => first, "name" => "c"}])
      assert {200, true} = call(app, "delete_tag", [second])
      assert [%{"id" => ^first, "name" => "c"}] = Db.select("SELECT * FROM tags")
    end

    test "is for people who are signed in, with auth", %{project: project} do
      sql("CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)")
      make(project, "Note", auth: true)
      app = project |> Lyn.Http.App.new() |> AppTester.new()
      assert app |> AppTester.get("/notes") |> TestResponse.status() == 302
      for {name, args} <- [{"list_notes", []}, {"save_note", [%{"body" => "x"}]}, {"delete_note", [1]}], do: assert({401, _} = call(app, name, args))
      assert Db.select("SELECT * FROM notes") == []
    end

    if @node do
      test "works in the browser: new, search, sort, edit, delete and the next page", %{project: project, dir: dir} do
        sql("CREATE TABLE teas (id INTEGER PRIMARY KEY, name TEXT NOT NULL, hot BOOLEAN)")
        for n <- 1..17, do: Db.table("teas") |> Query.insert(%{"name" => "tea #{n}"})
        make(project, "Tea")
        url = dir |> DevApp.hot() |> DevApp.serve()

        rows = fn texts -> for [_header | rows] <- texts, do: Enum.map(rows, &(&1 |> String.replace(~r/ ?Edit ?Delete/, "") |> String.replace(~r/^\d+ ?/, ""))) end

        [first, second, found, sorted, saved, edited, deleted] =
          url
          |> drive("/teas", [
            "text tr",
            "click button 32",
            "text tr",
            "type input 0 tea 1",
            "text tr",
            "click th 1",
            "text tr",
            "click button 0",
            "type input 1 Oolong",
            "check input 2",
            "submit form 0",
            "type input 0 oo",
            "text tr",
            "click button 1",
            "type input 1 Sencha",
            "submit form 0",
            "type input 0 sen",
            "text tr",
            "click button 2",
            "text tr"
          ])
          |> rows.()

        assert length(first) == 15 and hd(first) == "tea 17"
        assert second == ["tea 2", "tea 1"]
        assert found == for(n <- [17, 16, 15, 14, 13, 12, 11, 10, 1], do: "tea #{n}")
        assert Enum.take(sorted, 3) == ["tea 1", "tea 10", "tea 11"]
        assert saved == ["Oolong1"]
        assert edited == ["Sencha1"]
        assert deleted == []
        assert Db.select_one("SELECT COUNT(*) AS n FROM teas")["n"] == 17
      end

      test "with a list that scrolls has only the rows in view", %{project: project, dir: dir} do
        sql("CREATE TABLE logs (id INTEGER PRIMARY KEY, line TEXT NOT NULL)")
        Db.exec_raw("WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 5005) INSERT INTO logs (line) SELECT 'line ' || i FROM n")
        assert %{"mode" => "virtual"} = make(project, "logs", virtual: true)
        url = dir |> DevApp.hot() |> DevApp.serve()
        rows = "text [role=\"row\"]"
        [top, down, all] = drive(url, "/logs", [rows, "scroll [role=\"table\"] 0 4200", rows, "text section"])
        assert length(top) == 22 and hd(top) =~ "line 5005"
        assert length(down) == 22 and hd(down) =~ "line 4910"
        assert hd(all) =~ "The first 1000 of 5005"
      end
    end
  end
end
