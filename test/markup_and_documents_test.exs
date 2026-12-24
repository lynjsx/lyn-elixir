defmodule Lyn.MarkupAndDocumentsTest do
  @moduledoc "What the server writes for elements and their attributes, whole documents of one component, and mails made of components."
  use ExUnit.Case, async: false

  alias Lyn.Compiler.FileCompiler
  alias Lyn.{Permissions, State}
  alias Lyn.Mail.Message
  alias Lyn.Runtime.{ComponentContext, ComponentRegistry, Handler, Html, PageRenderer, RawHtml}
  alias Lyn.Test.DevApp

  setup do
    DevApp.reset()
    on_exit(&DevApp.reset/0)
  end

  defp html(tag, attrs, children \\ []), do: to_string(Html.element(tag, attrs, children))

  test "a name for a character is that character once, between tags and in quotes" do
    src = ~S|def Names() do
  <p title="a &amp; b &amp;lt;">&copy; &amp; &amp;lt; &nope;</p>
end
|
    FileCompiler.compile_and_load!(src, file: "t.lynx", namespace: "Md")
    assert ComponentRegistry.render("Md.Names", %{}).html == ~S(<p title="a &amp; b &amp;lt;">© &amp; &amp;lt; &amp;nope;</p>)
  end

  test "an attribute is written as the browser would write it" do
    for {attrs, written} <- [
          {%{"className" => "a", "key" => "k"}, ~s( class="a")},
          {[{:htmlFor, "f"}], ~s( for="f")},
          {%{hidden: true}, " hidden"},
          {%{hidden: 0}, ""},
          {%{draggable: true}, ~s( draggable="true")},
          {%{draggable: false}, ~s( draggable="false")},
          {%{"aria-label" => "a<b"}, ~s( aria-label="a&lt;b")},
          {%{"data-x" => true}, " data-x"},
          {%{"data-x" => false}, ""},
          {%{"data-x" => nil}, ""},
          {%{"data-x" => 1.5}, ~s( data-x="1.5")},
          {%{class: ["a", nil, false, "b", 0]}, ~s( class="a b")},
          {%{class: %{"on" => true, "off" => false}}, ~s( class="on")},
          {%{class: []}, ""},
          {%{style: %{"color" => "red;}x", "top" => nil, "left" => false}}, ~s( style="color:redx;")},
          {%{style: %{"top" => nil}}, ""},
          {%{"onclick" => "alert(1)"}, ""},
          {%{"srcdoc" => "<b>"}, ""},
          {%{"a b" => "x"}, ""},
          {%{"onClick" => Handler.new("pe-0", "h")}, ""},
          {%{"title" => Handler.new("pe-0", "h")}, ""}
        ] do
      assert {attrs, html("i", attrs)} == {attrs, "<i#{written}></i>"}
    end
  end

  test "an address can't be a script, in whatever way it is written" do
    for {url, attr, safe?} <- [
          {"/a", "href", true}, {"a/b:c", "href", true}, {"", "href", true}, {"HTTPS://x", "href", true}, {"mailto:a@b", "href", true},
          {"javascript:alert(1)", "href", false}, {" java\nscript:alert(1)", "href", false}, {"vbscript:x", "href", false}, {"data:text/html,x", "href", false},
          {"data:image/png;base64,x", "src", true}, {"data:image/png;base64,x", "href", false}, {"data:image/svg+xml,x", "src", false},
          {"a.png 1x, b.png 2x,", "srcset", true}, {"a.png 1x, javascript:x 2x", "srcset", false}
        ] do
      assert {url, Html.safe_url(url, attr)} == {url, if(safe?, do: url, else: "about:blank")}
    end

    assert Html.safe_url(nil) == ""
    assert Html.safe_url(:about) == "about"
    assert html("a", %{href: "javascript:x"}, "go") == ~s(<a href="about:blank">go</a>)
  end

  test "texts, own markup and fields" do
    assert html("p", %{}, ["a<", nil, true, false, 1, RawHtml.new("<b>x</b>"), ["c"]]) == "<p>a&lt;1<b>x</b>c</p>"
    assert to_string(Html.fragment([1, "&"])) == "1&amp;"
    assert for(x <- [nil, true, false, RawHtml.new("<i>"), ["<", 1], "<"], do: Html.text(x)) == ["", "", "", "<i>", "&lt;1", "&lt;"]
    assert for(x <- [true, false, nil, :a, 2], do: Html.escape(x)) == ["true", "false", "", "a", "2"]
    assert html("p", %{html: "<b>"}) == "<p data-pe-html><b></p>"
    assert html("p", %{html: nil}) == "<p data-pe-html></p>"
    assert html("br", %{class: "x"}, "never") == ~s(<br class="x">)
    assert html("style", %{}, RawHtml.new("a{}</STYLE><script>")) == "<style>a{}<\\/style><script></style>"
    assert for(v <- ["\na", true, false, "<"], do: html("textarea", %{value: v})) == ["<textarea>\n\na</textarea>", "<textarea>1</textarea>", "<textarea></textarea>", "<textarea>&lt;</textarea>"]
    options = [Html.element("option", %{value: "a"}), Html.element("option", %{value: "<"}), Html.element("option", %{value: "<", selected: true}), Html.element("option", %{}, "x")]
    assert html("select", %{value: "<"}, options) == ~s(<select><option value="a"></option><option value="&lt;" selected></option><option value="&lt;" selected></option><option>x</option></select>)
  end

  defp load do
    FileCompiler.compile_and_load!(
      ~S'''
      def Counter(start :: integer \\ 1) do
        n = state(start)
        <button onClick={fn -> n = n + 1 end}>{n}</button>
      end

      def Asks() do
        n = state(0)
        <button onClick={fn -> n = if is_allowed("see"), do: n + 1, else: 0 end}>{n}</button>
      end

      def Letter(name) do
        <div><h1>Hi {name}</h1><p>1 &amp; 2<br/>&quot;x&quot;</p><Fine/></div>
      end

      def Fine() do
        <i>end</i>
      end

      @permission "see", fallback: "<!-- no -->"
      def Closed() do
        <i>closed</i>
      end
      ''',
      file: "t.lynx",
      namespace: "Doc"
    )
  end

  test "a document has the scripts that its component needs, inside or by address" do
    load()
    still = PageRenderer.render_document("Doc.Fine", %{}, title: "A < B", lang: "de", head: "<meta name=\"x\">")
    assert still =~ ~s(<html lang="de">)
    assert still =~ "<title>A &lt; B</title>"
    assert still =~ ~s(<meta name="x">)
    assert still =~ "<i>end</i>"
    refute still =~ "<script"

    by_address = PageRenderer.render_document("Doc.Counter", [start: 5], hmr_url: "/_lyn/hmr")
    assert by_address =~ ~r{<script data-lyn-runtime src="/_lyn/lyn\.js\?v=[^"]+"></script>}
    assert by_address =~ "part=nav" and by_address =~ "part=hmr"
    assert by_address =~ ~s(<meta name="lyn-hmr" content="/_lyn/hmr">)
    assert by_address =~ "<script data-lyn-components>"
    assert by_address =~ ~s("state":{"n":5})

    inside = PageRenderer.render_document("Doc.Counter", %{}, inline_runtime: true, hmr_url: "/_lyn/hmr")
    refute inside =~ "<script data-lyn-runtime src"
    assert length(String.split(inside, "<script data-lyn-runtime>")) == 3

    # Only a page whose browser code asks for a permission has the list
    Permissions.define("see")
    refute inside =~ ~s(<meta name="lyn-permissions")
    refute PageRenderer.render_document("Doc.Fine") =~ "lyn-permissions"
    assert PageRenderer.render_document("Doc.Asks") =~ ~s(<meta name="lyn-permissions" content="[]">)
    assert_raise RuntimeError, "Unknown Lyn component <Doc.Nope>", fn -> PageRenderer.render_document("Doc.Nope") end
    assert to_string(ComponentRegistry.render("Doc.Closed")) == "<!-- no -->"
  end

  test "a mail is made of a component, with the same as text beside it" do
    load()
    mail = Message.make() |> Message.from("a@x.example", "") |> Message.to("b@x.example", "Bée") |> Message.subject("Hi") |> Message.component("Doc.Letter", %{"name" => "<Ann> &lt;"})
    assert mail.html =~ "<h1>Hi &lt;Ann&gt; &amp;lt;</h1>"
    assert mail.text == "Hi <Ann> &lt;\n1 & 2\n\"x\"\nend"
    assert Message.component(%{mail | text: "mine"}, "Doc.Fine").text == "mine"

    path = Path.join(System.tmp_dir!(), "lyn_mail_#{System.unique_integer([:positive])}.txt")
    on_exit(fn -> File.rm(path) end)
    File.write!(path, "file")
    mail = mail |> Message.attach(path, nil, "text/plain") |> Message.attach_data(<<0, 1>>, "a/\"b\".bin")
    assert [%{name: _, mime: "text/plain", bytes: "file"}, %{name: "a__b_.bin"}] = mail.attachments
    assert Message.from_map(Message.to_map(mail)) |> Map.take([:to, :subject, :html, :text, :attachments]) == Map.take(mail, [:to, :subject, :html, :text, :attachments])

    %{raw: raw} = Message.to_mime(mail)
    assert raw =~ "From: a@x.example\r\n"
    assert raw =~ "multipart/mixed"
    assert raw =~ Base.encode64("file")
    %{raw: alone} = Message.to_mime(%{mail | text: nil, attachments: []})
    assert alone =~ "Content-Type: text/html; charset=utf-8"
    refute alone =~ "multipart"
    assert_raise ArgumentError, fn -> Message.subject(mail, "a\r\nBcc: x@x.example") end
    assert_raise ArgumentError, fn -> Message.header(mail, "X Y", "1") end
  end

  test "what can't go to the browser is said when the page is made, with its name" do
    ref = ComponentContext.new("pe-0", "Doc.X")
    ComponentRegistry.reset_used()
    deep = Enum.reduce(1..70, 1, fn _, acc -> [acc] end)

    for {value, message} <- [
          {fn -> 1 end, ~r/state 'n' cannot contain closures/},
          {self(), ~r/state 'n' contains non-JSON-serializable value/},
          {deep, ~r/state 'n' exceeds maximum nesting depth/},
          {%{"a" => RawHtml.new("<b>")}, ~r/state 'n' cannot contain Lyn.Runtime.RawHtml in browser state/}
        ] do
      assert_raise ArgumentError, message, fn -> ComponentContext.state(ref, "n", value) end
    end

    ComponentContext.cleanup(ref)
  end

  test "what a component asked the server for is there when the browser asks for the same" do
    ComponentRegistry.reset_used()
    assert ComponentRegistry.current_context() == nil
    assert ComponentRegistry.remember("Doc.now", fn -> 5 end) == 5
    ref = ComponentContext.new("pe-0", "Doc.X")
    State.pput(:lyn_comp_stack, [ref])
    assert ComponentRegistry.remember("Doc.find", fn -> %{"a" => 1} end, [7]) == %{"a" => 1}
    assert ComponentContext.get(ref).calls == %{"Doc.find:[7]" => %{"a" => 1}}
    assert_raise ArgumentError, ~r/server call 'Doc.find' cannot contain/, fn -> ComponentRegistry.remember("Doc.find", fn -> fn -> 1 end end) end
    ComponentContext.cleanup(ref)
    ComponentRegistry.reset_used()
  end

  test "a page that asks for no permission doesn't open the database for the list of them, one that asks does" do
    Lyn.Test.DevApp.reset()

    dir =
      Lyn.Test.DevApp.folder(%{
        "lyn.json" => ~s({"sources": {"ui": "Ask.Ui"}, "pages": "ui/pages"}),
        "ui/pages/index.lynx" => "def Index() do\n  n = state(0)\n  <button onClick={fn -> n = n + 1 end}>{n}</button>\nend\n",
        "ui/pages/asks.lynx" => "def Asks() do\n  n = state(0)\n  <button onClick={fn -> n = if is_allowed(\"see\"), do: n + 1, else: 0 end}>{n}</button>\nend\n"
      })

    app = dir |> Lyn.Project.from_dir() |> Lyn.Http.App.new() |> Lyn.Testing.AppTester.new() |> Lyn.Testing.AppTester.acting_as(%{"id" => 7, "role" => "member"})
    Lyn.Db.connect("sqlite::memory:")
    Permissions.create_user_group("Staff")
    get = fn path -> Lyn.Testing.AppTester.get(app, path) end
    for path <- ["/", "/asks"], do: get.(path)

    assert {plain, []} = with_queries(fn -> get.("/") end)
    refute Lyn.Testing.TestResponse.body(plain) =~ "lyn-permissions"
    assert {asking, [_ | _]} = with_queries(fn -> get.("/asks") end)
    assert Lyn.Testing.TestResponse.body(asking) =~ ~s(<meta name="lyn-permissions")
  end

  # What `run` answers, and the calls of Lyn.Db that read or write (a process can't trace itself)
  defp with_queries(run) do
    test = self()

    tracer =
      spawn(fn ->
        collect = fn collect, calls ->
          receive do
            {:trace, _, :call, {_, name, _}} -> collect.(collect, [name | calls])
            {:trace_delivered, _, _} -> send(test, {:calls, calls})
          end
        end

        collect.(collect, [])
      end)

    for name <- [:select, :select_one, :execute, :exec_raw], do: :erlang.trace_pattern({Lyn.Db, name, :_}, true, [:global])
    :erlang.trace(self(), true, [:call, :set_on_spawn, {:tracer, tracer}])
    answer = run.()
    :erlang.trace(self(), false, [:call, :set_on_spawn])
    :erlang.trace_pattern({Lyn.Db, :_, :_}, false, [:global])
    ref = :erlang.trace_delivered(self())
    receive do: ({:trace_delivered, _, ^ref} = done -> send(tracer, done))
    receive do: ({:calls, calls} -> {answer, calls})
  end
end
