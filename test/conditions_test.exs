Code.require_file("fixtures/conditions.exs", __DIR__)

defmodule Lyn.ConditionsTest do
  @moduledoc """
  What a component's conditions send to a visitor, and what they can't be. The same pages are clicked through in
  test/js/test_conditions.mjs.
  """
  use ExUnit.Case, async: false

  alias Lyn.Compiler.{CompileError, FileCompiler}
  alias Lyn.Fixtures.Conditions
  alias Lyn.Http.App
  alias Lyn.Project
  alias Lyn.Runtime.{ComponentRegistry, ServerRegistry}
  alias Lyn.State
  alias Lyn.Testing.{AppTester, TestResponse}

  @secret "S3CRET"

  setup do
    reset = fn ->
      State.reset_request_state()
      ComponentRegistry.reset()
      ServerRegistry.reset()
      State.clear_global(:project)
    end

    reset.()
    on_exit(reset)
    :ok
  end

  defp app do
    dir = Path.join(System.tmp_dir!(), "lyn_cond_test_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    Conditions.write_app(dir, [:guarded, :shown_to_all])
    proj = Project.from_dir(dir)
    assert Project.boot(proj).errors == []
    AppTester.new(App.new(proj))
  end

  defp page(t, name, admin, n) do
    t |> AppTester.get("#{Lyn.Fixtures.Conditions.path(name)}?admin=#{admin}&start=#{n}") |> TestResponse.assert_ok!() |> TestResponse.body()
  end

  # These never show the secret to anyone: the page reads something next to it
  @never ~w(g_part_unread g_map_unread g_field g_field_atom)

  test "a guest's page doesn't hold what only an admin can come to see, whatever the state, and an admin's does" do
    t = app()

    for {:guarded, name, _} <- Conditions.all() do
      for n <- 0..2, do: refute(page(t, name, false, n) =~ @secret, "#{name}: the guest's page has the secret at n = #{n}")
      admin = page(t, name, true, 0)
      if name in @never, do: refute(admin =~ @secret, name), else: assert(admin =~ @secret, "#{name}: the admin's page needs the secret")
    end

    for {:shown_to_all, name, _} <- Conditions.all(), do: assert(page(t, name, false, 0) =~ @secret, name)
  end

  # (test/js/test_conditions.mjs alone does the same, and takes names of pages)
  @tag timeout: 600_000
  test "the browser shows for each state what the server renders for it" do
    dir = Path.join(System.tmp_dir!(), "lyn_cond_test_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(dir) end)
    pages = Path.join(System.tmp_dir!(), "pages_#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(pages) end)
    File.write!(pages, JSON.encode!(Conditions.rendered(dir)))
    {said, code} = System.cmd("node", [Path.expand("js/test_conditions.mjs", __DIR__)], env: [{"PAGES", pages}], stderr_to_stdout: true)
    assert {said, code} == {said, 0}
    assert said =~ ~r/\AConditions: 2\d\d pages, \d{4} checks, 0 failed\n\z/
  end

  defp island(html) do
    [_, json] = Regex.run(~r/<script type="application\/json"[^>]*>(.*?)<\/script>/s, html)
    JSON.decode!(json)
  end

  defp render(src, name, props) do
    FileCompiler.compile_and_load!(src, file: "t.lynx", namespace: "Cond")
    ComponentRegistry.render("Cond.#{name}", props).html
  end

  describe "what is sent" do
    test "of a value, only the fields the browser reads, whether its keys are strings or atoms" do
      src = """
      def Fields(a, b) do
        n = state(0)
        <p>{if n > 0, do: a["name"], else: b.home.city}{b.home.zip <> to_string(n)}</p>
      end
      """

      html = render(src, "Fields", %{"a" => %{"name" => "Ada", "pin" => "1234"}, "b" => %{home: %{city: "Cebu", zip: "6000", door: "x9"}, age: 41}})
      assert island(html)["props"] == %{"a" => %{"name" => "Ada"}, "b" => %{"home" => %{"city" => "Cebu", "zip" => "6000"}}}
    end

    test "of the rows of a list, only the fields the browser reads" do
      src = """
      def Rows(rows, more) do
        q = state("")
        open = state(nil)
        shown = Enum.filter(rows, fn r -> String.contains?(r["name"], q) end)
        <section>
          <ul>{for r <- shown, do: <li key={r["id"]} onClick={fn -> open = r["id"] end}>{r["name"]}{length(r["tags"])}</li>}</ul>
          <ol>{Enum.map(Enum.with_index(more), fn {m, i} -> <li class={if open == i, do: "on"}>{m.city}</li> end)}</ol>
          <p>{if open, do: Enum.find(rows, fn r -> r["id"] == open end)["role"]}</p>
        </section>
      end
      """

      row = fn id, name -> %{"id" => id, "name" => name, "role" => "r#{id}", "hash" => "HASH#{id}", "tags" => ["TAG", "TAG"]} end
      props = %{"rows" => [row.(1, "Ada"), row.(2, "Bo")], "more" => [%{city: "Cebu", door: "HASH"}]}
      html = render(src, "Rows", props)
      refute html =~ "HASH"

      assert island(html)["props"] == %{
               "rows" => [%{"id" => 1, "name" => "Ada", "role" => "r1", "tags" => ["TAG", "TAG"]}, %{"id" => 2, "name" => "Bo", "role" => "r2", "tags" => ["TAG", "TAG"]}],
               "more" => [%{"city" => "Cebu"}]
             }
    end

    test "of a row that is used as a whole, or whose fields are named by data, everything" do
      for use <- ["{Enum.map(rows, fn r -> json_encode(r) end)}", "{Enum.map(rows, fn r -> r[k] end)}", "{Enum.join(Enum.map(rows, &Map.get(&1, k)))}"] do
        src = "def Whole(rows) do\n  k = state(\"a\")\n  <p>{k}#{use}</p>\nend\n" |> String.replace("fn r -> json_encode(r) end", "fn r -> json_encode(r) <> k end")
        html = render(src, "Whole", %{"rows" => [%{"a" => 1, "b" => 2}]})
        assert island(html)["props"] == %{"rows" => [%{"a" => 1, "b" => 2}]}, use
      end
    end

    test "of a condition without state, only the answer" do
      src = """
      def Answer(user) do
        n = state(0)
        <p>{if user["plan"] == "gold" and n > 0, do: "perks", else: "none"}</p>
      end
      """

      for {plan, answer} <- [{"gold", true}, {"iron", false}] do
        html = render(src, "Answer", %{"user" => %{"plan" => plan}})
        assert [^answer] = island(html)["props"] |> Map.values()
        refute html =~ plan
      end
    end

    test "a function in a branch the server ruled out doesn't run" do
      src = """
      def load(x) do
        send(self(), :loaded)
        x
      end

      defp secret_total(x), do: load(x)

      def Report(admin) do
        n = state(0)
        <p>{if admin and n > 0, do: secret_total(7), else: "-"}</p>
      end
      """

      render(src, "Report", %{"admin" => false})
      refute_received :loaded
      assert render(src, "Report", %{"admin" => true}) |> island() |> Map.get("props") |> Map.values() |> Enum.sort() == [7, true]
      assert_received :loaded
    end

    test "permission= guards what is read inside it" do
      src = """
      def Panel(secret) do
        n = state(0)
        <div><section permission="panel.read">{secret <> to_string(n)}</section>{n}</div>
      end
      """

      Lyn.Permissions.reset()
      on_exit(fn -> Lyn.Permissions.reset() end)
      refute render(src, "Panel", %{"secret" => @secret}) =~ @secret
    end

    test "a component without state stays without JavaScript, and a guest's choice of markup without state too" do
      src = """
      def Plain(admin) do
        label = if admin, do: "a", else: "b"
        if admin do
          <b>{label}</b>
        else
          <i>{label}</i>
        end
      end
      """

      unit = FileCompiler.compile_source(src, file: "t.lynx", namespace: "Cond")
      assert unit.js_code == ""
      assert render(src, "Plain", %{"admin" => false}) == "<i>b</i>"
    end
  end

  describe "what can't follow state is an error at its line" do
    defp error(body) do
      src = """
      defp hidden(x), do: x
      def ask(x), do: x

      def Own(v) do
        h = state(v)
        <b>{h}</b>
      end

      def Broken(admin, children, on_close) do
        n = state(0)
      """

      e = assert_raise CompileError, fn -> FileCompiler.compile_source(src <> body <> "\nend\n", file: "broken.lynx") end
      assert e.file == "broken.lynx"
      {e.line - 10, e.message}
    end

    test "changing state in the body" do
      assert {1, "n is state, so n = ..." <> _} = error("  n = n + 1\n  <p>{n}</p>")
    end

    test "state() in a branch" do
      assert {2, "state() has to be a statement of its own" <> _} = error("  if admin do\n    m = state(1)\n  end\n  <p>{n}</p>")
    end

    test "an assignment in a branch, which Elixir drops" do
      body = "  label = \"zero\"\n  if n > 0 do\n    label = \"some\"\n  end\n  <p>{label}</p>"
      assert {3, "label = ... inside if doesn't change label outside it" <> _} = error(body)
    end

    test "children in markup that changes" do
      assert {2, "children is markup the server rendered" <> _} = error("  <div>\n    {if n > 0, do: children}\n  </div>")
    end

    test "a component with state, or from another file, in markup that changes" do
      assert {2, "<Own> is in markup the browser renders again" <> _} = error("  <div>\n    {if n > 0, do: <Own v={1} />}\n  </div>")
      assert {2, "<Own> is in markup the browser renders again" <> _} = error("  <div>\n    <Own v={n} />\n  </div>")
      assert {2, "<Elsewhere> is in markup" <> rest} = error("  <div>\n    {if n > 0, do: <Elsewhere />}\n  </div>")
      assert rest =~ "another file"
    end

    test "a parent's handler on an element that changes" do
      assert {2, "on_close is a handler from the component's parent" <> _} = error("  <div>\n    {if n > 0, do: <button onClick={on_close}>x</button>}\n  </div>")
    end

    test "code only the server can run" do
      assert {2, "The browser can't run String.jaro_distance/2" <> _} = error("  <p>\n    {String.jaro_distance(\"\#{n}\", \"1\")}\n  </p>")
      assert {2, "hidden() is private (defp)" <> _} = error("  <p>\n    {hidden(n)}\n  </p>")
      assert {2, "The browser can't run nothing/1" <> _} = error("  <p>\n    {nothing(n)}\n  </p>")
      assert {1, "The browser can't run try" <> _} = error("  v = try do\n    n\n  rescue\n    _ -> 0\n  end\n  <p>{v}</p>")
    end

    test "functions of the standard library the browser doesn't have, in markup and in handlers" do
      assert {2, "The browser can't run Enum.zip/2" <> _} = error("  <p>\n    {Enum.join(Enum.zip([n], [1]), \"\")}\n  </p>")
      assert {2, "The browser can't run Map.fetch!/2" <> _} = error("  <p>\n    {Map.fetch!(%{1 => 2}, n)}\n  </p>")
      assert {2, "The browser can't run List.keyfind/3" <> _} = error("  <button onClick={fn ->\n    n = List.keyfind([{1, 2}], n, 0) end}>x</button>")
      assert {1, "The browser can't run =~/2" <> _} = error("  <p>{if \"\#{n}\" =~ \"1\", do: 1}</p>")
      assert {1, "The browser can't run **/2" <> _} = error("  <p>{n ** 2}</p>")
      assert {1, "The browser can't run raise/1" <> _} = error("  <button onClick={fn -> raise \"x\" end}>x</button>")
      assert {1, "The browser can't run a for with into:" <> _} = error("  m = for i <- [n], into: %{}, do: {i, i}\n  <p>{m[0]}</p>")
      assert {3, "A function given to Enum.filter in the browser can't wait for the server" <> _} = error("  <button\n    onClick={fn ->\n      n = Enum.filter([1], fn v -> ask(v) end) end}>x</button>")
    end

    test "the page's status, and a title set in a loop" do
      assert {1, "Page.status() is part of the server's answer" <> _} = error("  if n > 3, do: Page.status(404)\n  <p>{n}</p>")
      assert {1, "Page.title() can be inside if" <> _} = error("  Enum.each([1], fn i -> Page.title(\"\#{n + i}\") end)\n  <p>{n}</p>")
    end

    test "a syntax error in markup" do
      assert {2, "syntax error" <> _} = error("  <div>\n    <p>{n +}</p>\n  </div>")
    end
  end

  test "onMount's function can give one that cleans up, as the runtime expects" do
    src = """
    def Clock() do
      n = state(0)
      <p onMount={fn _el ->
        id = setInterval(fn -> n = n + 1 end, 1000)
        fn -> clearInterval(id) end
      end}>{n}{if n > 1, do: <b onMount={fn el -> fn -> el.remove() end end}>x</b>}</p>
    end
    """

    js = FileCompiler.compile_source(src, file: "t.lynx").js_code
    assert js =~ "return (() => (clearInterval(id)))"
    assert js =~ "return (() => (el.remove()))"
  end

  describe "strings in code" do
    test "a sigil's closing delimiter, a quote or a brace inside an interpolation" do
      src = """
      def Sigils(n) do
        a = ~s(total \#{Enum.join([n, length([1, 2])], ")")})
        b = ~s[x \#{Enum.at([n], 0)} {]
        <p title={~s(it's \#{String.upcase("}" <> a)})}>{~s|{\#{b}}|}{~S(} \#{)}{Enum.join(~w[< > }], "")}{<<?", ?}>>}</p>
      end
      """

      html = render(src, "Sigils", %{"n" => 1})
      assert html == ~S|<p title="it&#039;s }TOTAL 1)2">{x 1 {}} #{&lt;&gt;}&quot;}</p>|
    end

    test "a heredoc in markup" do
      src = "def Doc() do\n  <p>{\"\"\"\n  a \"}\" <b> <i\n  \"\"\"}</p>\nend\n"
      assert render(src, "Doc", %{}) =~ "a &quot;}&quot; &lt;b&gt; &lt;i"
    end
  end

  describe "Elixir's own errors" do
    test "are at the line of the .lynx file" do
      load = fn src -> assert_raise(CompileError, fn -> ExUnit.CaptureIO.capture_io(:stderr, fn -> FileCompiler.compile_and_load!(src, file: "lines.lynx", namespace: "Lines") end) end) end

      e = load.("""
      def total(xs) do
        sum =
          xs
          |> Enum.map(fn x ->
            x + misspelled
          end)

        sum
      end
      """)

      assert {e.file, e.line} == {"lines.lynx", 5}
      assert e.message =~ ~s(undefined variable "misspelled")

      e = load.("""
      def Card(user) do
        n = state(0)
        name = user["name"]

        <article
          class="card"
        >
          <h2>{name}</h2>
          {if n > 0 do
            <b>{n}</b>
          else
            <i>{nmae}</i>
          end}
        </article>
      end
      """)

      assert {e.line, e.message} == {12, ~s(undefined variable "nmae")}

      e = load.("""
      import Nothing.Here

      def One() do
        <p>1</p>
      end
      """)

      assert e.line == 1
    end

    test "and so are stack traces" do
      src = """
      def boom(x) do
        y = x + 1

        if y > 1 do
          %{
            a: 1,
            b: Map.fetch!(Process.get(:nothing, %{}), :b)
          }
        end
      end
      """

      FileCompiler.compile_and_load!(src, file: "trace.lynx", namespace: "Trace")

      try do
        ServerRegistry.get("Trace.boom").handler.(1)
        flunk("boom/1 should raise")
      rescue
        KeyError -> assert Enum.any?(__STACKTRACE__, fn {_, _, _, at} -> to_string(at[:file]) == "trace.lynx" and at[:line] == 7 end)
      end
    end
  end

  describe "names" do
    setup do
      dir = Path.join(System.tmp_dir!(), "lyn_names_#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(dir, "ui/pages/more"))
      on_exit(fn -> File.rm_rf!(dir) end)
      File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "App.Ui"}, "cache": ".lyn-cache"}))
      page = fn name, code -> File.write!(Path.join(dir, "ui/pages/#{name}.lynx"), code) end
      {:ok, page: page, problems: fn -> Project.check(Project.from_dir(dir)).problems end}
    end

    test "two files of a folder can't define the same component or server function", %{page: page, problems: problems} do
      page.("one", "def One() do\n  <Card />\nend\n\ndef Card() do\n  <p>one</p>\nend\n")
      page.("two", "def Two() do\n  <Card />\nend\n\n\ndef Card() do\n  <p>two</p>\nend\n")
      page.("more/three", "def Card() do\n  <p>another folder</p>\nend\n")
      assert [a, b] = Enum.sort_by(problems.(), & &1.file)
      assert {Path.basename(a.file), a.line} == {"one.lynx", 5}
      assert {Path.basename(b.file), b.line} == {"two.lynx", 6}
      assert a.message =~ "<Card> is also defined in two.lynx"

      page.("one", "def save(x), do: x\ndefp help(x), do: x\ndef One() do\n  <p>{save(help(1))}</p>\nend\n")
      page.("two", "def Two() do\n  <p>{save(help(1))}</p>\nend\ndef save(x), do: -x\ndefp help(x), do: x\n")
      assert [%{line: 1, message: "save() is also defined in two.lynx" <> _}, %{line: 4}] = Enum.sort_by(problems.(), & &1.file)

      page.("two", "def Two() do\n  <p>{other(help(1))}</p>\nend\ndef other(x), do: -x\ndefp help(x), do: x\n")
      assert problems.() == []
    end

    test "nor one file the same component twice", %{page: page, problems: problems} do
      page.("one", "def One() do\n  <p>1</p>\nend\n\ndef One() do\n  <p>2</p>\nend\n")
      assert [%{line: 5, message: "<One> is already defined in this file, at line 1"}] = problems.()
    end
  end

  test "markup that follows state can't be given to a component with state of its own" do
    src = """
    def Box(children) do
      open = state(true)
      <div hidden={!open}>{children}</div>
    end

    def Around() do
      n = state(0)
      <main><Box><p>{n}</p></Box></main>
    end
    """

    assert_raise RuntimeError, ~r/<Box> has state or handlers of its own/, fn -> render(src, "Around", %{}) end
  end
end
