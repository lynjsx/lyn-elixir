defmodule Lyn.ScaffoldTest do
  @moduledoc "What `lynx new` and the generators write: the standard layout of docs/project-structure.md, and apps that work."
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Lyn.{Db, Project}
  alias Lyn.Cli.Application, as: Cli
  alias Lyn.Cli.{AppScaffold, Scaffold}
  alias Lyn.Config.Env
  alias Lyn.Http.App
  alias Lyn.Test.DevApp
  alias Lyn.Testing.{AppTester, TestResponse}

  @node System.find_executable("node")
  @keys ~w(name sources pages components extension public cache navigation bootstrap database migrations port)

  setup do
    DevApp.reset()
    base = DevApp.folder()
    caller = System.get_env("LYN_CALLER_CWD")
    System.put_env("LYN_CALLER_CWD", base)
    on_exit(fn -> if caller, do: System.put_env("LYN_CALLER_CWD", caller), else: System.delete_env("LYN_CALLER_CWD") end)
    {:ok, base: base}
  end

  defp run(argv) do
    me = self()
    errors = capture_io(:stderr, fn -> send(me, {:out, capture_io(fn -> send(me, {:code, Cli.run(argv)}) end)}) end)
    assert_received {:code, code}
    assert_received {:out, out}
    {code, out, errors}
  end

  defp files(dir), do: Path.wildcard(Path.join(dir, "**"), match_dot: true) |> Enum.filter(&File.regular?/1) |> Enum.map(&Path.relative_to(&1, dir)) |> Enum.sort()

  defp drive(url, path, steps, cookies \\ "") do
    {out, 0} = System.cmd(@node, [Path.join(__DIR__, "js/drive_live.mjs"), url, path | steps], env: [{"COOKIES", cookies}])
    result = JSON.decode!(out)
    assert result["errors"] == []
    result
  end

  defp serve(dir), do: dir |> Project.from_dir() |> App.new() |> App.hot() |> DevApp.serve()

  describe "lynx new" do
    test "writes the standard layout with every preset", %{base: base} do
      expected = %{
        "default" => ~w(database/migrations/2026_01_01_000001_create_users_table.exs public/.gitkeep ui/components/counter.lynx
                        ui/pages/dashboard.lynx ui/pages/index.lynx ui/pages/layout.lynx ui/pages/login.lynx ui/pages/register.lynx),
        "minimal" => ~w(database/.gitkeep database/migrations/.gitkeep public/.gitkeep ui/components/counter.lynx ui/pages/index.lynx ui/pages/layout.lynx),
        "api" => ~w(database/migrations/2026_01_01_000001_create_items_table.exs public/.gitkeep ui/api/health.lynx ui/api/items.lynx
                    ui/components/.gitkeep ui/pages/.gitkeep),
        "saas" => ~w(database/migrations/2026_01_01_000001_create_users_table.exs
                     database/migrations/2026_01_01_000002_create_projects_table.exs public/.gitkeep ui/components/counter.lynx
                     ui/pages/dashboard.lynx ui/pages/index.lynx ui/pages/layout.lynx ui/pages/login.lynx ui/pages/projects.lynx
                     ui/pages/register.lynx ui/pages/settings.lynx)
      }

      for preset <- AppScaffold.presets() do
        name = "my-#{preset}_shop"
        dir = Path.join(base, name)
        assert {0, out, ""} = run(["new", name, "--preset=#{preset}"])
        assert files(dir) == Enum.sort(~w(.env .gitignore app/boot.exs lyn.json) ++ expected[preset])
        assert out =~ "(#{length(files(dir))} files)"

        text = File.read!(Path.join(dir, "lyn.json"))
        json = JSON.decode!(text)
        assert Enum.sort(Map.keys(json)) == Enum.sort(@keys)
        # In the order of the documentation
        assert Enum.map(Regex.scan(~r/^    "(\w+)"/m, text, capture: :all_but_first), &hd/1) == @keys
        title = "My #{String.capitalize(preset)} Shop"
        assert %{"name" => ^title, "sources" => %{"ui" => "App.Ui"}, "pages" => "ui/pages", "components" => "ui/components", "public" => "public"} = json
        assert %{"cache" => ".lyn-cache", "navigation" => "spa", "bootstrap" => "app/boot.exs", "database" => "database/app.sqlite"} = json
        assert %{"migrations" => "database/migrations", "port" => 8080} = json

        env = Env.parse(File.read!(Path.join(dir, ".env")))
        assert %{"APP_NAME" => ^title, "APP_ENV" => "local", "DB_DSN" => "sqlite:database/app.sqlite", "APP_KEY" => key} = Map.new(env)
        assert key =~ ~r/\A[0-9a-f]{64}\z/

        for ignored <- ~w(.env .lyn-cache/ database/*.sqlite), do: assert(ignored in String.split(File.read!(Path.join(dir, ".gitignore")), "\n"))
        project = Project.from_dir(dir)
        assert Project.check(project).problems == []
        assert project.name == title
      end

      keys = for preset <- AppScaffold.presets(), do: base |> Path.join("my-#{preset}_shop/.env") |> File.read!() |> then(&Regex.run(~r/APP_KEY=(.*)/, &1))
      assert length(Enum.uniq(keys)) == 4
    end

    test "names the app by its folder", %{base: base} do
      for {folder, name} <- [{"my-shop", "My Shop"}, {"a b", "A B"}, {"wörld_2", "Wörld 2"}, {"_-_", "Lyn App"}, {"deep/er/x", "X"}, {"quote\"'$x", "Quote X"}] do
        assert {0, _, _} = run(["new", folder, "--minimal"])
        assert Project.from_dir(Path.join(base, folder)).name == name
        Env.reset()
        Env.load(Path.join([base, folder, ".env"]))
        assert Env.raw("APP_NAME") == name
      end

      assert {0, _, _} = run(["new", "_ _", "--api"])
      assert Project.from_dir(Path.join(base, "_ _")).name == "Lyn API"
    end

    test "leaves what is in the folder alone", %{base: base} do
      DevApp.write(base, %{"full/notes.txt" => "mine", "file" => "mine", "repo/.gitignore" => "node_modules/\r\n.env\r\n", "repo/README.md" => "mine", "repo/.git/config" => ""})

      assert {1, "", errors} = run(["new", "full"])
      assert errors =~ "is not empty"
      assert files(Path.join(base, "full")) == ["notes.txt"]
      assert {1, "", errors} = run(["new", "file"])
      assert errors =~ "is a file, not a folder"
      assert {1, "", errors} = run(["new", "x", "--preset=huge"])
      assert errors =~ "Unknown preset 'huge'"
      refute File.exists?(Path.join(base, "x"))

      # `git init` ran first: its files stay, and the app's key is ignored
      assert {0, _, _} = run(["new", "repo", "--minimal"])
      assert File.read!(Path.join(base, "repo/README.md")) == "mine"
      ignored = File.read!(Path.join(base, "repo/.gitignore"))
      assert String.starts_with?(ignored, "node_modules/\r\n.env\r\n")
      assert ignored =~ "\n.lyn-cache/\n"
      assert length(Regex.scan(~r/^\.env\r?$/m, ignored)) == 1
      # Again, in the folder that is an app now
      assert {1, _, errors} = run(["new", "repo"])
      assert errors =~ "is not empty"
    end

    test "says so when it can't write there", %{base: base} do
      DevApp.write(base, %{"closed/.gitignore" => ""})
      File.chmod!(Path.join(base, "closed"), 0o555)
      assert {1, "", errors} = run(["new", "closed/app"])
      assert errors =~ "permission denied"
      refute errors =~ "stacktrace"
      File.chmod!(Path.join(base, "closed"), 0o755)
    end
  end

  if @node do
    test "the default app: counts, signs up, out and in", %{base: base} do
      run(["new", "my-shop"])
      url = serve(Path.join(base, "my-shop"))
      home = drive(url, "/", ["click button 1", "click button 1", "click button 0", "text strong", "text h1"])
      assert home["texts"] == [["1"], ["Welcome to My Shop"]]

      fresh = drive(url, "/register", ["type input 0 Ada", "type input 1 ada@example.com", "type input 2 long enough", "text h1", "submit form 0"])
      assert %{"texts" => [["Create an account"]], "loads" => ["/dashboard"]} = fresh
      board = drive(url, "/dashboard", ["text main", "click button 0"], fresh["cookies"])
      assert %{"texts" => [["Dashboard Hello, Ada (ada@example.com)! Sign out"]], "loads" => ["/"]} = board
      assert drive(url, "/dashboard", [], board["cookies"])["status"] == 302

      wrong = drive(url, "/login", ["type input 0 ada@example.com", "type input 1 wrong", "submit form 0", "text [role=\"alert\"]"])
      assert %{"texts" => [["Invalid email or password."]], "loads" => []} = wrong
      assert %{"loads" => ["/dashboard"]} = drive(url, "/login", ["type input 0 ada@example.com", "type input 1 long enough", "submit form 0"])
      # The console is named after the app, and its database is where lyn.json says
      assert {200, _, html} = Lyn.Test.OsProcess.get(url <> "/_lyn/admin")
      assert html =~ "My Shop Admin"
      assert File.regular?(Path.join(base, "my-shop/database/app.sqlite"))
    end

    test "the app with projects: each page is for members, and a project is kept", %{base: base} do
      run(["new", "my-saas", "--saas"])
      url = serve(Path.join(base, "my-saas"))
      assert drive(url, "/projects", [])["status"] == 302
      cookies = drive(url, "/register", ["type input 0 Ada", "type input 1 ada@example.com", "type input 2 long enough", "submit form 0"])["cookies"]

      steps = ["type input 0 x", "click button 0", "text [role=\"alert\"]", "type input 0 Sea wall", "click button 0", "text li", "text [role=\"alert\"]"]
      assert [[_wrong], ["Sea wall Delete"], []] = drive(url, "/projects", steps, cookies)["texts"]
      assert [["Signed in as ada@example.com."]] = drive(url, "/settings", ["text p"], cookies)["texts"]
      assert [%{"name" => "Sea wall", "user_id" => 1}] = Db.select("SELECT * FROM projects")
    end

    test "the smallest app: a page, and a database only when it is used", %{base: base} do
      run(["new", "tiny", "--minimal"])
      url = serve(Path.join(base, "tiny"))
      assert %{"texts" => [["1"], ["Tiny"]]} = drive(url, "/", ["click button 1", "text strong", "text nav"])
      refute File.exists?(Path.join(base, "tiny/database/app.sqlite"))
      assert Db.select("SELECT 1 AS n") == [%{"n" => 1}]
      assert File.regular?(Path.join(base, "tiny/database/app.sqlite"))
    end
  end

  test "the API: lists, adds and removes items", %{base: base} do
    run(["new", "my-api", "--api"])
    client = base |> Path.join("my-api") |> Project.from_dir() |> App.new() |> AppTester.new()
    json = fn response -> {TestResponse.status(response), TestResponse.json(response)} end

    assert {200, %{"ok" => true, "service" => "My Api"} = health} = client |> AppTester.get("/api/health") |> json.()
    assert map_size(health) == 2
    assert {200, %{"items" => []}} = client |> AppTester.get("/api/items") |> json.()
    assert {200, %{"ok" => true, "id" => id}} = client |> AppTester.post("/api/items", %{"title" => " Tea "}) |> json.()
    assert {422, _} = client |> AppTester.post("/api/items", %{"title" => "x"}) |> json.()
    assert {422, _} = client |> AppTester.post("/api/items", %{"title" => "Milk", "status" => "gone"}) |> json.()
    assert {200, %{"items" => [%{"title" => "Tea", "status" => "open"}]}} = client |> AppTester.get("/api/items") |> json.()
    assert {200, %{"ok" => true, "deleted" => 1}} = client |> AppTester.request("DELETE", "/api/items/#{id}") |> json.()
    assert {200, %{"ok" => false, "deleted" => 0}} = client |> AppTester.request("DELETE", "/api/items/#{id}") |> json.()
  end

  describe "the generators" do
    @custom ~s({"sources": {"src": "Shop.Ui"}, "pages": "src/screens", "components": "src/parts", "migrations": "db/changes", "database": "db/shop.sqlite"})

    test "write where lyn.json says", %{base: base} do
      DevApp.write(base, %{"shop/lyn.json" => @custom, "shop/src/screens/index.lynx" => "def Index(), do: <p>Hi</p>\n"})

      assert {0, "Created src/parts/cart/price_tag.lynx\n", _} = run(["make", "Cart/PriceTag", "shop"])
      assert {0, "Created src/parts/add_one.lynx\n", _} = run(["make", "AddOne", "shop", "--island"])
      assert {0, "Installed DataTable -> src/parts/data_table.lynx\n", _} = run(["ui:add", "DataTable", "shop"])
      assert {0, out, _} = run(["make:model", "Note", "shop", "--migration"])
      assert out =~ ~r/Created model app\/models\/note.ex\nCreated migration db\/changes\/\d{4}_\d\d_\d\d_\d{6}_create_notes_table.exs\n/
      assert {0, out, _} = run(["make:migration", "Add tags!", "shop"])
      assert out =~ ~r/db\/changes\/\S+_add_tags.exs/
      assert {0, out, _} = run(["migrate", "shop"])
      assert out =~ "Ran 2 migration(s)"
      assert {0, out, _} = run(["migrate:status", "shop"])
      assert out =~ "create_notes_table"
      assert File.regular?(Path.join(base, "shop/db/shop.sqlite"))
      assert {0, out, _} = run(["make:crud", "Note", "shop"])
      assert out =~ "Generated CRUD page src/screens/notes.lynx -> /notes (paginated)"
      assert {0, _, _} = run(["check", "shop"])

      project = Project.from_dir(Path.join(base, "shop"))
      Project.boot(project)
      names = Enum.map(Lyn.Runtime.ComponentRegistry.all(), & &1.fqn)
      for name <- ~w(Shop.Ui.Parts.Cart.PriceTag Shop.Ui.Parts.AddOne Shop.Ui.Parts.DataTable Shop.Ui.Screens.Notes), do: assert(name in names)

      assert {0, "Rolled back 2 migration(s)" <> _, _} = run(["migrate:rollback", "shop"])
      assert {0, out, _} = run(["migrate", "shop", "--dir=elsewhere"])
      assert out =~ "Nothing to migrate"
    end

    test "write nothing twice, and nothing with a name that isn't one", %{base: base} do
      run(["new", "shop", "--minimal"])

      for {argv, why} <- [
            {["make", "Counter"], ~r/already exists/},
            {["make", "counter"], ~r/PascalCase/},
            {["make", "../../Escape"], ~r/Folder names have letters/},
            {["make:model", "9x"], ~r/Invalid model name/},
            {["make:model", "a b;"], ~r/Invalid model name/},
            {["make:migration", "!!"], ~r/Invalid migration name/},
            {["ui:add", "Nope"], ~r/Nope/},
            {["migrate:rollback", "--steps=x"], ~r/--steps is a whole number, not "x"/},
            {["queue:work", "--sleep=soon"], ~r/--sleep is a whole number/},
            {["queue:retry", "7"], ~r/There is no failed job 7/},
            {["serve", "--port=eighty"], ~r/"eighty" isn't a port/},
            {["serve", "--port=70000"], ~r/"70000" isn't a port/},
            {["serve", "--replicas=-1"], ~r/--replicas is a whole number/}
          ] do
        [command | rest] = argv
        {names, flags} = Enum.split_with(rest, &(not String.starts_with?(&1, "--")))
        before = files(base)
        assert {1, _, errors} = run([command | names] ++ ["shop" | flags])
        assert errors =~ why
        assert Enum.reject(files(base) -- before, &(&1 =~ ~r"\.lyn-cache/|app\.sqlite")) == []
      end

      assert {0, _, _} = run(["make:model", "Note", "shop"])
      assert {1, _, errors} = run(["make:model", "Note", "shop"])
      assert errors =~ "already exists"
    end

    test "never write through a link", %{base: base} do
      run(["new", "shop", "--minimal"])
      File.ln_s!(Path.join(base, "outside.lynx"), Path.join(base, "shop/ui/components/card.lynx"))
      assert_raise ArgumentError, ~r/already exists|link/, fn -> Scaffold.component("Card", Path.join(base, "shop/ui/components")) end
      refute File.exists?(Path.join(base, "outside.lynx"))
    end
  end

  test "a command without its argument says what it needs" do
    for command <- ~w(new compile make:page make:component make:model make:migration make:crud ui:add ui:export ui:install queue:retry) do
      assert {1, "", "Usage: lynx " <> _ = errors} = run([command])
      assert errors =~ "lynx #{command} <"
    end

    assert {1, "", "Usage: lynx make:component <" <> _} = run(["make"])
    assert {1, _, errors} = run(["mak", "X"])
    assert errors =~ "Unknown command: mak"
  end

  describe "lyn.json" do
    test "that is wrong is named by check and cache, which fail", %{base: base} do
      DevApp.write(base, %{"shop/lyn.json" => ~s({\n  "port": "many",\n  "database": 7,\n  "own": true\n}), "shop/ui/pages/index.lynx" => "def Index(), do: <p>Hi</p>\n"})
      assert {1, out, errors} = run(["check", "shop"])
      assert out =~ ~r/lyn.json:2:1: "port" is a port number \(1-65535\)/
      assert out =~ ~r/lyn.json:3:1: "database" is the path of a SQLite file/
      refute out <> errors =~ "own"
      assert {1, out, _} = run(["cache", "shop"])
      assert out =~ "Cached 1/1"

      DevApp.write(base, %{"shop/lyn.json" => ~s({"port": 9000,)})
      for command <- ["check", "list", "cache", "migrate", "serve"], do: assert({1, "", "" <> _} = run([command, "shop"]))
      assert {1, _, errors} = run(["check", "shop"])
      assert errors =~ "lyn.json is not valid JSON"
      refute errors =~ "(elixir"
    end

    test "says what a file that doesn't compile lacks", %{base: base} do
      DevApp.write(base, %{"shop/lyn.json" => "{}", "shop/ui/pages/index.lynx" => "def Index() do\n  <p>\nend\n"})
      assert {1, _, errors} = run(["cache", "shop"])
      assert errors =~ ~r/index.lynx:\d+: /
    end
  end
end
