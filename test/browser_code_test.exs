defmodule Lyn.BrowserCodeTest do
  @moduledoc """
  What a .lynx file may say and what it may not: the code that the server runs keeps the texts as they were written, and
  what the browser can't do is an error with its line and a way out. What the browser does is in conditions_test.exs.
  """
  use ExUnit.Case, async: false

  alias Lyn.Compiler.{CompileError, FileCompiler}
  alias Lyn.Runtime.{ComponentRegistry, ServerRegistry}
  alias Lyn.State

  setup do
    reset = fn ->
      State.reset_request_state()
      ComponentRegistry.reset()
      ServerRegistry.reset()
    end

    reset.()
    on_exit(reset)
  end

  defp render(src, name, props) do
    FileCompiler.compile_and_load!(src, file: "t.lynx", namespace: "Bc")
    ComponentRegistry.render("Bc.#{name}", props).html
  end

  defp wrong(src) do
    FileCompiler.compile_source(src, file: "t.lynx", namespace: "Bc")
    :compiled
  rescue
    e in CompileError -> {e.line, e.message}
  end

  test "a text with a value in it keeps its backslashes, and what looks like a value but isn't one" do
    src = ~S'''
    @doc "Not \#{System.halt()} but text"
    def path(name \\ "c\\n") do
      "C:\\new\\#{name} \#{name} \"q\" \\"
    end

    def Texts(n) do
      long = """
      d\\d "#{n}" \#{n}
      """
      <p title={"a\\b #{n}"}>{"\\#{n}\\#{"x\\#{n}"}"}|{long}|{~s(s\\#{n})}|{path("t")}|{path()}|{to_string(:"k\\#{n}")}</p>
    end
    '''

    html = render(src, "Texts", %{"n" => 1})
    assert html == ~S(<p title="a\b 1">\1\x\1|d\d &quot;1&quot; #{n}) <> "\n" <> ~S(|s\1|C:\new\t #{name} &quot;q&quot; \|C:\new\c\n #{name} &quot;q&quot; \|k\1</p>)
  end

  test "a text with a value in it can hold characters that Elixir only takes as numbers" do
    src = ~S'''
    def Odd(n) do
      <p>{"\u202A#{n}\u2028\u2069"}|{"\r\n\t\0#{n}\e\""}</p>
    end
    '''

    assert render(src, "Odd", %{"n" => 1}) == "<p>\u202A1\u2028\u2069|\r\n\t\0" <> "1\e&quot;</p>"
  end

  defp component(body), do: "def C(rows, user) do\n  n = state(1)\n#{body}\nend\n"

  test "what the browser can't do is refused at its line" do
    for {body, line, message} <- [
          {"  s = %{n: n}\n  <p>{case s do\n    %URI{path: p} -> p\n  end}</p>", 5, "can't match a struct"},
          {"  <p>{case n do\n    1.0 = x when x > 0 -> x\n    <<a, _::binary>> -> a\n  end}</p>", nil, "can't match the pattern"},
          {"  <p>{if n > 0, do: (x = n + 1)}</p>", 3, "assign x = n + 1 on a line of its own"},
          {"  <p>{try do\n    n\n  rescue\n    _ -> 0\n  end}</p>", 3, "can't run try. Compute it in a server function"},
          {"  <p>{~s(a \#{n})}</p>", 3, "a sigil with an interpolation"},
          {"  <p>{n |> 5}</p>", 3, "can't pipe into 5"},
          {"  <p>{File.read!(\"\#{n}\")}</p>", 3, "can't run File.read!/1. Compute it in a server function"},
          {"  <p>{Enum.zip([n], [1])}</p>", 3, "can't run Enum.zip/2"},
          {"  <p>{inspect(n)}</p>", 3, "can't run inspect/1"},
          {"  <p>{for x <- [1], into: %{}, do: {x, n}}</p>", 3, "a for with into:"},
          {"  <p>{<<n, 1>>}</p>", 3, "binary syntax"},
          {"  if n > 0 do\n    m = state(1)\n  end\n  <p>{n}</p>", 4, "state() has to be a statement of its own"},
          {"  if n > 0 do\n    user = 1\n  end\n  <p>{user}</p>", 4, "in Elixir a branch gives a value"},
          {"  if n > 0, do: Page.status(404)\n  <p>{n}</p>", 3, "can't follow state. Decide it from props"},
          {"  Enum.each([n], fn _ -> Page.title(\"\#{n}\") end)\n  <p>{n}</p>", 3, "can be inside if, unless, cond and case"},
          {"  <button onClick={fn -> try do n = 2 catch _ -> n = 3 end end}>{n}</button>", 3, "can have rescue and after, not catch"},
          {"  <button onClick={fn -> try do n = 2 rescue ArithmeticError -> n = 3; _ -> n = 4 end end}>{n}</button>", 3, "can tell RpcError from other errors, but not ArithmeticError"},
          {"  <p>{secret(n)}</p>\nend\ndefp secret(x) do\n  x", 3, "secret() is private (defp)"}
        ] do
      found = wrong(component(body))
      assert {body, found} != {body, :compiled}
      {at, text} = found
      assert text =~ message, "#{body}\n#{text}"
      if line, do: assert({body, line} == {body, at})
    end
  end

  test "markup that can't be right is refused at its line" do
    for {markup, message} <- [
          {"<p", "Unterminated opening tag <p>"},
          {"<p {x}>a</p>", "Unexpected '{' in attributes of <p>"},
          {"<p {...x}>a</p>", "Spread attributes"},
          {"<p a=\"1\" a=\"2\">a</p>", "Duplicate attribute 'a' on <p>"},
          {"<p !a>b</p>", "Unexpected character \"!\" in <p>"},
          {"<p a={}>b</p>", "Empty expression in attribute 'a'"},
          {"<p a={# it's nothing\n}>b</p>", "Empty expression in attribute 'a'"},
          {"<p a={/* nothing */}>b</p>", "Empty expression in attribute 'a'"},
          {"<p a=b>c</p>", "must be quoted or wrapped in {...}"},
          {"<p a=\"b>c</p>", "Unterminated string literal in attribute 'a'"},
          {"<p>a", "Unclosed JSX element <p>"},
          {"<>a", "Unclosed JSX element <>"},
          {"<p>a</p x>", "Malformed closing tag </p>"},
          {"<p>a</b>", "expected </p>, got </b>"},
          {"<p><>a</p></>", "expected </>, got </p>"},
          {"<p>{a</p>", "Unterminated '{...}' JSX expression"},
          {"<style>p { color", "Unclosed <style> element"},
          {"<iframe srcdoc={a} />", "Dynamic srcdoc={...} is forbidden"},
          {"<b onclick={a}>x</b>", "use camelCase 'onClick={...}'"},
          {"<b html={a}>x</b>", "cannot have both html={...} and child elements"}
        ] do
      assert {line, text} = wrong("def A(a) do\n  #{markup}\nend\n"), markup
      # (what never ends is found at the end)
      assert line == 2 or (text =~ ~r"Unterminated|Unclosed" and line == 4), "#{markup}: #{line} #{text}"
      assert text =~ message, "#{markup}: #{text}"
    end
  end

  test "markup keeps texts, quotes, braces and comments" do
    src = ~S'''
    # A comment with <b> and it's fine
    def Tag(text, flag, children) do
      <i class={if flag, do: "on"}>{text}{children}</i>
    end

    def Page(n) do
      quote_ = 'it''s'
      c = ?<
      re = Regex.match?(~r{^<b\{1\}>$}, "x")
      up = ~w<a b>
      _ = {quote_, c, re, up}
      <main data-a='single "x"' hidden>
        {/* gone, and "it's {fine */}
        {# gone, and it's fine
        }
        {# gone
          # as well
        }
        <style>{"p"} &lbrace; &gt; .a &rbrace; </style>
        <Tag text="&lt;1&gt; &amp;" flag />
        <Tag key={n} text={"}{"} flag={false}><b>{%{"a" => "}"}["a"]}</b> text &copy; x</Tag>
        <>{for x <- up do
          <u key={x}>{x}</u>
        end}</>
        <br/><input value="a" disabled={n > 5} checked={true} />
        {if n > 0 do
          <s>{?a}</s>
        end}
      </main>
    end
    '''

    html = render(String.replace(src, "'it''s'", "~c'its'"), "Page", %{"n" => 1})
    assert html =~ ~s(<main data-a="single &quot;x&quot;" hidden>)
    refute html =~ "gone"
    assert html =~ ~s(<i class="on">&lt;1&gt; &amp;</i>)
    assert html =~ ~r/<i>\}\{<b>\}<\/b> text © x<\/i>/
    assert html =~ "<u>a</u><u>b</u>"
    assert html =~ ~r/<br>|<br ?\/>/
    assert html =~ ~r/<input value="a" checked ?\/?>/
    assert html =~ "<s>97</s>"
  end

  test "attributes of functions and components, however they are given" do
    src = ~S'''
    @rate_limit max: 3, decay_seconds: 5, by: :name
    @rate_limit 9, 10
    @rate_limit 1, 2, key: "k"
    @rate_limit
    @auth ability: "edit", redirect: "/in"
    @middleware [String, Enum]
    @middleware List
    @permission "cards.view", label: "See cards", enforce: false
    @permission "cards.edit"
    @route "/api/x", method: :post
    def save(name :: string, age :: int | nil, any :: %{}), do: {name, age, any}

    @auth
    @route "/y"
    def Y(a :: nil | string, {b, c}) do
      <p>{a}</p>
    end

    @auth "see"
    def z(), do: 1
    '''

    unit = FileCompiler.compile_source(String.replace(src, ", {b, c}", ""), file: "t.lynx", namespace: "Bc")
    save = Enum.find(unit.server_functions ++ unit.endpoints, &(&1.name == "save"))
    assert Enum.map(save.rate_limits, &{&1.max, &1.decay, &1.by, &1.key}) == [{3, 5, :name, nil}, {9, 10, nil, nil}, {1, 2, nil, "k"}, {60, 60, nil, nil}]
    assert save.auth == %{ability: "edit", redirect: "/in"}
    assert save.middlewares == [String, Enum, List]
    assert [%{key: "cards.view", label: "See cards", enforce: false}, %{key: "cards.edit", label: "", enforce: true}] = save.permissions
    assert {save.route, save.method} == {"/api/x", "POST"}
    assert Enum.map(save.params, &{&1.name, &1.type, &1.nullable}) == [{"name", :string, false}, {"age", :int, true}, {"any", :any, true}]
    assert %{route: "/y", auth: %{ability: nil}, params: [%{type: :string, nullable: true}]} = Enum.find(unit.components, &(&1.name == "Y"))
    assert Enum.find(unit.server_functions, &(&1.name == "z")).auth.ability == "see"
  end

  test "the browser gets JSON only: what isn't is refused by name, and the rest is safe in a page" do
    src = "def S(v) do\n  a = state(v)\n  <p>{length(List.wrap(a))}</p>\nend\n"
    deep = Enum.reduce(1..70, [], fn _, l -> [l] end)

    for {value, why} <- [{fn -> 1 end, "closures"}, {Lyn.Runtime.RawHtml.new("<b>"), "RawHtml"}, {deep, "nesting depth"}, {self(), "non-JSON"}, {%{"a" => [{1, 2}]}, "non-JSON"}] do
      assert_raise ArgumentError, ~r/state 'a'.*#{why}/, fn -> render(src, "S", %{"v" => value}) end
    end

    html = render(src, "S", %{"v" => ["</script>'&\u2028", <<"a", 255, "b">>, <<"c", 0xE2, 0x80>>, :atom, %{k: 1.5}]})
    [_, json] = Regex.run(~r/data-pe-state="[^"]*">(.*)<\/script>/s, html)
    refute json =~ "<"
    assert JSON.decode!(json)["state"]["a"] == ["</script>'&\u2028", "a\uFFFDb", "c\uFFFD", "atom", %{"k" => 1.5}]
  end
end
