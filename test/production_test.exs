defmodule Lyn.ProductionTest do
  @moduledoc "`lynx build`, `lynx start`, and what lyn.json says about the server."
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Lyn.Cli.Application, as: Cli
  alias Lyn.{Build, Db, Production, Project, State}
  alias Lyn.Http.Server
  alias Lyn.Runtime.ServerRegistry
  alias Lyn.Test.OsProcess

  @key String.duplicate("k1", 20)

  setup do
    Db.reset()
    State.reset_all()
    base = Path.join(System.tmp_dir!(), "lyn_prod_#{System.unique_integer([:positive])}") |> Path.expand()
    File.mkdir_p!(base)

    on_exit(fn ->
      Db.reset()
      State.reset_all()
      File.rm_rf!(base)
    end)

    {:ok, base: base}
  end

  defp app(base, config \\ %{}, files \\ %{}) do
    root = Path.join(base, "app")
    capture_io(fn -> Cli.run(["new", root, "--minimal"]) end)
    boot = Map.get(files, "boot.exs", "")

    files = Map.merge(%{"boot.exs" => "Lyn.Config.Env.set(\"APP_KEY\", #{inspect(@key)})\n" <> boot}, Map.delete(files, "boot.exs"))
    for {name, text} <- files, do: write(root, name, text)
    json = Map.merge(%{"sources" => %{"ui" => "App.Ui"}, "bootstrap" => "boot.exs"}, config)
    write(root, "lyn.json", JSON.encode!(json))
    root
  end

  defp write(root, name, text) do
    path = Path.join(root, name)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
  end

  defp start(root) do
    with {:ok, server, notes} <- Production.start(Project.from_dir(root), port: 0) do
      on_exit(fn -> Server.stop(server) end)
      {"http://127.0.0.1:#{server.port}", notes}
    end
  end

  defp sign_in(url, email, password) do
    body = JSON.encode!(%{"email" => email, "password" => password})
    headers = [{~c"X-Lyn-Admin", ~c"1"}]
    {:ok, {{_, 200, _}, headers, _}} = :httpc.request(:post, {String.to_charlist(url), headers, ~c"application/json", body}, [autoredirect: false], [])
    {_, cookie} = List.keyfind(headers, ~c"set-cookie", 0)
    cookie |> to_string() |> String.split(";") |> hd()
  end

  describe "lyn.json" do
    @middleware """
    defmodule ProdMw do
      def call(request, next), do: next.(request) |> Lyn.Http.Response.with_header("X-Order", "two")
      def call(request, next, options), do: next.(request) |> Lyn.Http.Response.with_header("X-Order", options["say"])
      def unused, do: nil
    end
    """

    test "middleware by name, with options, in its order", %{base: base} do
      Code.compiler_options(ignore_module_conflict: true)
      middleware = [%{"use" => "ProdMw", "say" => "one"}, "ProdMw", %{"use" => "cors", "allowed_origins" => ["https://a.example"]}]
      {url, notes} = app(base, %{"middleware" => middleware}, %{"boot.exs" => @middleware}) |> start()
      assert {200, headers, _} = OsProcess.get(url <> "/", [{"Origin", "https://a.example"}])
      # (the first one is the outermost, so it has the last word)
      assert headers["x-order"] == "one"
      assert headers["access-control-allow-origin"] == "https://a.example"
      assert headers["x-frame-options"] == "SAMEORIGIN"
      assert {200, headers, _} = OsProcess.get(url <> "/", [{"Origin", "https://b.example"}])
      refute Map.has_key?(headers, "access-control-allow-origin")
      assert Enum.any?(notes, &(&1 =~ "Sessions are in memory"))
    end

    test "what can't work, or would leave something open, doesn't start", %{base: base} do
      for {middleware, message} <- [
            {["Nobody.Here"], ~r/no middleware Nobody.Here/},
            {["Enum"], ~r/has no call\/2/},
            {["rm -rf"], ~r/no middleware/},
            {["cors"], ~r/needs "allowed_origins"/},
            {[%{"use" => "cors", "allowed_origins" => ["*"], "allow_credentials" => true}], ~r/cannot combine/},
            {[%{"use" => "cors", "allowed_origins" => ["*"], "alow_credentials" => true}], ~r/has no option "alow_credentials"/},
            {[5], ~r/holds names/}
          ] do
        State.reset_all()
        root = app(base, %{"middleware" => middleware})
        assert_raise(if(message.source =~ "combine", do: ArgumentError, else: RuntimeError), message, fn -> start(root) end)
        File.rm_rf!(root)
      end
    end

    test "the admin console, which needs a lock", %{base: base} do
      root = app(base, %{"admin" => true})
      assert_raise RuntimeError, ~r/App.admin/, fn -> start(root) end
      File.rm_rf!(root)
      assert_raise RuntimeError, ~r/no option "abilty"/, fn -> base |> app(%{"admin" => %{"abilty" => "admin"}}) |> start() end

      File.rm_rf!(root)
      {url, _} = base |> app(%{"admin" => %{"ability" => "admin", "title" => "Tea"}}) |> start()
      # (nobody is signed in: the page asks, and tells nothing)
      assert {200, _, page} = OsProcess.get(url <> "/_lyn/admin")
      assert page =~ "<title>Sign In — Tea"
      assert {status, _, _} = OsProcess.get(url <> "/_lyn/admin/api/schema")
      assert status in [302, 401, 403]
      assert {404, _, _} = OsProcess.get(url <> "/_lyn/studio")
    end

    test "without a console in lyn.json there is none", %{base: base} do
      {url, _} = base |> app() |> start()
      assert {404, _, _} = OsProcess.get(url <> "/_lyn/admin")
    end
  end

  describe "start" do
    test "is production, whatever the .env says, and needs a secret", %{base: base} do
      root = app(base, %{}, %{"boot.exs" => "Lyn.Config.Env.load(Path.join(__DIR__, \".env\"), override: true)", ".env" => "APP_KEY=short\nAPP_ENV=local\n"})
      assert_raise RuntimeError, ~r/APP_KEY must be at least 32 bytes/, fn -> start(root) end
      State.reset_all()
      write(root, ".env", "APP_KEY=\n")
      assert_raise RuntimeError, ~r/APP_KEY is not configured/, fn -> start(root) end
      State.reset_all()
      write(root, ".env", "APP_KEY=#{@key}\nAPP_ENV=local\n")
      start(root)
      assert Lyn.Config.Env.is_production?()
    end

    test "reads the app once: a file that changes afterwards counts from the next start on", %{base: base} do
      root = app(base, %{}, %{"ui/pages/now.lynx" => "def Now() do\n  <p>first</p>\nend\n"})
      {url, _} = start(root)
      now = fn -> url |> Kernel.<>("/now") |> OsProcess.get() |> elem(2) end
      assert now.() =~ "first"
      write(root, "ui/pages/now.lynx", "def Now() do\n  <p>second</p>\nend\n")
      write(root, "ui/pages/more.lynx", "def More() do\n  <p>{nothing_here}</p>\nend\n")
      assert now.() =~ "first"
      assert {404, _, _} = OsProcess.get(url <> "/more")

      # (not even when they are gone)
      File.rename!(Path.join(root, "ui"), Path.join(root, "away"))
      assert now.() =~ "first"
      File.rename!(Path.join(root, "away"), Path.join(root, "ui"))
      File.rm!(Path.join(root, "ui/pages/more.lynx"))
      {url, _} = start(root)
      assert url |> Kernel.<>("/now") |> OsProcess.get() |> elem(2) =~ "second"
    end

    test "refuses a project with a broken file", %{base: base} do
      root = app(base, %{}, %{"ui/pages/oops.lynx" => "def Oops() do\n  <p>{nothing_here}</p>\nend\n"})
      capture_io(:stderr, fn -> assert_raise(RuntimeError, ~r/Not started, because of:\n.*oops.lynx/, fn -> start(root) end) end)
    end

    test "errors are logged, without the values in them", %{base: base} do
      root = app(base, %{}, %{"ui/pages/bad.lynx" => "def Bad() do\n  user = Map.new([{\"password\", \"hunter2\"}])\n  <p>{Map.fetch!(user, \"nope\")}</p>\nend\n"})
      {url, _} = start(root)
      logged = capture_io(:stderr, fn -> assert {500, _, body} = OsProcess.get(url <> "/bad"); refute body =~ "hunter2" end)
      assert logged =~ "[lyn] GET /bad: (KeyError) key \"nope\" not found"
      refute logged =~ "hunter2"
      assert Production.describe(%MatchError{term: "hunter2"}) == "(MatchError)"
    end

    test "an app's own logger stays", %{base: base} do
      base |> app(%{}, %{"boot.exs" => "Lyn.Runtime.ServerRegistry.configure(logger: fn _, _ -> :mine end)"}) |> start()
      assert ServerRegistry.report(%RuntimeError{}) == :mine
    end
  end

  describe "build" do
    test "stays out of folders that aren't its own", %{base: base} do
      proj = base |> app() |> Project.from_dir()
      for out <- [proj.root, base], do: assert_raise(RuntimeError, ~r/holds the project itself/, fn -> Build.make(proj, out) end)
      write(base, "mine/photo.jpg", "x")
      assert_raise RuntimeError, ~r/isn't empty/, fn -> Build.make(proj, Path.join(base, "mine")) end
      assert File.ls!(Path.join(base, "mine")) == ["photo.jpg"]
    end

    test "says which file is broken, and leaves nothing", %{base: base} do
      root = app(base, %{}, %{"ui/pages/oops.lynx" => "def Oops() do\n  <p>{nothing_here}</p>\nend\n"})
      out = Path.join(base, "dist")

      errors =
        capture_io(:stderr, fn -> capture_io(fn -> assert Cli.run(["build", root, "--out=#{out}"]) == 1 end) end)

      assert errors =~ "Nothing was built"
      assert errors =~ "ui/pages/oops.lynx:2: undefined variable"
      refute File.exists?(out)
    end

    @tag timeout: 300_000
    test "makes a folder that runs anywhere, without Elixir in the PATH", %{base: base} do
      root =
        app(base, %{"middleware" => ["ProdMw"], "admin" => true, "name" => "Rows & Co", "port" => 1}, %{
          "boot.exs" => "Code.require_file(Path.join(__DIR__, \"app/mw.ex\"))\nLyn.Db.connect(Lyn.Config.Env.get(\"DB_DSN\"))\n",
          "app/mw.ex" => "defmodule ProdMw do\n  def call(r, next), do: next.(r) |> Lyn.Http.Response.with_header(\"X-Mw\", \"yes\")\nend\n",
          "ui/pages/rows.lynx" => "def Rows() do\n  <p>{hd(Db.select(\"SELECT 40 + 2 AS n\"))[\"n\"]} in {Lyn.version()}</p>\nend\n",
          ".env" => "APP_KEY=#{@key}",
          ".git/config" => "x",
          "keys/server.pem" => "private",
          "database/app.sqlite" => "x",
          "database/app.sqlite-wal" => "x",
          "storage/a.txt" => "x",
          "tests/a_test.exs" => "x",
          "public/.well-known/security.txt" => "x",
          "public/logo.svg" => "<svg/>",
          "node_modules/a/index.js" => "x"
        })

      File.ln_s!("/etc/hosts", Path.join(root, "public/hosts"))
      # (the key comes from the server)
      write(root, "boot.exs", root |> Path.join("boot.exs") |> File.read!() |> String.split("\n") |> tl() |> Enum.join("\n"))
      out = Path.join(base, "dist")
      printed = capture_io(fn -> assert Cli.run(["build", root, "--out=#{out}"]) == 0 end)
      assert printed =~ "Left out: .env, database/app.sqlite, database/app.sqlite-wal, keys/server.pem, public/hosts"

      names = Path.wildcard(Path.join(out, "app/**"), match_dot: true) |> Enum.reject(&File.dir?/1) |> Enum.map(&Path.relative_to(&1, Path.join(out, "app"))) |> Enum.sort()

      assert names ==
               ~w(app/boot.exs app/mw.ex boot.exs lyn.json public/.well-known/security.txt public/logo.svg ui/components/counter.lynx
                  ui/pages/index.lynx ui/pages/layout.lynx ui/pages/rows.lynx)

      refute File.exists?(Path.join(out, "releases/COOKIE"))

      # Somewhere else, with nothing of this computer's Elixir
      moved = Path.join(base, "on the server")
      File.rename!(out, moved)
      port = OsProcess.free_port()

      env =
        Map.new(System.get_env(), fn {k, _} -> {k, nil} end)
        |> Map.merge(%{"PATH" => "/usr/bin:/bin", "PORT" => "#{port}", "DB_DSN" => "sqlite::memory:"})

      assert {:exit, 1, why} = OsProcess.start(Path.join(moved, "start"), [], env: env) |> OsProcess.output(:exit)
      assert why =~ "APP_KEY is not configured"

      env = Map.put(env, "APP_KEY", @key)
      assert {:exit, 1, why} = OsProcess.start(Path.join(moved, "start"), [], env: env) |> OsProcess.output(:exit)
      assert why =~ "App.admin/2 without guard, ability, authenticate, or LYN_ADMIN_PASSWORD* is refused in production"

      os = OsProcess.start(Path.join(moved, "start"), [], env: Map.put(env, "LYN_ADMIN_PASSWORD_HASH", Lyn.Auth.hash("open sesame")))
      assert OsProcess.output(os, "Listening on http://127.0.0.1:#{port}") =~ "Listening"
      assert {200, headers, body} = OsProcess.get("http://127.0.0.1:#{port}/rows")
      assert headers["x-mw"] == "yes"
      assert body =~ "42"
      assert {200, _, _} = OsProcess.get("http://127.0.0.1:#{port}/_lyn/lyn.js")
      # The console's pages and its documentation came along, and Studio stays out
      assert {200, _, login} = OsProcess.get("http://127.0.0.1:#{port}/_lyn/admin")
      assert login =~ "Rows &amp; Co Admin"
      cookie = sign_in("http://127.0.0.1:#{port}/_lyn/admin/api/login", "admin", "open sesame")
      assert {200, _, docs} = OsProcess.get("http://127.0.0.1:#{port}/_lyn/admin/api/docs", [{"X-Lyn-Admin", "1"}, {"Cookie", cookie}])
      assert %{"sections" => [_ | _]} = JSON.decode!(docs)
      for path <- ["", "/api/overview", "/graph.js"], do: assert({404, _, _} = OsProcess.get("http://127.0.0.1:#{port}/_lyn/studio#{path}"))
      # What was compiled at the build is what runs
      refute File.exists?(Path.join(moved, "app/.lyn-cache/compiled"))
      OsProcess.signal(os, "TERM")
      assert {:exit, 0, _} = OsProcess.output(os, :exit)

      # The next build replaces its own files, and no others
      write(moved, "app/database/live.sqlite", "data")
      write(moved, "app/ui/pages/old.lynx", "mine")
      capture_io(fn -> assert Cli.run(["build", root, "--out=#{moved}"]) == 0 end)
      assert File.read!(Path.join(moved, "app/database/live.sqlite")) == "data"
      assert File.exists?(Path.join(moved, "app/ui/pages/old.lynx"))
      assert {:ok, %{"files" => files}} = moved |> Path.join("lynx-build.json") |> File.read!() |> JSON.decode()
      refute "app/database/live.sqlite" in files
    end
  end
end
