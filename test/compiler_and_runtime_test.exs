defmodule Lyn.CompilerAndRuntimeTest do
  use ExUnit.Case, async: false

  alias Lyn.Compiler.{ClientEmitter, CompileError, FileCompiler, JsxParser, SourceMap}
  alias Lyn.Context
  alias Lyn.Http.Request
  alias Lyn.Page
  alias Lyn.Runtime.{ComponentContext, ComponentRegistry, Html, ServerRegistry}
  alias Lyn.State

  setup do
    State.reset_request_state()
    ComponentRegistry.reset()
    ServerRegistry.reset()
    Context.reset_all()

    on_exit(fn ->
      State.reset_request_state()
      ComponentRegistry.reset()
      ServerRegistry.reset()
      Context.reset_all()
    end)

    :ok
  end

  describe "JsxParser & H-25 compile-time security rejections" do
    test "parses nested JSX, fragments, components, raw style, and comments" do
      src = """
      def Demo() do
        <>
          <style>.a { color: red; }</style>
          {/* comment */}
          <div class="box" data-ok>Hello</div>
        </>
      end
      """

      {rewritten, nodes} = JsxParser.extract(src, "demo.lynx")
      assert String.contains?(rewritten, "__LYN_JSX_")
      assert map_size(nodes) >= 1
    end

    test "H-25: rejects lowercase event attrs, srcdoc, JSX spread, duplicate attrs, and html + children" do
      for bad <- [
            ~s[def A() do <button onclick={fn -> 1 end}>x</button> end],
            ~s[def A() do <iframe srcdoc={"<b>hi</b>"} /> end],
            ~s[def A() do <div {...props} /> end],
            ~s[def A() do <div class="a" class="b" /> end],
            ~s[def A() do <div html={"<b>x</b>"}>child</div> end]
          ] do
        assert_raise CompileError, fn ->
          JsxParser.extract(bad, "bad.lynx")
        end
      end
    end
  end

  describe "FileCompiler, ClientEmitter, H-24 sendOnly & H-27 JSON escaping" do
    test "compiles static component with 0 bytes JS and interactive island with sendOnly projection" do
      src = """
      def StaticBanner(title) do
        <h1>{title}</h1>
      end

      def Counter(user) do
        secret_server_val = %{"password" => "hunter2", "visible" => "ok"}
        count = state(0)
        <div data-user={user["name"]}>
          <span>{count}</span>
          <span>{secret_server_val["visible"]}</span>
          <button onClick={fn -> count = count + 1 end}>+</button>
        </div>
      end
      """

      unit = FileCompiler.compile_and_load!(src, file: "counter.lynx", namespace: "TestComp")
      static_c = Enum.find(unit.components, &(&1.name == "StaticBanner"))
      island_c = Enum.find(unit.components, &(&1.name == "Counter"))

      refute static_c.interactive
      assert island_c.interactive

      html = ComponentRegistry.render("TestComp.Counter", %{"user" => %{"name" => "Ada", "secret" => "DO_NOT_LEAK"}}).html
      assert String.contains?(html, "data-pe-id=")
      assert String.contains?(html, "Ada")
      refute String.contains?(html, "hunter2")
      refute String.contains?(html, "DO_NOT_LEAK")
    end

    test "H-27: encode_safe_json escapes script breakouts, line separators, and invalid UTF-8" do
      out = ComponentContext.encode_safe_json(%{
        "xss" => "</script><img src=x onerror='alert(1)'>",
        "sep" => <<0xE2, 0x80, 0xA8, 0xE2, 0x80, 0xA9>>,
        "bad" => <<0xFF, 0xFE, "ok">>
      })

      refute String.contains?(out, "</script>")
      assert String.contains?(out, "\\u003c/script\\u003e")
      assert String.contains?(out, "\\u2028\\u2029")
      assert String.valid?(out)
    end

    test "H-26: ClientEmitter emits prototype-safe ex_get and SourceMap produces inline v3 VLQ" do
      js = ClientEmitter.emit_render_expr(~s(obj[key]), %{
        states: MapSet.new(["obj", "key"]),
        derived: %{},
        locals: MapSet.new(),
        calls: %{},
        server_fns: %{},
        pure_helpers: %{},
        components: %{},
        jsx_nodes: %{},
        mode: :render,
        bound: MapSet.new(),
        inlining: MapSet.new()
      })

      assert String.contains?(js, "__pe.php.ex_get")

      dbg = SourceMap.debug_code(SourceMap.mark(2, 2) <> "console.log(1);", "a.js", "def A() do\n  <div/>\nend", "a.lynx")
      assert String.contains?(dbg, "sourceMappingURL=data:application/json;charset=utf-8;base64,")
    end

    test "preserves camelCase event names inside reactive blocks (onDragStart, onDragOver, onDrop, onClick) and DOM property assignments" do
      src = """
      def DragBoard() do
        items = state([%{"id" => 1, "col" => "a"}])
        drag_id = state(0)
        <div>
          {Enum.map(["a", "b"], fn col ->
            <section key={col}
              onDragOver={fn e -> e.preventDefault(); e.dataTransfer.dropEffect = "move" end}
              onDrop={fn e -> e.preventDefault(); drag_id = 0 end}>
              {Enum.map(items, fn it ->
                <article key={it["id"]} draggable="true"
                  onDragStart={fn e -> drag_id = it["id"]; e.dataTransfer.effectAllowed = "move" end}
                  onDragEnd={fn _e -> drag_id = 0 end}>
                  <button onClick={fn -> drag_id = 0 end}>x</button>
                </article>
              end)}
            </section>
          end)}
        </div>
      end
      """

      _unit = FileCompiler.compile_and_load!(src, file: "drag_board.lynx", namespace: "TestDrag")
      c = ComponentRegistry.get("TestDrag.DragBoard")
      assert String.contains?(c.js, ~s("onDragOver":))
      assert String.contains?(c.js, ~s("onDrop":))
      assert String.contains?(c.js, ~s("onDragStart":))
      assert String.contains?(c.js, ~s("onDragEnd":))
      assert String.contains?(c.js, ~s("onClick":))
      refute String.contains?(c.js, ~s("ondrop":))
      refute String.contains?(c.js, ~s("ondragover":))
      assert String.contains?(c.js, ~s(e.dataTransfer.dropEffect = "move"))
      assert String.contains?(c.js, ~s(e.dataTransfer.effectAllowed = "move"))
    end
  end

  describe "Html sanitization, Context policies, Page & ServerRegistry RPC" do
    test "Html blocks javascript:/vbscript:/data:text/html URLs and sanitizes srcset" do
      assert Html.safe_url("javascript:alert(1)") == "about:blank"
      assert Html.safe_url("vbscript:msgbox(1)") == "about:blank"
      assert Html.safe_url("data:text/html,<script>x</script>") == "about:blank"
      assert Html.safe_url("data:image/svg+xml,<svg/>", "src") == "about:blank"
      assert Html.safe_url("data:image/png;base64,iVBORw0=", "src") == "data:image/png;base64,iVBORw0="
      assert Html.safe_url("/safe/path") == "/safe/path"
      assert Html.safe_url("javascript:alert(1) 1x, /ok.png 2x", "srcset") == "about:blank"
      assert Html.safe_url("/a.png 1x, /b.png 2x", "srcset") == "/a.png 1x, /b.png 2x"
    end

    test "Context enforces policies, strict mode, and typo suggestions" do
      Context.define("theme", fn -> "light" end, allow: ["TestComp"])
      assert Context.use_context("theme", nil, "TestComp") == "light"
      Context.set("theme", "dark")
      assert Context.use_context("theme", nil, "TestComp") == "dark"

      Context.strict(true)
      assert_raise Lyn.Runtime.RpcError, ~r/did you mean 'theme'/i, fn ->
        Context.use_context("thme", nil, "TestComp")
      end
    end

    test "Page manages title, meta, head, and redirect" do
      Page.begin("/", fn _, _ -> "/" end)
      Page.title("Hello")
      Page.meta("description", "Desc")
      meta = Page.finish()
      assert meta.title == "Hello"
      assert Enum.any?(meta.head, &String.contains?(&1, "Desc"))

      assert_raise Lyn.Routing.Redirect, fn ->
        Page.redirect("/next", status: 301)
      end
    end

    test "ServerRegistry executes RPC with CSRF check, strict args, and batching" do
      src = """
      def add_nums(a :: integer, b :: integer \\\\ 10) do
        a + b
      end

      def Sum() do
        n = state(0)
        <button onClick={fn -> n = add_nums(n) end}>{n}</button>
      end
      """

      FileCompiler.compile_and_load!(src, file: "rpc_math.lynx", namespace: "MathRpc")

      bad_req = Request.new(method: "POST", path: "/_lyn/rpc", headers: %{"content-type" => "application/json"}, body: JSON.encode!(%{"fn" => "MathRpc.add_nums", "args" => [2, 3]}))
      assert ServerRegistry.handle(bad_req).status == 403

      ok_req = Request.new(method: "POST", path: "/_lyn/rpc", headers: %{"content-type" => "application/json", "x-lyn-rpc" => "1"}, body: JSON.encode!(%{"fn" => "MathRpc.add_nums", "args" => [2, 3]}))
      resp = ServerRegistry.handle(ok_req)
      assert resp.status == 200
      assert JSON.decode!(resp.body)["result"] == 5

      named_req = Request.new(method: "POST", path: "/_lyn/rpc", headers: %{"content-type" => "application/json", "x-lyn-rpc" => "1"}, body: JSON.encode!(%{"fn" => "MathRpc.add_nums", "args" => %{"a" => 7}}))
      assert JSON.decode!(ServerRegistry.handle(named_req).body)["result"] == 17

      batch_req = Request.new(method: "POST", path: "/_lyn/rpc", headers: %{"content-type" => "application/json", "x-lyn-rpc" => "1"}, body: JSON.encode!(%{"batch" => [%{"fn" => "MathRpc.add_nums", "args" => [1, 2]}, %{"fn" => "MathRpc.add_nums", "args" => [4, 5]}]}))
      batch_res = JSON.decode!(ServerRegistry.handle(batch_req).body)
      assert Enum.map(batch_res["results"], & &1["result"]) == [3, 9]

      miss_req = Request.new(method: "POST", path: "/_lyn/rpc", headers: %{"content-type" => "application/json", "x-lyn-rpc" => "1"}, body: JSON.encode!(%{"fn" => "MathRpc.nope", "args" => []}))
      assert ServerRegistry.handle(miss_req).status == 404
    end
  end
end
