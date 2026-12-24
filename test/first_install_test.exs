defmodule Lyn.FirstInstallTest do
  @moduledoc "The first minutes with Lyn: what the commands print can be typed as it is, every starter is usable, and a mistake is one line."
  use ExUnit.Case, async: false

  import Bitwise
  import ExUnit.CaptureIO

  alias Lyn.{Auth, Db, Project}
  alias Lyn.Cli.{AppScaffold, Commands, UiScaffold}
  alias Lyn.Cli.Application, as: Cli
  alias Lyn.Db.Query
  alias Lyn.Http.App
  alias Lyn.Test.{DevApp, OsProcess}
  alias Lyn.Testing.{AppTester, TestResponse}

  @node System.find_executable("node")
  @root File.cwd!()
  @launcher Path.join(@root, "bin/lynx")
  @clean for name <- ~w(LYN_CALLER_CWD LYN_LAUNCHER LYN_PACKAGE_ROOT LYN_ENV APP_ENV APP_KEY APP_NAME DB_DSN), do: {name, nil}

  setup do
    DevApp.reset()
    base = DevApp.folder()
    before = System.get_env("LYN_CALLER_CWD")
    System.put_env("LYN_CALLER_CWD", base)
    on_exit(fn -> if before, do: System.put_env("LYN_CALLER_CWD", before), else: System.delete_env("LYN_CALLER_CWD") end)
    {:ok, base: base}
  end

  # A command, as in a process of its own: what it set up is forgotten
  defp run(argv) do
    me = self()
    errors = capture_io(:stderr, fn -> send(me, {:out, capture_io(fn -> send(me, {:code, Cli.run(argv)}) end)}) end)
    DevApp.reset()
    assert_received {:code, code}
    assert_received {:out, out}
    {code, out, errors}
  end

  defp done(argv) do
    {code, out, errors} = run(argv)
    assert code == 0, "#{Enum.join(argv, " ")}: #{out}#{errors}"
    out
  end

  # One line that says why, and nothing else
  defp refused(argv, why) do
    {code, out, errors} = run(argv)
    assert {code, out} == {1, ""}, "#{Enum.join(argv, " ")}: #{out}#{errors}"
    assert errors =~ why
    assert errors |> String.trim() |> String.split("\n") |> length() == 1
  end

  defp files(dir) do
    for path <- Path.wildcard(Path.join(dir, "**"), match_dot: true), File.regular?(path), name = Path.relative_to(path, dir), not (name =~ ~r"\.lyn-cache/|app\.sqlite"), do: name
  end

  defp made(base, name, options \\ []) do
    done(["new", name | options])
    Path.join(base, name)
  end

  # The app as `lynx serve` has it
  defp open(dir) do
    DevApp.reset()
    {dir |> DevApp.hot() |> AppTester.new(), make_ref()}
  end

  # A visitor: a client, and the name of the cookies that it keeps
  defp visitor({client, _}), do: {client, make_ref()}

  defp ask({client, name}, method, path, body, headers) do
    # (tries are counted by address. Studio is for visitors on this computer)
    client = if client.ip == "127.0.0.1" and not (path =~ "/_lyn/studio"), do: AppTester.with_ip(client, "10.1.1.#{System.unique_integer([:positive]) |> rem(250)}"), else: client
    jar = Process.get(name, %{})
    response = Enum.reduce(jar, client, fn {k, v}, client -> AppTester.with_cookie(client, k, v) end) |> AppTester.request(method, path, body, headers)

    jar =
      for line <- TestResponse.cookies(response), reduce: jar do
        jar ->
          [name, value] = line |> String.split("; ") |> hd() |> String.split("=", parts: 2)
          if line =~ "Max-Age=0", do: Map.delete(jar, name), else: Map.put(jar, name, value)
      end

    Process.put(name, jar)
    response
  end

  defp page(visitor, path) do
    response = ask(visitor, "GET", path, "", %{})
    {TestResponse.status(response), TestResponse.header(response, "Location"), TestResponse.body(response)}
  end

  defp rpc(visitor, name, args) do
    headers = %{"content-type" => "application/json", "accept" => "application/json", "x-lyn-rpc" => "1"}
    response = ask(visitor, "POST", "/_lyn/rpc", JSON.encode!(%{"fn" => "App.Ui.Pages." <> name, "args" => args}), headers)
    answer = TestResponse.json(response)
    {TestResponse.status(response), if(answer["ok"], do: answer["result"], else: answer["error"])}
  end

  defp studio(visitor, action, body) do
    headers = %{"x-lyn-studio" => "1", "sec-fetch-site" => "same-origin", "content-type" => "application/json"}
    response = ask(visitor, "POST", "/_lyn/studio/api/" <> action, JSON.encode!(body), headers)
    assert TestResponse.status(response) == 200, TestResponse.body(response)
  end

  defp signed_up(client, name) do
    fresh = visitor(client)
    assert {200, "/dashboard"} = rpc(fresh, "register_user", [name, " #{name}@Example.com ", "password-#{name}"])
    fresh
  end

  defp sh(dir, line, path \\ System.get_env("PATH")), do: System.cmd("/bin/sh", ["-ec", line], cd: dir, stderr_to_stdout: true, env: [{"PATH", path} | @clean])

  # The lines to copy: two spaces in front
  defp steps(printed), do: Regex.scan(~r/^  (\S.*)$/m, printed |> String.split("Next:") |> List.last(), capture: :all_but_first) |> List.flatten()

  # Links to bin/lynx, in a folder with a space in its name
  defp links(base) do
    bin = Path.join(base, "a bin")
    File.mkdir_p!(bin)
    File.ln_s!(@launcher, Path.join(bin, "one"))
    # (from its own folder)
    File.ln_s!("one", Path.join(bin, "lynx"))
    bin
  end

  describe "what is printed" do
    test "by new runs in a shell as it is, by a link and by the whole path", %{base: base} do
      bin = links(base)
      home = Path.join(base, "home")
      File.mkdir_p!(home)
      plain = System.get_env("PATH")

      for {path, line, plain?} <- [{bin <> ":" <> plain, "lynx new 'my shop'", true}, {plain, "'#{bin}/lynx' new it --saas", false}] do
        assert {out, 0} = sh(home, line, path)
        assert [cd, serve] = steps(out)
        assert cd in ["cd 'my shop'", "cd it"]
        assert out =~ "App:    http://127.0.0.1:8080/\nStudio: http://127.0.0.1:8080/_lyn/studio\n"
        if plain?, do: assert(serve == "lynx serve"), else: assert(serve == Commands.quoted(@launcher) <> " serve")

        port = OsProcess.free_port()
        os = OsProcess.start("/bin/sh", ["-c", "cd #{Commands.quoted(home)} && #{cd} && exec #{serve} --port=#{port}"], env: [{"PATH", path} | @clean])
        assert OsProcess.output(os, "/_lyn/admin") =~ "http://127.0.0.1:#{port}"
        assert {200, _, html} = OsProcess.get("http://127.0.0.1:#{port}/")
        assert html =~ "Welcome to"
        assert {200, _, _} = OsProcess.get("http://127.0.0.1:#{port}/register")
        OsProcess.signal(os, "TERM")
        assert {:exit, _, _} = OsProcess.output(os, :exit)
      end

      assert Enum.sort(File.ls!(home)) == ["it", "my shop"]
      # From a folder of the app, and without one
      assert {"Created ui/pages/about.lynx\n", 0} = sh(Path.join(home, "it/ui/pages"), "'#{bin}/lynx' make:page about")
      assert {out, 1} = sh(base, "'#{bin}/lynx' migrate")
      assert out =~ "There is no lyn.json in #{base} or above: "
    end

    test "is the plain name only when that is this program", %{base: base} do
      DevApp.write(base, %{"mine/lynx" => "", "browser/lynx" => "", "none/x" => ""})
      [mine, browser, none] = for name <- ~w(mine browser none), do: Path.join(base, name)
      here = Path.join(mine, "lynx")
      assert Commands.program(here, "#{none}:#{mine}:#{browser}") == "lynx"
      # (a text browser has the name too)
      assert Commands.program(here, "#{browser}:#{mine}") == Commands.quoted(here)
      assert Commands.program(here, none) == "'#{here}'"
      assert Commands.program() =~ "bin/lynx"

      for {word, quoted} <- [{"a/b-c.d", "a/b-c.d"}, {"my shop", "'my shop'"}, {"it's", "'it'\\''s'"}, {"-x", "'-x'"}, {"$HOME", "'$HOME'"}, {"", "''"}, {"a\nb", "'a\nb'"}] do
        assert Commands.quoted(word) == quoted
        assert sh(base, "printf %s " <> quoted) == {word, 0}
      end
    end

    test "by bin/lynx when Elixir or a C compiler is missing: one sentence", %{base: base} do
      tools = Path.join(base, "tools")
      File.mkdir_p!(tools)
      for name <- ~w(bash dirname readlink cat env), found = System.find_executable(name), do: File.ln_s!(found, Path.join(tools, name))
      assert {out, 1} = sh(base, "bash '#{@launcher}' version", tools)
      assert out =~ ~r/\Alynx needs Elixir 1.18 or newer.*https:\/\/elixir-lang.org\/install.html.*\n\z/

      # An older one, and none that is compiled yet
      DevApp.write(base, %{"copy/bin/lynx" => File.read!(@launcher), "tools/elixir" => ~s(#!/bin/sh\n[ "$1" = --short-version ] && echo 1.17.3 && exit 0\nexit ${OLD:-3}\n)})
      File.chmod!(Path.join(tools, "elixir"), 0o755)
      assert {out, 1} = sh(base, "bash copy/bin/lynx version", tools)
      assert out =~ ~r/\Alynx needs Elixir 1.18 or newer.*this is 1.17.3.*\n\z/
      assert {out, 1} = sh(base, "OLD=0 bash copy/bin/lynx version", tools)
      assert out =~ ~r/\Alynx needs a C compiler and SQLite's headers: sudo apt install build-essential libsqlite3-dev .*\n\z/
      assert files(Path.join(base, "copy")) == ["bin/lynx"]
      assert Lyn.Db.SqlitePort.missing() =~ "sudo apt install build-essential libsqlite3-dev"
      assert Lyn.Db.SqlitePort.available?()
    end
  end

  describe "the starters" do
    test "have the pages they are named for, a key only their owner reads, and a complete .gitignore", %{base: base} do
      for preset <- AppScaffold.presets() do
        dir = made(base, "my-#{preset}", ["--#{preset}"] -- ["--default"])
        assert (File.stat!(Path.join(dir, ".env")).mode &&& 0o777) == 0o600
        ignored = dir |> Path.join(".gitignore") |> File.read!() |> String.split("\n")
        for line <- ~w(.env .lyn-cache/ /storage/ /dist/ /build/ database/*.sqlite database/*.sqlite-*), do: assert(line in ignored)
        client = open(dir)
        assert {200, _, body} = page(client, if(preset == "api", do: "/api/health", else: "/"))
        assert body =~ "My #{String.capitalize(preset)}"
        accounts? = preset in ["default", "saas"]
        for path <- ["/login", "/register"], do: assert({if(accounts?, do: 200, else: 404), path} == {elem(page(client, path), 0), path})

        for path <- ["/dashboard", "/projects", "/settings"] do
          there? = if path == "/dashboard", do: accounts?, else: preset == "saas"
          assert {status, to, _} = page(client, path)
          assert {status, to} == if(there?, do: {302, "/login"}, else: {404, nil}), "#{preset} #{path}"
        end
      end
    end

    test "sign up, in and out, and refuse the rest", %{base: base} do
      client = open(made(base, "shop"))

      for {name, email, password} <- [{"", "a@b.co", "password1"}, {String.duplicate("n", 81), "a@b.co", "password1"}, {"Ann", "ann", "password1"}, {"Ann", "a@b.co", "short"}, {"Ann", "a@b.co", String.duplicate("p", 1001)}] do
        assert {422, _} = rpc(client, "register_user", [name, email, password])
      end

      assert Db.table("users") |> Query.count() == 0
      ann = signed_up(client, "ann")
      assert %{"email" => "ann@example.com", "role" => "member", "password" => hash} = Db.table("users") |> Query.first()
      assert hash != "password-ann" and Auth.verify("password-ann", hash)
      assert {200, _, html} = page(ann, "/dashboard")
      assert html =~ "ann@example.com"
      # Who is signed in has no need of these
      for path <- ["/login", "/register"], do: assert({302, "/dashboard", _} = page(ann, path))

      other = visitor(client)
      assert {422, "This email address can't be used" <> _} = rpc(other, "register_user", ["Eve", "ANN@example.com", "password1"])
      assert {401, wrong} = rpc(other, "sign_in", ["ann@example.com", "wrong"])
      # An address that isn't known looks the same
      assert {401, ^wrong} = rpc(other, "sign_in", ["nobody@example.com", "wrong"])
      assert {302, "/login", _} = page(other, "/dashboard")
      assert {200, "/dashboard"} = rpc(other, "sign_in", [" Ann@example.com", "password-ann"])
      assert {200, _, _} = page(other, "/dashboard")
      assert {200, "/"} = rpc(other, "sign_out", [])
      assert {302, "/login", _} = page(other, "/dashboard")
      assert {401, _} = rpc(other, "sign_out", [])

      # Ten tries a minute
      {client, name} = other
      same = {AppTester.with_ip(client, "10.9.9.9"), name}
      assert for(_ <- 1..12, do: same |> rpc("sign_in", ["ann@example.com", "wrong"]) |> elem(0)) == List.duplicate(401, 10) ++ [429, 429]
      assert {429, _} = rpc(same, "sign_in", ["ann@example.com", "password-ann"])
    end

    test "--saas: everybody has only their own projects", %{base: base} do
      client = open(made(base, "shop", ["--saas"]))
      [ann, bob] = for name <- ["ann", "bob"], do: signed_up(client, name)
      assert {200, [%{"id" => id, "name" => "Plan of Ann"}]} = rpc(ann, "add_project", [" Plan of Ann "])
      assert {422, _} = rpc(ann, "add_project", [" "])
      for {name, args} <- [{"add_project", ["Mine"]}, {"delete_project", [id]}], do: assert({401, _} = rpc(visitor(client), name, args))

      assert {404, _} = rpc(bob, "delete_project", [id])
      assert {200, _, html} = page(bob, "/projects")
      refute html =~ "Plan of"
      # (only the page itself asks for it, so the browser has no way to)
      for who <- [visitor(client), bob], do: refute(inspect(rpc(who, "my_projects", [])) =~ "Plan of")
      assert {200, [%{"name" => "Bobs"}]} = rpc(bob, "add_project", ["Bobs"])
      assert {200, _, html} = page(ann, "/projects")
      assert html =~ "Plan of Ann"
      refute html =~ "Bobs"
      assert {200, []} = rpc(ann, "delete_project", [id])
      assert [%{"name" => "Bobs", "user_id" => 2}] = Db.table("projects") |> Query.get()
    end

    test "--saas: name and password", %{base: base} do
      client = open(made(base, "shop", ["--saas"]))
      [ann, _bob] = for name <- ["ann", "bob"], do: signed_up(client, name)
      for {name, args} <- [{"save_name", ["x y"]}, {"change_password", ["a", "b"]}], do: assert({401, _} = rpc(visitor(client), name, args))
      assert {422, _} = rpc(ann, "save_name", [" "])
      assert {200, "Annie"} = rpc(ann, "save_name", [" Annie "])
      assert Db.table("users") |> Query.pluck("name") == ["Annie", "bob"]
      assert {200, _, html} = page(ann, "/settings")
      assert html =~ "Annie"
      assert {422, "The current password is wrong."} = rpc(ann, "change_password", ["wrong", "password-2"])
      assert {422, _} = rpc(ann, "change_password", ["password-ann", "short"])
      assert {200, true} = rpc(ann, "change_password", ["password-ann", "password-2"])
      fresh = visitor(client)
      assert {401, _} = rpc(fresh, "sign_in", ["ann@example.com", "password-ann"])
      assert {200, _} = rpc(fresh, "sign_in", ["ann@example.com", "password-2"])
      assert {200, _} = rpc(visitor(client), "sign_in", ["bob@example.com", "password-bob"])
    end

    test "have the name of lyn.json where .env is left out, as in a built app", %{base: base} do
      dir = made(base, "my-shop", ["--minimal"])
      File.rm!(Path.join(dir, ".env"))
      assert {200, _, html} = page(open(dir), "/")
      assert html =~ "<title>My Shop</title>"
      assert html =~ "Welcome to My Shop"
    end
  end

  describe "make:crud" do
    test "says who may open the page, and the way in works", %{base: base} do
      dir = made(base, "shop")
      refused(["make:crud", "User", "shop"], "The table 'users' isn't there yet, and a migration that makes it is: run `lynx migrate` first")
      done(["migrate", "shop"])
      product = done(["make:crud", "Product", "shop", "--fields=name:string,price:float"])
      assert product =~ "People who are signed in can open it: make an account at http://127.0.0.1:8080/register, or sign in at http://127.0.0.1:8080/login."
      assert [migrate, serve] = steps(product)
      assert migrate =~ "bin/lynx migrate shop" and serve =~ "bin/lynx serve shop"
      users = done(["make:crud", "User", "shop"])
      assert [_serve] = steps(users)
      assert users =~ "Admins can open it"
      assert done(["make:crud", "Note", "shop", "--fields=body:text", "--public"]) =~ "Everybody can open it. Careful"
      done(["migrate", "shop"])

      client = open(dir)
      ann = signed_up(client, "ann")
      for path <- ["/products", "/users"], do: assert({302, "/login", _} = page(client, path))
      assert {200, _, _} = page(client, "/notes")
      for {name, args} <- [{"save_product", [%{"name" => "Tea", "price" => 2}]}, {"list_products", []}], do: assert({401, _} = rpc(client, name, args))
      assert {200, true} = rpc(ann, "save_product", [%{"name" => "Tea", "price" => 2.5}])
      assert {200, _, html} = page(ann, "/products")
      assert html =~ "Tea"
      for {name, args} <- [{"save_user", [%{"name" => "x"}]}, {"delete_user", [1]}, {"list_users", []}], do: assert({403, _} = rpc(ann, name, args))
      assert {403, _, _} = page(ann, "/users")

      # As it is printed
      assert [sql] = Regex.run(~r/UPDATE users SET role = 'admin' WHERE email = 'you@example.com'/, users)
      studio(client, "db/query", %{"sql" => String.replace(sql, "you@", "ann@"), "allowWrite" => true})
      assert {200, _, html} = page(ann, "/users")
      assert html =~ "ann@example.com"
      refute html =~ "pbkdf2"
      Db.table("users") |> Query.where("id", 1) |> Query.update(%{"role" => "member"})
      assert {403, _, _} = page(ann, "/users")
      refused(["make:crud", "Pen", "shop", "--public", "--auth"], "choose one")
    end

    test "in an app without a sign-in, or with one of its own", %{base: base} do
      dir = made(base, "tiny", ["--minimal"])
      out = done(["make:crud", "Book", "tiny"])
      assert out =~ "this app has no page /login"
      assert out =~ "--public --force"
      done(["migrate", "tiny"])
      assert {302, _, _} = page(open(dir), "/books")
      done(["make:crud", "Book", "tiny", "--public", "--force"])
      assert {200, _, _} = page(open(dir), "/books")

      DevApp.write(base, %{"own/lyn.json" => ~s({"port": 9000, "database": "app.sqlite"}), "own/ui/pages/login.lynx" => "def Login(), do: <p>in</p>\n"})
      assert done(["make:crud", "Pen", "own"]) =~ "People who are signed in can open it: sign in at http://127.0.0.1:9000/login.\n"
      out = done(["make:crud", "User", "own", "--fields=name:string"])
      assert out =~ "People with the permission admin can open it: sign in at http://127.0.0.1:9000/login, then say in the bootstrap file"
      assert out =~ ~s|Lyn.Auth.define_gate("admin", fn user ->|

      DevApp.write(base, %{"own/lyn.json" => ~s({"bootstrap": "boot.exs"}), "own/boot.exs" => ~s|Lyn.Auth.configure(login_redirect: "https://sso.example")\nLyn.Auth.define_gate("admin", fn _ -> false end)\n|})
      out = done(["make:crud", "User", "own", "--fields=name:string", "--force"])
      assert out =~ "Those who pass the app's gate admin can open it (Auth.define_gate, in the bootstrap file): sign in at https://sso.example."
    end

    test "leaves the accounts to admins, also from Studio", %{base: base} do
      dir = made(base, "shop")
      done(["migrate", "shop"])
      client = open(dir)
      for body <- [%{"model" => "User", "auth" => false}, %{"model" => "Book", "auth" => true}], do: studio(client, "ui/crud", body)
      assert String.starts_with?(File.read!(Path.join(dir, "ui/pages/users.lynx")), "@auth \"admin\"\n")
      assert String.starts_with?(File.read!(Path.join(dir, "ui/pages/books.lynx")), "@auth\n")
    end

    test "takes the fields it knows, and refuses the others", %{base: base} do
      dir = made(base, "shop", ["--minimal"])
      before = files(dir)

      for {field, why} <- [
            {"price:money", ~s(Unknown type "money" for the field price: there are string, text)},
            {"a b:string", ~s(not "a b")},
            {"1st", ~s(not "1st")},
            {"name:string:maybe", "name:type:nullable"},
            {"name:string:nullable:x", "name:type:nullable"},
            {"name,Name:text", "The field name is there twice"},
            {"created_at:string", "created_at is in every table"}
          ],
          do: refused(["make:crud", "Thing", "shop", "--fields=" <> field], why)

      refused(["make:crud", "--fields=name"], "Usage: lynx make:crud <Model>")
      assert files(dir) == before
      assert Enum.map(UiScaffold.parse_fields("id:int, name, note:TEXT:Nullable,"), &{&1["name"], &1["type"], &1["required"]}) == [{"name", "string", true}, {"note", "text", false}]
    end
  end

  describe "a mistake" do
    test "in a word or an option is refused with one line", %{base: base} do
      refused(["sevre", "x"], "Unknown command: sevre. There are new, serve, check")
      refused(["a\nb"], "Unknown command: a b.")
      refused(["new", "x", "--blog"], "Unknown option --blog for lynx new: there are --minimal, --api, --saas, --preset, --ext (see `lynx help`)")
      refused(["new", "x", "--blog=1"], "Unknown option --blog=1")
      refused(["new", "x", "--api=no"], "Unknown option --api=no")
      refused(["new", "x", "--ext"], "--ext needs a value")
      refused(["new", "x", "--ext", "--api"], "--ext needs a value")
      refused(["new", "x", "y"], ~s(new doesn't take "y"))
      refused(["new", ""], "Usage: lynx new <folder>")
      refused(["new", "x", "--api", "--saas"], "one kind of app: api or saas")
      refused(["ui:list", "-x"], "Unknown option -x for lynx ui:list: it takes none")
      refute File.exists?(Path.join(base, "x"))
      made(base, "shop", ["--minimal"])
      for name <- Commands.names() -- ["help"], do: refused([name, "shop", "--nope"], "Unknown option --nope")
      refused(["check", "shop", "--format=xml"], "--format is text, github or json")
      refused(["check", "nowhere.lynx"], "There is no file #{base}/nowhere.lynx")
      assert done(["check", "shop", "--format", "json"]) == "[]\n"
      assert done(["check", "shop", "--help"]) == "Usage: lynx check [folder|file.lynx] [--format=text|github|json]\n"
      assert done(["version"]) == done(["--version"])
      assert done(["version"]) =~ "lyn-elixir #{Lyn.version()} (Elixir "
      help = done([])
      assert help == done(["help"]) and help == done(["--help"])
      for name <- Commands.names(), do: assert(help =~ name)
    end

    test "in the folder: one line, and nothing is made", %{base: base} do
      said = "There is no lyn.json in #{base}/empty: "
      File.mkdir_p!(Path.join(base, "empty"))
      for command <- ~w(serve start check build clear list cache migrate migrate:status migrate:rollback queue:failed queue:status queue:work schedule:list schedule:run split:plan), do: refused([command, "empty"], said)
      for command <- ~w(make:page make:component make:model make:migration make:crud ui:add queue:retry), do: refused([command, "Thing", "empty"], said)
      refused(["ui:add", "--all", "empty"], said)
      refused(["check"], "There is no lyn.json in #{base} or above: ")
      refused(["check", "nowhere"], " new my-app makes an app")
      assert File.ls!(base) == ["empty"] and File.ls!(Path.join(base, "empty")) == []

      # A folder with pages and no lyn.json is an app
      DevApp.write(base, %{"old/ui/pages/index.lynx" => "def Index(), do: <p>home</p>\n"})
      assert done(["check", "old"]) =~ "OK: 1 source file(s)"
      # Inside an app, its folders lead to it
      dir = made(base, "shop", ["--minimal"])
      System.put_env("LYN_CALLER_CWD", Path.join(dir, "ui/pages"))
      assert done(["make:page", "about"]) == "Created ui/pages/about.lynx\n"
      assert done(["list"]) =~ "/about"
      System.put_env("LYN_CALLER_CWD", Path.join(base, "old"))
      assert done(["check"]) =~ "OK: 1 source file(s)"
    end
  end

  test "make:page writes a page for the address", %{base: base} do
    dir = made(base, "shop", ["--minimal"])

    for {address, file} <- [{"about_us", "about_us"}, {"/blog/", "blog"}, {"Team/index", "team/index"}, {"users/[id]", "users/show"}, {"shops/{shop}/[item]", "shops/show"}],
        do: assert(done(["make:page", address, "shop"]) == "Created ui/pages/#{file}.lynx\n")

    assert done(["check", "shop"]) =~ "OK: 8 source file(s)"
    client = open(dir)
    for path <- ["/about-us", "/blog", "/team"], do: assert({200, _, _} = page(client, path))
    assert {200, _, html} = page(client, "/users/42")
    assert html =~ "id: 42" and html =~ "<title>Show</title>"
    assert {200, _, html} = page(client, "/shops/a/b")
    assert html =~ "shop: a" and html =~ "item: b"

    for address <- ["../up", "a b", "[Id]", "9x", "a//b", "[id]/[id]"], do: refused(["make:page", address, "shop"], ~r/address has names and arguments|same name/)
    refused(["make:page", "blog", "shop"], "already exists")
    File.write!(Path.join(dir, "lyn.json"), ~s({"pages": false, "sources": {"ui": "App.Ui"}}))
    refused(["make:page", "more", "shop"], "this app has no pages folder")
  end

  describe "migrations" do
    test "run in the order they were made", %{base: base} do
      dir = made(base, "shop", ["--minimal"])
      folder = Path.join(dir, "database/migrations")
      for name <- ["zebra", "apple"], do: done(["make:migration", "create_#{name}_table", "shop"])
      done(["make:crud", "Mango", "shop", "--fields=name"])
      studio(open(dir), "ui/crud", %{"model" => "Banana", "fields" => "name:string"})
      names = files(folder) -- [".gitkeep"]
      assert Enum.map(names, &(Regex.run(~r/\A\d{4}_\d\d_\d\d_\d{6}_create_(\w+)_table\.exs\z/, &1) |> List.last())) == ~w(zebra apple mangos bananas)

      for {last, next} <- [{"2099_12_31_235959_z.exs", "2100_01_01_000000_later.exs"}, {"2099_99_99_999999_z.exs", nil}] do
        other = Path.join(base, "after_#{last}")
        DevApp.write(other, %{last => ""})
        made = other |> then(&AppScaffold.create_migration("later", &1)) |> Path.basename()
        if next, do: assert(made == next), else: refute(made =~ ~r/\A(?:2099|2100)/)
      end
    end

    test "stay rolled back, and a server makes the tables that are missing", %{base: base} do
      dir = made(base, "shop", ["--saas"])
      assert done(["migrate:status", "shop"]) =~ ~r/pending .*create_users_table/
      assert done(["migrate", "shop"]) =~ "Ran 2 migration(s): 2026_01_01_000001_create_users_table.exs, 2026_01_01_000002_create_projects_table.exs"
      assert done(["migrate", "shop"]) == "Nothing to migrate.\n"
      assert done(["migrate:rollback", "shop"]) =~ "Rolled back 2 migration(s)"
      status = done(["migrate:status", "shop"])
      assert length(Regex.scan(~r/pending/, status)) == 2
      assert done(["migrate:rollback", "shop"]) == "Nothing to roll back.\n"
      assert Project.serving?()
      assert {200, _, _} = page(open(dir), "/")
      assert "projects" in Lyn.Db.Schema.tables()
      made(base, "tiny", ["--minimal"])
      assert done(["migrate:status", "tiny"]) == "No migrations\n"
    end
  end

  test "empty lists say so; ui:add --all; cache is quiet", %{base: base} do
    dir = made(base, "shop")
    assert done(["schedule:list", "shop"]) == "No scheduled tasks\n"
    assert done(["schedule:run", "shop"]) == "No scheduled tasks\n"
    assert done(["queue:failed", "shop"]) == "No failed jobs\n"
    count = fn out, word -> out |> String.split("\n") |> Enum.count(&(&1 =~ word)) end
    all = length(Lyn.Ui.UiKit.catalog())
    assert done(["ui:add", "--all", "shop"]) |> count.("Installed ") == all
    assert done(["ui:add", "--all", "shop"]) |> count.("is there already") == all
    assert done(["ui:add", "--all", "shop", "--force"]) |> count.("Installed ") == all
    refused(["ui:add", "DataTable", "shop", "--all"], "Usage: lynx ui:add")
    assert done(["check", "shop"]) =~ "0 problems"

    # A module that the bootstrap file loads isn't missing, and one that nobody has is
    DevApp.write(dir, %{
      "app/models/tea.ex" => "defmodule App.Models.Tea do\n  use Lyn.Db.Model, table: \"teas\", fillable: [\"name\"]\nend\n",
      "ui/pages/teas.lynx" => "def add_tea(name :: string), do: App.Models.Tea.create!(%{\"name\" => name})\n\ndef Teas(), do: <button onClick={fn -> add_tea(\"x\") end}>x</button>\n",
      "app/boot.exs" => File.read!(Path.join(dir, "app/boot.exs")) <> "\nLyn.Schedule.call(fn -> :ok end, \"never\", &Lyn.Schedule.Task.daily_at(&1, \"00:00\"))\n"
    })

    assert {0, _, ""} = run(["cache", "shop"])
    assert done(["schedule:list", "shop"]) =~ "never"
  end

  test "a page without a title has the app's name", %{base: base} do
    files = %{"ui/pages/index.lynx" => "def Index(), do: <p>{Lyn.Page.current_title()}</p>\n"}

    for {name, more, title} <- [
          {"a", %{"lyn.json" => ~s({"name": "By lyn.json", "bootstrap": "b.exs"}), "b.exs" => ~s|Lyn.Config.Env.set("APP_NAME", "Env")|}, "By lyn.json"},
          {"b", %{"lyn.json" => ~s({"bootstrap": "b.exs"}), "b.exs" => ~s|Lyn.Config.Env.set("APP_NAME", "By env")|}, "By env"},
          {"my-shop", %{"lyn.json" => "{}"}, "My Shop"}
        ] do
      dir = DevApp.write(Path.join(base, name), Map.merge(files, more))
      assert {200, _, html} = page(open(dir), "/")
      assert html =~ "<title>#{title}</title>" and html =~ "<p>#{title}</p>"
    end
  end

  test "serve in production without a key has a warning, and development hasn't", %{base: base} do
    dir = made(base, "shop", ["--minimal"])
    File.write!(Path.join(dir, ".env"), "APP_NAME=Shop\n")

    for {env, warned?} <- [{"production", true}, {nil, false}] do
      port = OsProcess.free_port()
      os = OsProcess.start(@launcher, ["serve", dir, "--port=#{port}", "--no-hot"], env: [{"APP_ENV", env} | List.keydelete(@clean, "APP_ENV", 0)])
      assert OsProcess.output(os, "listening on") =~ "WARNING: APP_KEY isn't set" == warned?
      OsProcess.signal(os, "TERM")
      assert {:exit, _, _} = OsProcess.output(os, :exit)
    end
  end

  test "serve with hot reloading is refused in production, in one line", %{base: base} do
    made(base, "shop", ["--minimal"])
    File.write!(Path.join(base, "shop/.env"), "APP_ENV=production\n")
    refused(["serve", "shop"], "lynx start runs the app there")
  end

  test "the guide's steps and pages, word by word", %{base: base} do
    guide = File.read!(Path.join(@root, "docs/getting-started.md"))
    readme = File.read!(Path.join(@root, "README.md"))

    for text <- [guide, readme] do
      assert text =~ "lynx new my-app\ncd my-app\nlynx serve\n"
      assert text =~ "sudo apt install git curl unzip build-essential libsqlite3-dev"
      assert text =~ "https://elixir-lang.org/install.sh"
    end

    dir = made(base, "my-app")
    pages = Regex.scan(~r/^# (ui\/pages\/\S+\.lynx)\n.*?(?=^```)/ms, guide)
    assert pages != []
    for [code, file] <- pages, do: DevApp.write(dir, %{file => code})
    assert done(["check", "my-app"]) =~ "0 problems"
    client = open(dir)
    assert {200, _, html} = page(client, "/")
    assert html =~ "<title>First page</title>" and html =~ ~r/Count: (?:<[^>]*>)*0/
    assert {200, "Hello, ADA, from " <> _} = rpc(client, "greet", ["Ada"])
    assert {200, _, _} = client |> signed_up("ann") |> page("/dashboard")
  end

  if @node do
    test "the settings and projects work in the browser", %{base: base} do
      dir = made(base, "shop", ["--saas"])
      DevApp.reset()
      url = dir |> Project.from_dir() |> App.new() |> App.hot() |> DevApp.serve()

      drive = fn path, steps, cookies ->
        {out, 0} = System.cmd(@node, [Path.join(__DIR__, "js/drive_live.mjs"), url, path | steps], env: [{"COOKIES", cookies}])
        result = JSON.decode!(out)
        assert result["errors"] == []
        result
      end

      %{"loads" => ["/dashboard"], "cookies" => cookies} = drive.("/register", ["type input 0 Ada", "type input 1 ada@example.com", "type input 2 long enough", "submit form 0"], "")
      steps = ["type input 0 Sea wall", "click button 0", "text li", "click button 1", "text li", "text main"]
      assert %{"texts" => [["Sea wall Delete"], [], [text]]} = drive.("/projects", steps, cookies)
      assert text =~ "No projects yet."
      steps = ["type input 0 Ada L", "submit form 0", "text [role=\"status\"]", "type input 1 wrong", "type input 2 long enough 2", "submit form 1", "text [role=\"alert\"]", "type input 1 long enough", "submit form 1", "text [role=\"status\"]"]
      assert %{"texts" => [["Your name is saved."], ["The current password is wrong."], ["Your password is changed."]]} = drive.("/settings", steps, cookies)
    end
  end
end
