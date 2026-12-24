defmodule Lyn.ContextAndSettingsTest do
  @moduledoc "Values shared by a request and who may read them, settings from files, layers, and the assertions for an app's tests."
  use ExUnit.Case, async: false

  alias Lyn.Config.{Config, Env}
  alias Lyn.Context
  alias Lyn.Http.Response
  alias Lyn.Routing.RouteTable
  alias Lyn.Runtime.RpcError
  alias Lyn.Test.DevApp
  alias Lyn.Testing.TestResponse
  alias Lyn.Ui.ZIndex

  setup do
    reset = fn ->
      DevApp.reset()
      Context.reset_all()
      Config.reset()
      Env.reset()
      ZIndex.reset()
    end

    reset.()
    on_exit(reset)
  end

  defp refused(f) do
    f.()
  rescue
    e in RpcError -> {e.status, e.message}
  end

  describe "a context" do
    test "is computed once for a request, or has the value that was set" do
      Context.define(:shop, fn -> send(self(), :asked) && "Corner" end)
      assert {Context.get("shop"), Context.get(:shop)} == {"Corner", "Corner"}
      assert_received :asked
      refute_received :asked
      Context.set(:shop, "Other")
      assert Context.get("shop") == "Other"
      Context.reset()
      assert Context.get("shop") == "Corner"
      assert Context.get("none", 5) == 5
      assert Context.use_context("theme", "light") == "light"
      assert Context.get("theme") == "light"
      assert Context.keys() == ["shop", "theme"]
      Context.forget("shop")
      refute Context.has?("shop")
    end

    test "is read only by the components it is for" do
      Context.set("price", 3, allow: ["App.Cart*", "\\Shop"], server_only: true, readonly: true)
      assert Context.get("price", nil, "app.cart.Row") == 3
      assert Context.get("price", nil, "Shop") == 3
      assert refused(fn -> Context.get("price", nil, "Shop2") end) == {403, "Component <Shop2> is not allowed to access context 'price'"}
      assert refused(fn -> Context.use_context("price", 0, "Shop") end) == {403, "Context 'price' is server-only and cannot be bound to the browser in <Shop>"}
      assert refused(fn -> Context.use_context("price", 0) end) == {403, "Context 'price' is server-only and cannot be bound to the browser"}
      assert {Context.can_access?("price", "Shop"), Context.can_access?("price", "X"), Context.can_access?("price", "Shop", for_browser: true), Context.can_access?("none")} == {true, false, false, true}
      assert {Context.readonly?("price"), Context.server_only?("price"), Context.readonly?("none")} == {true, true, false}
      # Setting it again keeps its rules
      Context.set("price", 4)
      Context.set("price", 5, allow: [])
      assert refused(fn -> Context.get("price", nil, "X") end) |> elem(0) == 403
      Context.set("open", 1)
      assert Context.snapshot() == %{"open" => 1}
    end

    test "has a guard that says true, or it stays closed" do
      for {answer, allowed, why} <- [{true, true, nil}, {false, false, ""}, {nil, false, " (its guard must return true or false)"}, {1, false, " (its guard must return true or false)"}] do
        Context.define("g", fn -> :value end, guard: fn -> answer end)
        assert Context.can_access?("g") == allowed
        assert refused(fn -> Context.get("g") end) == if(allowed, do: :value, else: {403, "Access to context 'g' is forbidden#{why}"})
      end

      Context.define("g", fn -> 1 end, guard: fn component -> component == "A" end)
      assert {Context.can_access?("g", "A"), Context.can_access?("g", "B")} == {true, false}
    end

    test "that doesn't exist is an error in strict mode, with the one that was meant" do
      Context.strict()
      Context.define("settings", fn -> 1 end)
      assert refused(fn -> Context.get("setings") end) == {400, "Unknown context key 'setings' (did you mean 'settings'?)"}
      assert refused(fn -> Context.use_context("other", 1) end) == {400, "Unknown context key 'other'"}
      assert {Context.suggest(""), Context.suggest("settin")} == {"", " (did you mean 'settings'?)"}
      Context.strict(false)
      assert Context.get("setings") == nil
    end
  end

  describe "settings" do
    test "come from a file or a folder of files" do
      dir = DevApp.folder()
      File.write!(Path.join(dir, "shop.exs"), "%{name: \"Corner\", tax: %{vat: 20}}")
      File.write!(Path.join(dir, "mail.exs"), "%{\"from\" => \"a@b.co\"}")
      File.write!(Path.join(dir, "list.exs"), "[1]")
      Config.load(dir)
      assert {Config.get("shop.name"), Config.get("shop.tax.vat"), Config.get("mail.from"), Config.has?("list")} == {"Corner", 20, "a@b.co", false}
      assert {Config.get("shop.name.deeper", :none), Config.get("shop.none"), Config.has?("shop.tax")} == {:none, nil, true}
      Config.load(Path.join(dir, "shop.exs"))
      Config.load(Path.join(dir, "shop.exs"), "copy")
      Config.load(dir, "all")
      assert {Config.get("tax.vat"), Config.get("copy.name"), Config.get("all.mail.from")} == {20, "Corner", "a@b.co"}
      Config.load(Path.join(dir, "none"))
      Config.set("tax.vat.low", 5)
      Config.merge(%{tax: %{high: 21}, name: "New"})
      assert {Config.get("tax"), Config.get("name")} == {%{"vat" => %{"low" => 5}, "high" => 21}, "New"}
    end

    test "in .env are read as they are written" do
      text = """
      \uFEFFA=1 # one
      export B="x\\r\\\\ \\$ \\q é"
      C='two
      lines'
      D=${A}${C}${NONE:-other}${NONE}
      E=${E}x
      F=${G}
      G='${A}'
      BAD KEY=1
      no value
      H="open
      """

      env = Env.parse(text)
      assert %{"A" => "1", "B" => "x\r\\ $ \\q é", "C" => "two\nlines", "D" => "1two\nlinesother", "E" => "x", "F" => "${A}", "H" => "open\n"} = env
      refute Map.has_key?(env, "BAD KEY")
      assert Env.parse("Z='open") == %{"Z" => "open"}

      dir = DevApp.folder()
      assert Env.load(Path.join(dir, "none")) == %{}
      assert_raise RuntimeError, ~r/Cannot read .env file/, fn -> Env.load(dir) end
      File.write!(Path.join(dir, ".env"), "LYN_T_A=new\nLYN_T_B=${LYN_T_A}")
      Env.set("LYN_T_A", "old")
      Env.load(Path.join(dir, ".env"))
      assert {Env.get("LYN_T_A"), Env.get("LYN_T_B")} == {"old", "old"}
      Env.load(Path.join(dir, ".env"), override: true)
      assert {Env.get("LYN_T_A"), Env.get("LYN_T_B")} == {"new", "new"}

      # In any encoding a program on Windows writes, and with a comment after a tab or a quoted value
      text = "\nAPP_ENV=\"production\" # live\nNAME=café\t# the shop\n"
      utf16 = fn endian -> :unicode.encoding_to_bom({:utf16, endian}) <> :unicode.characters_to_binary(text, :utf8, {:utf16, endian}) end

      for bytes <- [text, "\uFEFF" <> text, utf16.(:little), utf16.(:big), String.replace(text, "é", <<0xE9>>), String.replace(text, "\n", "\r\n")] do
        assert Env.parse(bytes) == %{"APP_ENV" => "production", "NAME" => "café"}
      end

      assert_raise RuntimeError, ~r/isn't whole/, fn -> Env.parse(utf16.(:little) <> "x") end

      for {raw, value} <- [{"(true)", true}, {" FALSE ", false}, {"(false)", false}, {"null", nil}, {"(null)", nil}, {"empty", ""}, {"(empty)", ""}, {"0", "0"}] do
        Env.set("LYN_T_A", raw)
        assert {raw, value} == {raw, Env.get("LYN_T_A", :none)}
      end

      Env.set("LYN_T_A", "")
      assert_raise RuntimeError, ~r/LYN_T_A is not set/, fn -> Env.require!("LYN_T_A") end
      assert Env.has?("LYN_T_A") and Env.all()["LYN_T_B"] == "new" and Env.loaded(:LYN_T_B) == nil
      Env.delete("LYN_T_A")
      refute Env.has?("LYN_T_A")
      assert_raise RuntimeError, "APP_KEY is not configured", fn -> Env.check_secret!("") end
      assert Env.min_secret_bytes() == 32
    end
  end

  test "layers can be named and stacked by the app" do
    ZIndex.configure(%{menu: 250, modal: 900.7})
    assert {ZIndex.layer(:menu, 2), ZIndex.layer("modal"), ZIndex.layer("none"), ZIndex.layer()} == {252, 900, 0, 0}
    assert {ZIndex.next(), ZIndex.next(), ZIndex.current(), ZIndex.stack("modal")} == {901, 902, 902, [901, 902]}
    assert ZIndex.release("modal", 901)
    refute ZIndex.release("modal", 5)
    assert {ZIndex.stack(:modal), ZIndex.current("menu")} == {[902], 250}
    ZIndex.configure(%{"only" => 1}, replace: true)
    assert ZIndex.css_vars(".app") == ".app{--z-only:1;}"
    assert ZIndex.default_layers()["toast"] == 700
  end

  test "assertions for an app's tests say what they expected and got" do
    r = TestResponse.new(Response.json(%{"a" => 1, "b" => [2]}, 201))
    assert r |> TestResponse.assert_status!(201) |> TestResponse.assert_json!(%{a: 1}) |> TestResponse.assert_see!("[2]") |> TestResponse.assert_dont_see!("x") |> TestResponse.assert_header!("Content-Type") == r
    to = TestResponse.new(Response.redirect("/in"))
    assert to |> TestResponse.assert_redirect!() |> TestResponse.assert_redirect!("/in") |> TestResponse.assert_header!("location", "/in") == to
    assert {TestResponse.json(to), TestResponse.cookies(to), TestResponse.header(to, "x-none")} == {nil, to.response.cookies, nil}

    for {f, message} <- [
          {fn -> TestResponse.assert_ok!(r) end, ~r/Expected HTTP 200, got 201. Body: \{/},
          {fn -> TestResponse.assert_see!(r, "x") end, ~r/to contain "x"/},
          {fn -> TestResponse.assert_dont_see!(r, "[2]") end, ~r/NOT to contain/},
          {fn -> TestResponse.assert_header!(r, "x-none") end, ~r/'x-none' to be present/},
          {fn -> TestResponse.assert_header!(to, "location", "/out") end, ~r/to be "\/out", got "\/in"/},
          {fn -> TestResponse.assert_redirect!(r) end, ~r/redirect status, got 201/},
          {fn -> TestResponse.assert_redirect!(to, "/out") end, ~r/redirect to "\/out", got "\/in"/},
          {fn -> TestResponse.assert_json!(to, %{a: 1}) end, ~r/not valid JSON/},
          {fn -> TestResponse.assert_json!(r, %{a: 2}) end, ~r/key 'a' to equal 2, got 1/}
        ] do
      assert_raise RuntimeError, message, f
    end
  end

  test "the address of a page is made from its component and props" do
    app =
      DevApp.folder(%{
        "ui/pages/items/show.lynx" => "@route \"/items/{id}/:part\"\ndef Show(id :: int, part :: string, page :: int \\\\ 1, q \\\\ nil), do: <p>{id}{part}{page}{q}</p>\n",
        "lyn.json" => ~s({"sources": {"ui": "Cas.Ui"}}),
        "ui/pages/index.lynx" => "def Index(), do: <p>Hi</p>\n"
      })

    table = Lyn.Project.boot(Lyn.Project.from_dir(app)).route_table
    assert RouteTable.url_for(table, "index") == "/"
    assert RouteTable.url_for(table, "Show", %{id: 5, part: "a b/c", page: 1, q: nil}) == "/items/5/a%20b%2Fc"
    assert RouteTable.url_for(table, "Show", %{"id" => true, "part" => false, "page" => 2, "q" => "ä&"}) == "/items/1/0?page=2&q=%C3%A4%26"
    assert_raise ArgumentError, ~r/Missing required path parameter 'part'/, fn -> RouteTable.url_for(table, "Show", %{id: 1}) end
    assert_raise ArgumentError, ~r/<Nope> is not a registered page/, fn -> RouteTable.url_for(table, "Nope") end
  end

  test "a value of an address becomes what its parameter says, or the address isn't there" do
    for {value, type, cast} <- [
          {"12", :int, {:ok, 12}}, {"-0", :int, {:ok, 0}}, {"012", :int, :error}, {"1.5", :integer, :error}, {7, :int, {:ok, 7}}, {nil, :int, :error}, {"1.5", :float, {:ok, 1.5}}, {"1.5x", :float, :error}, {2, :float, {:ok, 2.0}},
          {2.5, :number, {:ok, 2.5}}, {[], :float, :error}, {"yes", :bool, {:ok, true}}, {" OFF ", :bool, {:ok, false}}, {"maybe", :bool, :error}, {true, :boolean, {:ok, true}}, {1, :bool, :error}, {5, :string, {:ok, "5"}},
          {"x", :any, {:ok, "x"}}, {"x", nil, {:ok, "x"}}, {"x", :mixed, {:ok, "x"}}, {"x", "Shop.Item", {:ok, "x"}}
        ] do
      assert {value, type, cast} == {value, type, RouteTable.cast(value, type)}
    end
  end
end
