defmodule Lyn.SourceExtensionTest do
  # Source files end in .lynx or .lex: both are read, side by side, and lyn.json says which one the generators write
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Lyn.{Db, Project}
  alias Lyn.Cli.{AppScaffold, Scaffold, UiScaffold}
  alias Lyn.Cli.Application, as: Cli
  alias Lyn.Compiler.SourceFile
  alias Lyn.Dev.{Hmr, PortInfo}
  alias Lyn.Http.{App, Request}
  alias Lyn.Test.DevApp
  alias Lyn.Ui.{RemoteRegistry, UiKit}

  setup do
    DevApp.reset()
    on_exit(&DevApp.reset/0)
  end

  defp project(files, settings \\ "") do
    ns = "Ext#{System.unique_integer([:positive])}"
    files = Map.put(files, "lyn.json", ~s({"sources": {"ui": "NS.Ui"}#{settings}}))
    dir = DevApp.folder(Map.new(files, fn {path, text} -> {path, String.replace(text, "NS.", ns <> ".")} end))
    File.mkdir_p!(Path.join(dir, "ui"))
    capture_io(:stderr, fn -> send(self(), {:project, Project.from_dir(dir)}) end)
    receive do: ({:project, project} -> {dir, project})
  end

  defp problems(project), do: Enum.map_join(Project.check(project).problems, "\n", & &1.message)
  defp get(app, path), do: App.handle(app, Request.new(uri: path))
  defp base(files), do: files |> Enum.map(&Path.basename/1) |> Enum.sort()

  test "names" do
    for {path, name} <- [{"ui/pages/index.lynx", "index"}, {"ui/pages/index.lex", "index"}, {"/a.lynx/b.lex", "b"}, {"two.lynx.lex", "two.lynx"}, {"kärtchen.lex", "kärtchen"}] do
      assert SourceFile.source?(path), path
      assert SourceFile.name(path) == name
    end

    for path <- ["card.ex", "card.lynx.bak", "card.lex~", "card.lyn-ui.json", "card.LEX", "lex", ".lex", ".lynx", "ui/.lex", "cardlex", "", nil], do: refute(SourceFile.source?(path), inspect(path))
    assert SourceFile.without_extension("a.b/readme.md") == "a.b/readme.md"
  end

  test "a project of both; a renamed file keeps its address, its module and its functions" do
    card = fn name -> "def #{name}(text) do\n  n = state(0)\n  <b onClick={fn -> n = n + 1 end}>#{name}: {text} {n}</b>\nend\n" end

    {dir, project} =
      project(%{
        "ui/pages/layout.lex" => "def Layout(children) do\n  <main id=\"own\">{children}</main>\nend\n",
        "ui/pages/index.lynx" => "def Index() do\n  <New text=\"from lynx\" />\nend\n",
        "ui/pages/blog/post.lex" => "alias NS.Ui.Api.WordsLynx, as: Words\n\ndef Post(slug) do\n  <Old text={Words.loud(slug)} />\nend\n",
        "ui/pages/not_found.lex" => "def NotFound() do\n  <p>nothing here</p>\nend\n",
        "ui/api/words.lynx" => "def loud(text), do: String.upcase(text)\n",
        "ui/components/new.lex" => card.("New"),
        "ui/components/old.lynx" => card.("Old"),
        "ui/components/notes.lex.txt" => "not a source"
      })

    assert problems(project) == ""
    assert base(Project.source_files(project)) == ~w(index.lynx layout.lex new.lex not_found.lex old.lynx post.lex words.lynx)

    Project.boot(project)
    app = project |> App.new() |> App.hot()
    assert get(app, "/").body =~ ~s(<main id="own")
    assert get(app, "/").body =~ "from lynx"
    assert get(app, "/blog/post/hello").body =~ "HELLO"
    assert %{status: 404, body: body} = get(app, "/nothing")
    assert body =~ "nothing here"

    before = Hmr.fingerprint(Hmr.new(project))

    for name <- ["components/old", "api/words"] do
      File.rename!(Path.join(dir, "ui/#{name}.lynx"), Path.join(dir, "ui/#{name}.lex"))
    end

    assert Hmr.fingerprint(Hmr.new(project)) != before
    # (the app that is running, and one that starts now)
    assert get(app, "/blog/post/again").body =~ "AGAIN"
    assert Project.broken_files(project) == []
    assert Project.compile_project(project).errors == []
    assert get(app, "/blog/post/more").body =~ "MORE"
    assert %{errors: [], total: 7} = Project.freeze(project)

    refute Enum.any?(Project.units(project), &String.ends_with?(&1.file, "old.lynx"))
  end

  test "one name in two files is an error that names both" do
    page = fn name -> "def #{name}() do\n  <p>x</p>\nend\n" end

    {_, same} = project(%{"ui/pages/about.lynx" => page.("About"), "ui/pages/about.lex" => page.("About")})
    assert problems(same) =~ "about.lynx and about.lex have the same name"
    assert problems(same) =~ "about.lex and about.lynx have the same name"

    # Other components in them: still one module
    {_, module} = project(%{"ui/components/card.lynx" => page.("Card"), "ui/components/card.lex" => page.("Other")})
    assert problems(module) =~ "card.lynx and card.lex have the same name"

    {_, component} = project(%{"ui/components/card.lynx" => page.("Card"), "ui/components/other.lex" => page.("Card")})
    assert problems(component) =~ "<Card> is also defined in other.lex"
    assert problems(component) =~ "<Card> is also defined in card.lynx"
  end

  test "two layouts, or two pages for what isn't found, in one folder are an error that names both, also from modules of their own" do
    in_module = fn module, name -> "defmodule #{module} do\n  def #{name}(children \\\\ nil) do\n    <main>{children}</main>\n  end\nend\n" end

    for {name, what} <- [{"Layout", "layouts"}, {"NotFound", "pages for what isn't found"}] do
      {_, project} =
        project(%{
          "ui/pages/one.lynx" => in_module.("NS.First.One", name),
          "ui/pages/two.lex" => in_module.("NS.Second.Two", name),
          "ui/pages/sub/one.lex" => in_module.("NS.Third.One", "Layout"),
          "ui/pages/index.lynx" => "def Index() do\n  <p>x</p>\nend\n"
        })

      assert [%{message: message, file: file}] = Project.check(project).problems
      assert message =~ "has two #{what}"
      assert message =~ "one.lynx and two.lex"
      assert file =~ "two.lex"
      assert [%{message: ^message}] = Project.compile_project(project).errors
    end
  end

  test "the setting" do
    for {setting, extension} <- [{"", "lynx"}, {~s(, "extension": "lynx"), "lynx"}, {~s(, "extension": "lex"), "lex"}, {~s(, "extension": null), "lynx"}] do
      {_, project} = project(%{}, setting)
      assert project.extension == extension
      assert PortInfo.framework(project)["fileExt"] == "." <> extension
      assert project.problems == []
    end

    assert PortInfo.framework()["fileExt"] == ".lynx"

    for wrong <- [~s("ex"), ~s(".lex"), ~s("LEX"), "7", ~s(["lynx"]), ~s(""), ~s("../lynx")] do
      {_, project} = project(%{}, ~s(, "extension": #{wrong}))
      assert project.extension == "lynx"
      assert [%{key: "extension", message: ~s("extension" is "lynx" or "lex")}] = project.problems
    end
  end

  test "generators write the project's extension, and never a second file beside the first" do
    {dir, project} = project(%{}, ~s(, "extension": "lex"))
    {folder, _} = Project.components_target(project)
    at = &Path.join([dir, "ui", &1])

    assert Scaffold.component("Badge", folder, island: true, extension: "lex") == at.("components/badge.lex")
    assert_raise ArgumentError, ~r/badge\.lex already exists/, fn -> Scaffold.component("Badge", folder, extension: "lynx") end

    assert UiKit.add("DataTable", folder, project: project) == at.("components/data_table.lex")
    assert UiKit.installed?("DataTable", folder)
    assert_raise ArgumentError, ~r/data_table\.lex already exists/, fn -> UiKit.add("DataTable", folder) end
    assert UiKit.add("DataTable", folder, overwrite: true) == at.("components/data_table.lex")
    for name <- ["Pagination", "VirtualList"], do: UiKit.add(name, folder, project: project)

    bundle = UiKit.export(at.("components/badge.lex"), nil, %{}, project: project)
    File.rm!(at.("components/badge.lex"))
    assert UiKit.install(bundle, folder, project: project) == at.("components/badge.lex")

    # A link that leads nowhere is a file that is there, too
    File.ln_s!(at.("elsewhere"), at.("components/crud_panel.lynx"))
    assert_raise ArgumentError, ~r/crud_panel\.lynx is a symbolic link/, fn -> UiKit.add("CrudPanel", folder, project: project, overwrite: true) end
    File.rm!(at.("components/crud_panel.lynx"))

    Db.connect("sqlite::memory:")
    assert %{"path" => path} = UiScaffold.generate_crud("Gadget", project, fields: "name:string")
    assert path == at.("pages/gadgets.lex")
    assert_raise ArgumentError, ~r/already exists/, fn -> UiScaffold.generate_crud("Gadget", %{project | extension: "lynx"}, fields: "name:string") end
    assert %{"path" => ^path} = UiScaffold.generate_crud("Gadget", %{project | extension: "lynx"}, fields: "name:string", force: true)
    assert problems(Project.from_dir(dir)) == ""
    assert Path.wildcard(Path.join(dir, "ui/**/*.lynx")) == []
  end

  test "new apps of every preset" do
    for preset <- AppScaffold.presets() do
      dir = Path.join(DevApp.folder(), "app")
      files = AppScaffold.create_app(dir, preset, "lex")
      assert Enum.filter(files, &String.ends_with?(&1, ".lynx")) == []
      assert Enum.any?(files, &String.ends_with?(&1, ".lex"))
      assert Enum.all?(files, &File.regular?(Path.join(dir, &1)))
      assert JSON.decode!(File.read!(Path.join(dir, "lyn.json")))["extension"] == "lex"
      project = Project.from_dir(dir)
      Project.run_bootstrap(project)
      assert problems(project) == "", preset
      DevApp.reset()
    end
  end

  test "the command line" do
    dir = DevApp.folder()
    run = fn argv -> capture_io(fn -> capture_io(:stderr, fn -> send(self(), {:code, Cli.run(argv)}) end) |> IO.puts() end) end
    app = Path.join(dir, "app")

    run.(["new", Path.join(dir, "usual"), "--minimal"])
    assert_received {:code, 0}
    assert File.read!(Path.join(dir, "usual/lyn.json")) =~ ~s("extension": "lynx")
    assert File.regular?(Path.join(dir, "usual/ui/pages/index.lynx"))

    for wrong <- ["ex", ".lex", "../x", "1"] do
      assert run.(["new", app, "--minimal", "--ext=#{wrong}"]) =~ "Unknown extension '#{wrong}': Lyn's source files end in .lynx or .lex"
      assert_received {:code, 1}
      refute File.exists?(app)
    end

    # (also as two words)
    run.(["new", app, "--minimal", "--ext", "lex"])
    assert_received {:code, 0}
    assert run.(["make", "Shop/PriceTag", app]) =~ "ui/components/shop/price_tag.lex"
    assert run.(["ui:add", "Pagination", app]) =~ "ui/components/pagination.lex"
    assert run.(["check", app]) =~ ~r/OK: \d+ source file\(s\) checked/
    assert_received {:code, 0}

    # A file on its own
    page = Path.join(dir, "hello.lex")
    File.write!(page, "def Hello() do\n  <p>hello from a file</p>\nend\n")
    assert run.(["check", page]) =~ "OK: 1 source file(s)"
    assert run.(["compile", page]) =~ "Hello"
    run.(["build", page, "--out=#{Path.join(dir, "out")}"])
    assert File.read!(Path.join(dir, "out/index.html")) =~ "hello from a file"
    assert get(App.new(Project.from_file(page)), "/").body =~ "hello from a file"
  end

  test "a component of a repository gets the project's extension, whichever it has there" do
    sha = String.duplicate("a", 40)
    source = "def Chip(text) do\n  <b>{text}</b>\nend\n"

    for {extension, there} <- [{"lex", "chip.lynx"}, {"lynx", "chip.lex"}] do
      RemoteRegistry.reset()
      RemoteRegistry.set_fetcher(fn url -> {:ok, if(url =~ "/commits/", do: JSON.encode!(%{"sha" => sha}), else: source)} end)
      {_, project} = project(%{}, ~s(, "extension": "#{extension}"))
      {folder, _} = Project.components_target(project)
      done = RemoteRegistry.install_pinned("components/#{there}", folder, project: project)
      assert Path.basename(done["path"]) == "chip.#{extension}"
      assert File.read!(done["path"]) == source
      assert Map.keys(JSON.decode!(File.read!(RemoteRegistry.lock_path(project)))["components"]) == ["ui/components/chip.#{extension}"]
    end
  after
    RemoteRegistry.reset()
  end
end
