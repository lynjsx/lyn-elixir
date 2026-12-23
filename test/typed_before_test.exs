defmodule Lyn.TypedBeforeTest do
  @moduledoc """
  What a visitor typed or chose in a served page before its scripts ran: it stays when the server wrote the input for the
  state's value. The page is run by js/typed-before.js, in the small DOM of js/fake-dom.js and, where it is installed, in
  jsdom, which has a browser's own rules for inputs.
  """
  use ExUnit.Case, async: false

  alias Lyn.Http.{App, Request}
  alias Lyn.Project
  alias Lyn.Test.DevApp

  # Each input in a block by itself (IN: keep) and in one within another condition (copy)
  @fields """
  <input id="IN-text" value={text} onInput={fn ev -> text = ev.target.value end}/>
  <input id="IN-search" type="search" value={text}/>
  <input id="IN-email" type="email" value={mail}/>
  <input id="IN-number" type="number" value={num} onInput={fn ev -> num = String.to_integer(ev.target.value) end}/>
  <input id="IN-range" type="range" value={num}/>
  <input id="IN-date" type="date" value={day}/>
  <input id="IN-null" value={none}/>
  <input id="IN-false" value={no}/>
  <input id="IN-zero" value={zero}/>
  <input id="IN-true" value={yes}/>
  <input id="IN-free" type="range"/>
  <input id="IN-hidden" type="hidden" value={text}/>
  <input id="IN-file" type="file"/>
  <input id="IN-on" type="checkbox" value={text} checked={yes} onChange={fn ev -> yes = ev.target.checked end}/>
  <input id="IN-off" type="checkbox" value={none} checked={no}/>
  <input id="IN-left" type="checkbox" checked={yes}/>
  <input id="IN-alone" type="radio" value={none} checked={yes}/>
  <input id="IN-a" type="radio" name="IN" value="a" checked={pick == "a"}/>
  <input id="IN-b" type="radio" name="IN" value="b" checked={pick == "b"}/>
  <input id="IN-c" type="radio" name="IN" value="c" checked={pick == "c"}/>
  """

  @page """
  def Index() do
    n = state(0)
    open = state(true)
    text = state("saved")
    mail = state("saved@example.com")
    num = state(5)
    day = state("2026-01-02")
    none = state(nil)
    no = state(false)
    zero = state(0)
    yes = state(true)
    pick = state("a")
    rows = state([1, 2, 3])
    <form>
      <p id="n">{n}</p>
      <div>{if open, do: <section>{n}KEEP<input id="both-keep" type="radio" name="both" checked={pick == "b"}/></section>}</div>
      <div>{if open, do: <section><b>x</b><i>{n}</i>{if n >= 0, do: <u>COPY<input id="both-copy" type="radio" name="both" checked={pick == "a"}/></u>}</section>}</div>
      <ul>{for r <- rows, do: <li key={r}><b>{n}</b>{if r > 0, do: <u><input id={"row-" <> to_string(r)} type="radio" name="row" checked={r == zero + 1}/></u>}</li>}</ul>
    </form>
  end
  """

  # The served page, with the runtime's scripts in it instead of their addresses
  defp served(source) do
    app = %{"lyn.json" => ~s({"navigation": "mpa", "sources": {"ui": "Tb.Ui"}}), "ui/pages/index.lynx" => source} |> DevApp.folder() |> Project.from_dir() |> App.new()
    get = fn address -> App.handle(app, Request.new(uri: address, raw_peer: "192.0.2.7")) end
    assert %{status: 200, body: body} = get.("/")

    Regex.replace(~r/<script\b[^>]*\ssrc="([^"]*)"[^>]*><\/script>/, to_string(body), fn _, address ->
      assert %{status: 200, body: script} = address |> String.replace("&amp;", "&") |> get.()
      "<script>" <> String.replace(to_string(script), "</script", "<\\/script") <> "</script>"
    end)
  end

  test "it stays in every kind of input, and the next render shows the state" do
    page = @page |> String.replace("KEEP", String.replace(@fields, "IN", "keep")) |> String.replace("COPY", String.replace(@fields, "IN", "copy")) |> served()
    assert page =~ ~s(<input id="keep-text" value="saved")
    file = Path.join(DevApp.folder(), "page.html")
    File.write!(file, page)
    js = Path.expand("js/typed-before.js", __DIR__)
    doms = if File.dir?(Path.expand("../node_modules/jsdom", __DIR__)), do: ["fake", "jsdom"], else: ["fake"]
    # (the CI job with Node's packages says so)
    if System.get_env("LYN_TEST_JSDOM"), do: assert("jsdom" in doms)

    for dom <- doms, name <- ~w(inputs untouched typed reported chosen anotherState anotherChoice chosenFile) do
      assert {dom, name, {name <> ": ok\n", 0}} == {dom, name, System.cmd(System.find_executable("node"), [js, file, name, dom], stderr_to_stdout: true)}
    end
  end

  test "a textarea has its whole text, also a first line break, and never markup" do
    page =
      served("""
      def Index() do
        lines = "\\nsecond line"
        yes = true
        no = false
        raw = "</textarea><b>&"
        n = 7
        <form>
          <textarea id="a" value={lines}></textarea>
          <textarea id="b" value={yes}></textarea>
          <textarea id="c" value={no}></textarea>
          <textarea id="d" value={raw}></textarea>
          <textarea id="e" value={n}></textarea>
          <textarea id="f">{lines}</textarea>
          <textarea id="g" value="one"></textarea>
          <textarea id="h" value={"\\r\\nx"}></textarea>
          <textarea id="i" value={nil}></textarea>
          <textarea id="j" value={Lyn.Runtime.RawHtml.new("<i>")}></textarea>
          <p>{lines}</p>
        </form>
      end
      """)

    texts = for [_, id, text] <- Regex.scan(~r/<textarea id="(\w)"[^>]*>(.*?)<\/textarea>/s, page), into: %{}, do: {id, text}

    assert texts == %{
             "a" => "\n\nsecond line",
             "b" => "1",
             "c" => "",
             "d" => "&lt;/textarea&gt;&lt;b&gt;&amp;",
             "e" => "7",
             "f" => "\n\nsecond line",
             "g" => "one",
             "h" => "\n\r\nx",
             "i" => "",
             "j" => "&lt;i&gt;"
           }

    assert page =~ "<p>\nsecond line</p>"
  end
end
