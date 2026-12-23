defmodule Lyn.ProjectConfigTest do
  @moduledoc "lyn.json: every key, wrong values, older names, and where a project's files are."
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Lyn.{Db, Production, Project, State}
  alias Lyn.Http.App
  alias Lyn.Project.RealPath
  alias Lyn.Test.DevApp

  setup do
    DevApp.reset()
    {:ok, dir: DevApp.folder(%{"ui/pages/index.lynx" => "def Index(), do: <p>Hi</p>\n"})}
  end

  # The project of a lyn.json, and what was said about it
  defp read(dir, json) do
    File.write!(Path.join(dir, "lyn.json"), if(is_binary(json), do: json, else: JSON.encode!(json)))
    State.clear_global(:project)
    me = self()
    said = capture_io(:stderr, fn -> send(me, {:project, Project.from_dir(dir)}) end)
    {receive(do: ({:project, project} -> project)), said}
  end

  defp why(dir, json), do: assert_raise(RuntimeError, fn -> read(dir, json) end).message

  test "with every key", %{dir: dir} do
    DevApp.write(dir, %{"boot.exs" => "", "src/x.lynx" => "", "web/pages/a.lynx" => "", "parts/b.lynx" => "", "static/a.css" => "", "db/m/.keep" => ""})

    {project, said} =
      read(dir, """
      {
        "name": " Tea \\u00e9 🍵 ", "sources": {"web": "Tea.Web", "src": "Tea"}, "pages": "web/pages", "components": "parts", "public": "static",
        "cache": "tmp/cache", "navigation": "mpa", "bootstrap": "boot.exs", "database": "db/tea.sqlite", "migrations": "db/m", "port": 9090,
        "server": {"host": "0.0.0.0"}, "middleware": "Tea.Mw", "admin": true, "unknown": {"kept": "quiet"}
      }
      """)

    assert said == ""
    at = &Path.join(dir, &1)
    assert %{name: "Tea é 🍵", sources: %{"web" => "Tea.Web", "src" => "Tea"}, first_source: "web", navigation: "mpa", port: 9090, server: %{"host" => "0.0.0.0"}, middleware: ["Tea.Mw"], admin: true, problems: []} = project

    assert {project.pages_dir, project.components_dir, project.public_dir, project.cache_dir, project.bootstrap, project.database, project.migrations_dir} ==
             {at.("web/pages"), at.("parts"), at.("static"), at.("tmp/cache"), at.("boot.exs"), at.("db/tea.sqlite"), at.("db/m")}

    assert Project.components_target(project) == {at.("parts"), "App.Ui"}
    assert Project.pages_target(project) == {at.("web/pages"), "Tea.Web.Pages"}
  end

  test "with none of them, as Windows editors save it, and without the file", %{dir: dir} do
    for json <- ["{}", "\uFEFF{\r\n}\r\n", ~s({"name": null, "port": null, "sources": null, "server": null})] do
      assert {project, ""} = read(dir, json)
      assert %{sources: %{"ui" => "App.Ui"}, navigation: "spa", port: nil, middleware: [], admin: nil, bootstrap: nil, database: nil, public_dir: nil} = project
      assert project.pages_dir == Path.join(dir, "ui/pages")
      assert project.cache_dir == Path.join(dir, ".lyn-cache")
    end

    assert {%{port: 80, name: "x"}, ""} = read(dir, "{\r\n  \"port\": \"80\",\r\n  \"name\": \"x\"\r\n}\r\n")

    File.rm!(Path.join(dir, "lyn.json"))
    DevApp.write(dir, %{"public/a.css" => "", "pages/index.lynx" => "def Index(), do: <p>Here</p>\n"})
    project = Project.from_dir(dir)
    assert {project.config_path, project.pages_dir, project.public_dir} == {nil, Path.join(dir, "pages"), Path.join(dir, "public")}
    assert %{errors: [], total: 2} = Project.boot(project)

    empty = DevApp.folder(%{})
    assert %{pages_dir: nil, public_dir: nil} = project = Project.from_dir(empty)
    assert %{errors: [], total: 0} = Project.boot(project)
  end

  test "a wrong value is named with its line, once, and the rest counts", %{dir: dir} do
    wrong = %{
      "name" => [7, "", " "],
      "pages" => [true, 7, "", "a\0b"],
      "components" => [false, []],
      "public" => [%{}],
      "cache" => [7],
      "navigation" => ["SPA", 1],
      "database" => [7, "", true],
      "migrations" => [["a"]],
      "port" => [0, 65_536, -1, 1.5, "many", "08", "80 ", true, 1.0e10],
      "server" => ["127.0.0.1", [], %{"host" => 7}, %{"host" => ""}]
    }

    for {key, values} <- wrong, value <- values do
      {project, said} = read(dir, "{\n\n  #{JSON.encode!(key)}: #{JSON.encode!(value)}\n}")
      assert [%{key: ^key, line: 3, message: message}] = project.problems, "#{key}: #{inspect(value)}"
      assert said == "#{dir}/lyn.json: #{message} (the default is used)\n"
      assert [%{line: 3, column: 1}] = Project.config_problems(project)
      # (not again for the same process)
      assert capture_io(:stderr, fn -> Project.from_dir(dir) end) == ""
      assert {project.name, project.port, project.server, project.navigation, project.database} == {nil, nil, %{}, "spa", nil}
    end

    assert {%{pages_dir: nil, problems: []}, ""} = read(dir, %{"pages" => false})
  end

  test "a key that looks like a misspelled one is named, others are left alone", %{dir: dir} do
    {%{problems: []}, said} = read(dir, %{"migration" => "db", "Database" => "x.sqlite", "$schema" => "x", "team" => 1, "description" => "a"})
    assert Enum.sort(String.split(said, "\n", trim: true)) == [
             ~s(#{dir}/lyn.json: "Database" does nothing: did you mean "database"?),
             ~s(#{dir}/lyn.json: "migration" does nothing: did you mean "migrations"?)
           ]

    # (it may be meant for something else when the right one is there too)
    assert {_, ""} = read(dir, %{"migration" => "db", "migrations" => "db"})
  end

  test "the port under its older name, and under both", %{dir: dir} do
    assert {%{port: 9001}, said} = read(dir, %{"server" => %{"port" => 9001}})
    assert said =~ ~s("server.port" is now "port"\n)
    assert {%{port: 9002}, said} = read(dir, %{"server" => %{"port" => 9001, "host" => "::1"}, "port" => 9002})
    assert said =~ ~s("server.port" is now "port", which is used\n)
  end

  test "what the app can't start with", %{dir: dir} do
    for {json, message} <- [
          {"", "is not valid JSON: it ends too early"},
          {"{\"a\": 1", "it ends too early"},
          {"{\n\"port\": 90,\n}", "is not valid JSON: line 3"},
          {"{\r\n\r\n  port: 1}", "is not valid JSON: line 3"},
          {"{} {}", "there is something after it"},
          {<<"{\"name\": \"", 255, "\"}">>, "is not valid JSON"},
          {"{\"port\": 1e999}", "is not valid JSON"},
          {"[]", "must hold a JSON object"},
          {"7", "must hold a JSON object"},
          {%{"sources" => "ui"}, "\"sources\" maps folders to namespaces"},
          {%{"sources" => %{}}, "\"sources\" maps folders"},
          {%{"sources" => []}, "\"sources\" maps folders"},
          {%{"sources" => %{"ui" => "not a name"}}, "\"sources\" maps folders"},
          {%{"sources" => %{"ui" => 7}}, "\"sources\" maps folders"},
          {%{"sources" => ["ui", 7]}, "\"sources\" maps folders"},
          {%{"sources" => ["gone"]}, "there is no folder gone"},
          {%{"sources" => %{"gone" => "App"}}, "there is no folder gone"},
          {%{"bootstrap" => 7}, "\"bootstrap\" is the path of an Elixir file"},
          {%{"bootstrap" => "gone.exs"}, "there is no file gone.exs"},
          {%{"bootstrap" => "ui"}, "there is no file ui"}
        ] do
      message_ = why(dir, json)
      assert message_ =~ Path.join(dir, "lyn.json") and message_ =~ message, "#{inspect(json)}: #{message_}"
    end
  end

  test "sources as a list get a namespace by their folder", %{dir: dir} do
    for folder <- ["src", "my-parts", "日本"], do: File.mkdir_p!(Path.join(dir, folder))
    assert {project, ""} = read(dir, %{"sources" => ["src", "my-parts", "日本"]})
    assert project.sources == %{"src" => "App.Src", "my-parts" => "App.MyParts", "日本" => "App.Ui"}
    assert project.first_source == "src"
  end

  test "folders of an older project keep the case that they have", %{dir: dir} do
    File.rename!(Path.join(dir, "ui/pages"), Path.join(dir, "ui/Pages"))
    assert {project, ""} = read(dir, %{"sources" => %{"ui" => "App.Ui"}})
    assert project.pages_dir == Path.join(dir, "ui/Pages")
  end

  test "clearing forgets what was compiled, and its folder; freezing makes it", %{dir: dir} do
    {project, _} = read(dir, "{}")
    assert %{compiled: 1, errors: []} = Project.boot(project)
    assert %{compiled: 0} = Project.boot(project)
    assert %{total: 1, errors: []} = Project.freeze(project)
    assert File.exists?(Path.join(project.cache_dir, "frozen"))
    assert Project.clear(project) == :ok
    refute File.exists?(project.cache_dir)
    assert Project.clear(project) == :ok
    assert %{compiled: 1} = Project.boot(project)
  end

  test "what `check` can't read is a problem of that file", %{dir: dir} do
    {project, _} = read(dir, "{}")
    DevApp.write(dir, %{"ui/bad.lynx" => <<"def A(), do: <p>", 255, "</p>\n">>, "ui/open.lynx" => "def B() do\r\n  <p>\r\nend\r\n"})
    assert %{files: 3, problems: problems} = Project.check(project, names: true)
    assert Enum.any?(problems, &(Path.basename(&1.file) == "open.lynx" and is_integer(&1.line)))
  end

  test "two requests after one change compile it in turns", %{dir: dir} do
    {project, _} = read(dir, "{}")
    slow = "Process.sleep(200)\n\ndef Slow(), do: <p>slow</p>\n"
    DevApp.write(dir, %{"ui/slow.lynx" => slow})
    results = 1..3 |> Enum.map(fn _ -> Task.async(fn -> Project.boot(project).errors end) end) |> Task.await_many(30_000)
    assert results == [[], [], []]
  end

  describe "links" do
    test "are followed to where they lead, and those in circles lead nowhere", %{dir: dir} do
      outside = DevApp.folder(%{"secret" => "x"})
      link = fn to, name -> File.ln_s!(to, Path.join(dir, name)) end
      link.(outside, "out")
      link.("ui", "in")
      link.("b", "a")
      link.("a", "b")
      assert RealPath.of(Path.join(dir, "in/pages/index.lynx")) == Path.join(dir, "ui/pages/index.lynx")
      assert RealPath.of(Path.join(dir, "a/x")) == nil
      project = Project.from_dir(dir)
      assert Project.inside?(project, Path.join(dir, "in/new.lynx"))
      for path <- ["out/secret", "a", "a/x", "../x", "in/../../x", "."], do: refute(Project.inside?(project, Path.join(dir, path)), path)
    end
  end

  describe "in production" do
    test "the headers and the console of lyn.json", %{dir: dir} do
      {project, _} = read(dir, %{"middleware" => [%{"use" => "security_headers"}, "security_headers"], "admin" => false})
      assert %App{middlewares: [_ | _]} = Production.app(project)

      for {admin, message} <- [{7, "\"admin\" is true or an object, not 7"}, {"yes", "not \"yes\""}] do
        {project, _} = read(dir, %{"admin" => admin})
        assert assert_raise(RuntimeError, fn -> Production.app(project) end).message =~ message
      end
    end

    test "a PORT that isn't one stops it, and says so", %{dir: dir} do
      DevApp.write(dir, %{"boot.exs" => "Lyn.Config.Env.set(\"APP_KEY\", String.duplicate(\"k1\", 20))\nLyn.Config.Env.set(\"PORT\", \"80a\")\n"})
      {project, _} = read(dir, %{"bootstrap" => "boot.exs"})
      assert_raise RuntimeError, "\"80a\" isn't a port", fn -> Production.start(project) end
      # The one that is given counts, and one that is taken is said to be
      {:ok, taken} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(taken)
      assert {:error, :eaddrinuse} = Production.start(project, port: port)
    end

    test "errors are logged without the values in them" do
      assert Production.describe(%KeyError{key: "id", term: %{"password" => "hunter2"}}) == "(KeyError) key \"id\" not found"
      assert Production.describe(%RuntimeError{message: "No paper"}) == "(RuntimeError) No paper"
      assert Production.describe({:thrown, "hunter2"}) == "(thrown)"
    end
  end

  test "the database of lyn.json is opened with the first query, unless the app has one", %{dir: dir} do
    DevApp.write(dir, %{"boot.exs" => "Lyn.Db.connect(\"sqlite::memory:\")\n"})
    {project, _} = read(dir, %{"database" => "data dir/é.sqlite"})
    Project.run_bootstrap(project)
    refute File.exists?(Path.join(dir, "data dir/é.sqlite"))
    Db.statement("CREATE TABLE t (a)")
    assert File.exists?(Path.join(dir, "data dir/é.sqlite"))

    Db.reset()
    {project, _} = read(dir, %{"database" => "other.sqlite", "bootstrap" => "boot.exs"})
    Project.run_bootstrap(project)
    Db.statement("CREATE TABLE t (a)")
    refute File.exists?(Path.join(dir, "other.sqlite"))
  end
end
