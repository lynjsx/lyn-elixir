defmodule Lyn.OutagesTest do
  @moduledoc "The database's file is damaged, replaced or gone while the app runs, and sessions are kept in it, as in a new app."
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Lyn.{Auth, Db, Permissions, Project, State}
  alias Lyn.Auth.Session
  alias Lyn.Config.Env
  alias Lyn.Db.Query
  alias Lyn.Http.App
  alias Lyn.Runtime.ServerRegistry
  alias Lyn.Testing.{AppTester, TestResponse}

  @console %{"x-lyn-admin" => "1", "sec-fetch-site" => "same-origin"}

  setup do
    reset = fn ->
      Db.reset()
      State.reset_all()
    end

    reset.()
    dir = Path.join(System.tmp_dir!(), "lyn_outage_#{System.unique_integer([:positive])}") |> Path.expand()
    File.mkdir_p!(Path.join(dir, "ui/pages"))
    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "Outage.Ui"}, "pages": "ui/pages", "database": "app.sqlite"}))

    File.write!(Path.join(dir, "ui/pages/still.lynx"), """
    def Still() do
      n = state(0)

      <main>
        <button onClick={fn -> n = if is_allowed("notes.edit"), do: n + 1, else: 0 end}>{n}</button>
        <b permission="notes.edit">for editors</b>
      </main>
    end
    """)

    File.write!(Path.join(dir, "ui/pages/notes.lynx"), """
    @admin group: "Notes", type: :stats
    def fine() do
      %{"ok" => true}
    end

    @admin group: "Notes", type: :stats, ability: "finance"
    def limited() do
      %{"ok" => true}
    end

    def Notes() do
      <main>{length(Db.select("SELECT * FROM notes"))}</main>
    end
    """)

    on_exit(fn ->
      reset.()
      File.rm_rf!(dir)
    end)

    file = Path.join(dir, "app.sqlite")
    {:ok, project: Project.from_config(Path.join(dir, "lyn.json")), db_file: file}
  end

  # A browser that is signed in as an editor, by a session in the database
  defp signed_in(project, file) do
    Db.connect("sqlite:" <> file, wal: true)
    Db.exec_raw("CREATE TABLE users (id INTEGER PRIMARY KEY, email TEXT, password TEXT, role TEXT)")
    Db.exec_raw("CREATE TABLE notes (id INTEGER PRIMARY KEY)")
    Db.table("users") |> Query.insert(%{"email" => "ann@x.example", "role" => "editor"})
    Permissions.create_role("Editor", slug: "editor", permissions: ["notes.edit"])
    Auth.keep_in(:database)
    Auth.login(%{"id" => 1})
    Session.save()
    id = Session.id()
    State.reset_request_state()
    ServerRegistry.configure(logger: fn _, _ -> :ok end)
    {&(&1 |> AppTester.new() |> AppTester.with_cookie("lyn_session", id)), App.new(project)}
  end

  defp damage(file) do
    File.write!(file <> ".new", "this is no database " <> String.duplicate("x", 5000))
    File.rename!(file <> ".new", file)
  end

  test "a page that needs no database is there for who is signed in, without what needs a permission; the log says so once", %{project: project, db_file: file} do
    {browser, app} = signed_in(project, file)

    for {app, development?} <- [{app, false}, {App.hot(app), true}] do
      State.delete_global(:permissions, :told_missing)
      page = app |> browser.() |> AppTester.get("/still") |> TestResponse.assert_ok!() |> TestResponse.body()
      assert page =~ "for editors" and page =~ ~s(content="[&quot;notes.edit&quot;]")
      Db.exec_raw("PRAGMA wal_checkpoint(TRUNCATE)")
      File.cp!(file, file <> ".good")
      damage(file)

      log =
        capture_log(fn ->
          for _ <- 1..3 do
            page = app |> browser.() |> AppTester.get("/still") |> TestResponse.assert_ok!() |> TestResponse.body()
            assert page =~ "<button"
            assert page =~ ~s(<meta name="lyn-permissions" content="[]">)
            refute page =~ "for editors"
          end
        end)

      assert {development?, 2} == {development?, log |> String.split("Visitors have no permissions for now") |> length()}
      assert app |> browser.() |> AppTester.get("/notes") |> TestResponse.status() == 500
      # (nobody was signed out by it)
      File.rename!(file <> ".good", file)
      assert app |> browser.() |> AppTester.get("/still") |> TestResponse.body() =~ "for editors"
    end
  end

  test "...also when sessions are kept in Redis, and that is down", %{project: project} do
    Auth.keep_in({:redis, "redis://127.0.0.1:1"})
    app = App.new(project)
    client = app |> AppTester.new() |> AppTester.with_cookie("lyn_session", String.duplicate("a", 64))
    capture_log(fn -> client |> AppTester.get("/still") |> TestResponse.assert_ok!() end)
    ServerRegistry.configure(logger: fn _, _ -> :ok end)
    console = app |> App.admin(ability: "admin") |> AppTester.new() |> AppTester.with_cookie("lyn_session", String.duplicate("a", 64))
    assert console |> AppTester.get("/_lyn/admin/api/schema", @console) |> TestResponse.status() == 503
  end

  test "the console's guard decides alone, and gives no more than what asks for no ability while nobody knows who it is", %{project: project, db_file: file} do
    {browser, app} = signed_in(project, file)
    client = app |> App.admin(guard: fn req -> req.headers["x-key"] == "k" end) |> browser.()
    key = Map.put(@console, "x-key", "k")
    ids = fn -> client |> AppTester.get("/_lyn/admin/api/schema", key) |> TestResponse.assert_ok!() |> TestResponse.json() |> Map.fetch!("items") |> Enum.map(& &1["fn"]) end
    assert ids.() == ["Outage.Ui.Pages.fine"]
    # (closed, so nothing of the good file is left in its -wal)
    Db.disconnect()
    damage(file)

    capture_log(fn ->
      assert client |> AppTester.get("/_lyn/admin", key) |> TestResponse.status() == 200
      assert [fine] = ids.()
      assert fine == "Outage.Ui.Pages.fine"
      assert client |> AppTester.get("/_lyn/admin/api/rbac", key) |> TestResponse.status() == 403
      limited = AppTester.post(client, "/_lyn/admin/api/invoke", %{"id" => "rpc:Outage.Ui.Pages.limited"}, key)
      assert TestResponse.status(limited) in [403, 404]
      assert client |> AppTester.get("/_lyn/admin", @console) |> TestResponse.status() == 403
      assert client |> AppTester.get("/_lyn/admin/api/schema", @console) |> TestResponse.status() == 403
    end)

    # The app's choice to ask for no sign-in, on the developer's computer
    open = app |> App.admin(require_login: false, allow_loopback_dev: true) |> browser.()
    capture_log(fn -> assert open |> AppTester.get("/_lyn/admin/api/schema", @console) |> TestResponse.status() == 200 end)
  end

  for wal <- [true, false] do
    test "a file that takes the place of the database's is used from the next statement on (wal: #{wal})", %{db_file: file} do
      Db.connect("sqlite:" <> file, wal: unquote(wal))
      Db.exec_raw("CREATE TABLE notes (id INTEGER PRIMARY KEY, t TEXT)")
      Db.table("notes") |> Query.insert(%{"t" => "old"})
      Db.connect("sqlite:#{file}.backup", name: "backup")
      Db.exec_raw("CREATE TABLE notes (id INTEGER PRIMARY KEY, t TEXT)", "backup")
      Db.table("notes", "backup") |> Query.insert(%{"t" => "from the backup"})
      Db.disconnect("backup")

      # (what has begun ends where it began)
      Db.transaction(fn ->
        Db.table("notes") |> Query.insert(%{"t" => "old too"})
        File.rename!(file <> ".backup", file)
        assert Db.table("notes") |> Query.count() == 2
      end)

      assert Db.table("notes") |> Query.pluck("t") == ["from the backup"]
      Db.table("notes") |> Query.insert(%{"t" => "new"})
      Db.disconnect()
      assert Db.table("notes") |> Query.pluck("t") == ["from the backup", "new"]
      assert Db.select("PRAGMA integrity_check") == [%{"integrity_check" => "ok"}]
    end
  end

  test "while the file is gone statements fail, and no empty database is made in its place", %{db_file: file} do
    Db.connect("sqlite:" <> file)
    Db.exec_raw("CREATE TABLE notes (id INTEGER PRIMARY KEY)")
    File.rename!(file, file <> ".away")

    for ask <- [fn -> Db.select("SELECT 1") end, fn -> Db.exec_raw("SELECT 1") end, fn -> Db.transaction(fn -> :no end) end],
        do: assert_raise(Db.Error, ~r/The database file isn't there any more/, ask)

    refute File.exists?(file)
    File.rename!(file <> ".away", file)
    assert Db.table("notes") |> Query.count() == 0
  end

  test "a .env that is there and can't be read is an error, and never development" do
    folder = Path.join(System.tmp_dir!(), "lyn_env_#{System.unique_integer([:positive])}")
    File.mkdir_p!(folder)
    on_exit(fn -> File.rm_rf!(folder) end)
    refute Env.is_production?()
    assert_raise RuntimeError, ~r/Cannot read .env file/, fn -> Env.load(folder) end
    assert Env.is_production?()
    # (a setting of its own still counts)
    Env.set("APP_ENV", "local")
    refute Env.is_production?()
    Env.delete("APP_ENV")
    File.write!(Path.join(folder, ".env"), "A=1")
    Env.load(Path.join(folder, ".env"))
    refute Env.is_production?()
  end
end
