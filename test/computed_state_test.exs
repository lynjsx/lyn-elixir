defmodule Lyn.ComputedStateTest do
  @moduledoc """
  A state() variable that the component's body gives a new value is computed: it works like the same code with a plain
  variable. Changing it in a handler too is an error.
  """
  use ExUnit.Case, async: false

  alias Lyn.Compiler.{CompileError, FileCompiler}
  alias Lyn.{Project, State}
  alias Lyn.Http.App
  alias Lyn.Testing.{AppTester, TestResponse}

  @node System.find_executable("node")

  @markup """
    <section>
      <p>{level}</p>
      <button onClick={fn -> count = count + 1 end}>{count}</button>
    </section>
  """

  defp compile(body, markup \\ @markup) do
    FileCompiler.compile_source("def Index(admin) do\n  count = state(0)\n#{body}#{markup}end\n", file: "ui/pages/index.lynx")
  end

  # `level = state("low")` as `level = "low"`, and as long, so that columns stay
  defp plain(body), do: Regex.replace(~r/(level|label) = state\((.*?)\)\n/, body, "\\1 =       \\2\n")

  @forms %{
    "if/else" => "  level = state(\"low\")\n  level = if count > 2, do: \"high\", else: \"low\"\n",
    "keeps its first value" => "  level = state(\"low\")\n  level = if count > 2, do: \"high\", else: level\n",
    "cond block" => "  level = state(\"low\")\n  level =\n    cond do\n      count > 2 -> \"high\"\n      true -> level\n    end\n",
    "starts from state" => "  level = state(count)\n  level = level * 2\n",
    "twice" => "  level = state(1)\n  level = level + count\n  level = level * 2\n",
    "a pattern" => "  level = state(\"low\")\n  {level, _} = if count > 2, do: {\"high\", 1}, else: {level, 0}\n",
    "a chain" => "  level = state(\"low\")\n  level = if count > 2, do: \"high\", else: level\n  label = state(\"\")\n  label = level <> \"!\"\n  level = label\n"
  }

  for {name, body} <- @forms do
    test "#{name}: compiles to what a plain variable compiles to" do
      a = compile(unquote(body))
      b = compile(plain(unquote(body)))
      assert plain(unquote(body)) != unquote(body)
      assert a.js_code == b.js_code
      # (the source map for debugging holds the source)
      server = &Regex.replace(~r/base64,[\w+\/=]+/, &1.elixir_code, "")
      assert server.(a) == server.(b)
      assert a.js_code =~ ~r/0: \(s, p\) => .*s\["count"\]/
    end
  end

  test "without a dependency on state it stays a value of the server" do
    js = compile("  level = state(\"user\")\n  level = if admin, do: \"admin\", else: level\n").js_code
    refute js =~ "level"
    refute js =~ "admin"
    assert js =~ ~s|texts: {0: (s, p) => (s["count"])}|
  end

  defp error(body, markup \\ @markup) do
    e = assert_raise CompileError, fn -> compile(body, markup) end
    assert e.file == "ui/pages/index.lynx"
    {e.line - 2, e.message}
  end

  @both "state variable \"level\" is computed in the component body and also changed in an event handler. Change it in one place"

  test "changing it in a handler too is an error, at the line that computes it" do
    body = "  level = state(1)\n  level = count\n"
    assert {2, @both <> _} = error(body, "  <button onClick={fn -> level = 0 end}>{level}</button>\n")
    assert {2, @both <> _} = error(body, "  <button onClick={fn -> if count > 1, do: level = 0 end}>{level}</button>\n")
    assert {2, @both <> _} = error(body, "  <button onClick={fn -> {:ok, level} = {:ok, 2} end}>{level}</button>\n")
    assert {2, @both <> _} = error(body, "  <input value={level} onInput={fn e -> level = e.target.value end} />\n")
    assert {2, @both <> _} = error(body <> "  reset = fn -> level = 0 end\n", "  <button onClick={reset}>{level}</button>\n")
    assert {3, @both <> _} = error("  level = state(1)\n  reset = fn -> level = 0 end\n  level = count\n", "  <button onClick={fn -> reset.() end}>{level}</button>\n")
    assert {1, "state variable \"count\"" <> _} = error("  count = count + 1\n  level = count\n")
  end

  test "a handler's parameter with the same name is another variable" do
    body = "  level = state(1)\n  level = count\n  set = fn level ->\n    level = level + 1\n    count = level\n  end\n"
    assert compile(body, "  <button onClick={fn -> set.(4) end}>{level}</button>\n").js_code =~ "level = (level + 1)"
  end

  test "context(), live() and call() can't be computed in the body" do
    assert {2, "level is state, so level = ..." <> _} = error("  level = context(\"n\", 0)\n  level = count\n")
    assert {2, "level is state, so level = ..." <> _} = error("  level = live(\"c\", 1)\n  level = count\n")
    assert {2, "level is state, so level = ..." <> _} = error("  {level, _} = call(\"/x\")\n  level = count\n")
    assert {2, "level is state, so level = ..." <> _} = error("  level = state(0)\n  level = state(1)\n")
    assert {1, "context() has to be a statement of its own" <> _} = error("  level = state(context(\"n\", 0))\n  level = count\n")
  end

  test "a component whose state is all computed can be in markup that state chooses" do
    src = """
    def Badge(n) do
      size = state("small")
      size = if n > 1, do: "big", else: size
      <b>{size}</b>
    end

    def Index() do
      count = state(0)
      <p onClick={fn -> count = count + 1 end}>{if count > 0, do: <Badge n={count} />}</p>
    end
    """

    assert FileCompiler.compile_source(src, file: "t.lynx").js_code =~ "big"
  end

  @tag skip: if(@node, do: false, else: "needs node")
  test "the server renders it, and the browser computes it again" do
    State.reset_all()
    dir = Path.join(System.tmp_dir!(), "lyn_computed_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ui/pages"))

    on_exit(fn ->
      State.reset_all()
      File.rm_rf!(dir)
    end)

    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "Computed.Ui"}, "navigation": "ssr"}))

    File.write!(Path.join(dir, "ui/pages/index.lynx"), """
    def Index(start :: integer \\\\ 0) do
      count = state(start)
      level = state("low")
      level = if count > 2, do: "high", else: level
      label = state("")
      label = level <> "!"
      <main><b>{level}</b><i>{label}</i><button onClick={fn -> count = count + 1 end}>{count}</button></main>
    end
    """)

    t = dir |> Project.from_dir() |> App.new() |> AppTester.new()
    html = fn path -> t |> AppTester.get(path) |> TestResponse.assert_ok!() |> TestResponse.body() end
    assert html.("/?start=3") =~ ~r/high.*high!/s

    page = Path.join(dir, "page.html")
    File.write!(page, html.("/?start=1"))
    steps = ["text b", "text i", "click button 0", "text b", "click button 0", "text b", "text i"]
    {out, 0} = System.cmd(@node, [Path.join(__DIR__, "js/drive_page.mjs"), page | steps])
    assert JSON.decode!(out) == %{"errors" => [], "texts" => [["low"], ["low!"], ["low"], ["high"], ["high!"]]}
  end
end
