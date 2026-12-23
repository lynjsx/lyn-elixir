defmodule Lyn.GeneratedPagesTest do
  @moduledoc "What a page of `lynx make:crud` or Studio's CRUD generator gives the browser, and which row it changes. The tests of a fault fail on 0.4.1."
  use ExUnit.Case, async: false

  alias Lyn.Cli.UiScaffold
  alias Lyn.{Db, Project, State}
  alias Lyn.Db.Query
  alias Lyn.Http.App
  alias Lyn.Testing.{AppTester, TestResponse}

  @node System.find_executable("node")
  # Neighbours that JavaScript has one number for: 9007199254740992
  @low 9_007_199_254_740_992
  @high 9_007_199_254_740_993

  setup do
    State.reset_all()
    dir = Path.join(System.tmp_dir!(), "lyn_crud_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ui/pages"))
    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "GenPages.Ui"}, "navigation": "ssr"}))
    Db.connect("sqlite::memory:")

    on_exit(fn ->
      State.reset_all()
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir}
  end

  # The app, once the page is written
  defp app_with(dir, model, opts \\ []) do
    page = UiScaffold.generate_crud(model, Project.from_dir(dir), opts)
    {dir |> Project.from_dir() |> App.new() |> AppTester.new(), File.read!(page["path"])}
  end

  defp call(app, name, args) do
    response = AppTester.rpc(app, "GenPages.Ui.Pages." <> name, args)
    answer = TestResponse.json(response)
    {TestResponse.status(response), if(answer["ok"], do: answer["result"], else: answer["error"])}
  end

  defp users do
    Db.exec_raw("CREATE TABLE users (id INTEGER PRIMARY KEY, password_hash TEXT NOT NULL DEFAULT 'hash-of-new', name TEXT NOT NULL, role TEXT NOT NULL, otp_code TEXT)")
    Db.exec_raw("INSERT INTO users VALUES (1, 'hash-of-ann', 'Ann', 'role-of-ann', 'otp-of-ann')")
  end

  defp shows_only_names(response) do
    body = response |> TestResponse.assert_ok!() |> TestResponse.body()
    assert body =~ "Ann"
    for hidden <- ["hash-of", "role-of", "otp-of"], do: refute(body =~ hidden)
    body
  end

  test "the page and its functions send the page's own columns only", %{dir: dir} do
    users()
    {app, _source} = app_with(dir, "User", fields: "name:string")
    shows_only_names(AppTester.get(app, "/users"))
    shows_only_names(AppTester.rpc(app, "GenPages.Ui.Pages.list_users", []))
    shows_only_names(AppTester.rpc(app, "GenPages.Ui.Pages.save_user", [%{"id" => 1, "name" => "Ann B", "role" => "admin"}]))
    assert {200, %{"items" => [%{"id" => 1, "name" => "Ann B"} = row]}} = call(app, "list_users", ["Ann"])
    assert map_size(row) == 2
    assert %{"role" => "role-of-ann", "password_hash" => "hash-of-ann"} = Db.table("users") |> Query.find(1)
  end

  test "a page for a table leaves out columns that hold secrets or decide who may do what", %{dir: dir} do
    users()
    {app, source} = app_with(dir, "User")
    shows_only_names(AppTester.get(app, "/users"))
    assert source =~ "# Left out, as they hold secrets or rights: password_hash, role (can't be empty), otp_code.\n"
    assert source =~ "# A new row needs a value for what can't be empty: set it in save_user.\n"
    assert {200, %{"total" => 0}} = call(app, "list_users", ["hash-of"])

    # Named by the developer, it is taken; and a table of nothing else needs that
    {app, source} = app_with(dir, "User", fields: "role:string", force: true)
    refute source =~ "Left out"
    assert {200, %{"items" => [%{"id" => 1, "role" => "role-of-ann"}]}} = call(app, "list_users", [])
    Db.exec_raw("CREATE TABLE vaults (id INTEGER PRIMARY KEY, api_key TEXT, salt TEXT)")
    assert_raise ArgumentError, ~r/hold secrets or rights by their names \(api_key, salt\)/, fn -> app_with(dir, "Vault") end
    refute File.exists?(Path.join(dir, "ui/pages/vaults.lynx"))
  end

  describe "ids that a browser would round" do
    setup %{dir: dir} do
      Db.exec_raw("CREATE TABLE orders (id INTEGER PRIMARY KEY, name TEXT NOT NULL)")
      Db.exec_raw("INSERT INTO orders VALUES (7, 'small'), (#{@low}, 'low'), (#{@high}, 'high')")
      {app, _source} = app_with(dir, "Order")
      {:ok, app: app}
    end

    defp left, do: Db.select("SELECT name FROM orders ORDER BY id") |> Enum.map(& &1["name"])

    @tag skip: if(@node, do: false, else: "needs node")
    test "the page's own Delete button deletes the row it stands in, and shows a refusal", %{app: app, dir: dir} do
      File.write!(Path.join(dir, "page.html"), app |> AppTester.get("/orders") |> TestResponse.body())

      File.write!(Path.join(dir, "click.cjs"), """
      const fs = require('fs');
      const [tests, dir] = process.argv.slice(2);
      const { installBrowser, settle } = require(tests + '/js/fake-browser.js');
      const page = { status: 200, headers: { 'Content-Type': 'text/html' }, body: fs.readFileSync(dir + '/page.html', 'utf8') };
      const env = installBrowser({ '/orders': page, 'http://localhost:8080/orders': page }, 'http://localhost:8080/orders');
      const sent = [];
      global.fetch = async (url, options) => {
        const call = JSON.parse(options.body);
        sent.push(call);
        const ok = !call.fn.includes('delete_order');
        const answer = ok ? { ok, result: { items: [{ id: 7, name: 'what is there' }], total: 1 } } : { ok, error: 'This row is gone' };
        return { ok, status: ok ? 200 : 404, headers: { get: () => 'application/json' }, text: async () => JSON.stringify(answer), json: async () => answer };
      };
      env.start(tests + '/../runtime/dist/lyn.js');
      settle(20).then(async () => {
        const button = env.$$('button').find((b) => b.textContent.trim() === 'Delete');
        button.dispatchEvent({ type: 'click', target: button });
        await settle(50);
        console.log(JSON.stringify({ sent, text: env.$('main').textContent }));
        process.exit(0);
      });
      """)

      {out, 0} = System.cmd(@node, [Path.join(dir, "click.cjs"), __DIR__, dir])
      %{"sent" => [%{"fn" => fun, "args" => args} | _], "text" => text} = JSON.decode!(out)
      assert fun =~ "delete_order"
      assert {200, _} = call(app, "delete_order", args)
      assert left() == ["small", "low"]
      assert text =~ "This row is gone"
      assert text =~ "what is there"
    end

    test "are texts, and find exactly their row", %{app: app} do
      assert {200, %{"items" => items}} = call(app, "list_orders", [])
      assert Enum.map(items, & &1["id"]) == ["#{@high}", "#{@low}", 7]
      assert {200, _} = call(app, "save_order", [%{"id" => "#{@high}", "name" => "changed"}])
      assert left() == ["small", "low", "changed"]
      assert {200, %{"items" => rest}} = call(app, "delete_order", ["#{@high}"])
      assert Enum.map(rest, & &1["id"]) == ["#{@low}", 7]
      assert {200, _} = call(app, "save_order", [%{"id" => 7, "name" => "seven"}])
      assert left() == ["seven", "low"]
    end

    test "a row that is gone, kept or not taken is an error, not a success", %{app: app} do
      Db.exec_raw("CREATE TRIGGER keep BEFORE DELETE ON orders WHEN OLD.id = 7 BEGIN SELECT RAISE(IGNORE); END")
      Db.exec_raw("CREATE TRIGGER skip BEFORE INSERT ON orders WHEN NEW.name = 'ghost' BEGIN SELECT RAISE(IGNORE); END")
      assert {404, "This row is gone, or the database keeps it"} = call(app, "delete_order", [7])
      assert {404, "This row is gone, or the database keeps it"} = call(app, "delete_order", ["5"])
      assert {404, "This row is gone, or the database keeps it"} = call(app, "save_order", [%{"id" => 5, "name" => "x"}])
      assert {422, "The database didn't take this row"} = call(app, "save_order", [%{"name" => "ghost"}])
      for odd <- ["x", "", nil, [7], %{"a" => 7}, "7 OR 1=1", 7.5], do: refute(match?({200, _}, call(app, "delete_order", [odd])))
      assert left() == ["small", "low", "high"]
      assert {200, _} = call(app, "save_order", [%{"name" => "new"}])
      assert left() == ["small", "low", "high", "new"]
    end
  end

  # (0.4.1 reads these right as well)
  test ".env: production is read as that with a comment, export, a BOM, Windows line endings or a letter outside UTF-8 near it", %{dir: dir} do
    bom = <<0xEF, 0xBB, 0xBF>>
    file = Path.join(dir, ".env")

    for text <- [
          "APP_ENV=production # x", ~s(APP_ENV="production" # x), "APP_ENV='production' # x", ~s(APP_ENV = "production"\t# x), "export APP_ENV=production",
          ~s(export APP_ENV="production" # x), bom <> "APP_ENV=production\nB=1", bom <> ~s(APP_ENV="production" # x), "A=1\r\nAPP_ENV=production\r\nB=1\r\n",
          ~s(A=1\r\nAPP_ENV="production" # x\r\nB=1\r\n), "# Caf\xE9\nAPP_ENV=production # Caf\xE9\n", ~s(APP_ENV="production" # Caf\xE9)
        ] do
      Lyn.Config.Env.reset()
      File.write!(file, text)
      Lyn.Config.Env.load(file)
      assert Lyn.Config.Env.is_production?(), inspect(text)
    end
  end
end
