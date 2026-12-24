defmodule Lyn.LspHostCheckTest do
  @moduledoc "`lynx lsp` reports what the Elixir compiler says about the code a `.lynx` file compiles to, at the file's lines."
  # (it compiles and loads modules)
  use ExUnit.Case, async: false

  alias Lyn.Lsp.{HostCheck, Server}

  @page """
  defmodule HostCheckDemo.Ui.Pages.Index do
    def Index() do
      name = "Ana"
      text = HostCheckDemo.Ui.Lib.Text.greet(name)
      <p>{text}</p>
    end
  end
  """

  @text """
  defmodule HostCheckDemo.Ui.Lib.Text do
    def greet(name) do
      "Hello, " <> name
    end
  end
  """

  # An app whose page calls a function of another file
  setup do
    root = Path.join(System.tmp_dir!(), "lyn_lsp_host_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "ui/pages"))
    File.mkdir_p!(Path.join(root, "ui/lib"))
    File.write!(Path.join(root, "lyn.json"), ~s({"sources": {"ui": "HostCheckDemo.Ui"}}))
    File.write!(Path.join(root, "ui/pages/index.lynx"), @page)
    File.write!(Path.join(root, "ui/lib/text.lynx"), @text)
    on_exit(fn -> File.rm_rf!(root) end)
    %{page: Path.join(root, "ui/pages/index.lynx"), root: root}
  end

  defp check(path, text), do: path |> HostCheck.diagnostics(text) |> elem(0)
  defp lines(found, severity), do: for(d <- found, d["severity"] == severity, do: d["range"]["start"]["line"])

  test "an undefined variable is an error at its line, and the clean page has nothing", %{page: page} do
    assert check(page, @page) == []

    found = check(page, String.replace(@page, "greet(name)", "greet(nosuchvar)"))
    assert lines(found, 1) == [3]
    [error] = for d <- found, d["severity"] == 1, do: d
    assert error["message"] == ~s(undefined variable "nosuchvar")
    assert error["range"]["start"]["character"] == 43
    assert error["range"]["end"]["character"] == 52
    # (and name is unused now: a warning stays a warning)
    assert lines(found, 2) == [2]
  end

  test "a trailing + is an error at the line the compiler reads it on", %{page: page} do
    found = check(page, String.replace(@page, ~s(name = "Ana"\n), ~s(name = "Ana" +\n)))
    # (Elixir reads on: `name = "Ana" + text = greet(name)`, a match with + in it)
    assert lines(found, 1) == [3, 3]
    assert Enum.any?(found, &(&1["message"] =~ "inside a match"))

    found = check(page, String.replace(@page, "    <p>{text}</p>", "    total = text <>\n    <p>{total}</p>"))
    assert lines(found, 1) == [5]
    assert Enum.any?(found, &(&1["message"] == ~s(undefined variable "total")))
  end

  test "functions of the app's other files are there; a misspelt one is reported", %{page: page} do
    assert check(page, @page) == []
    found = check(page, String.replace(@page, "Text.greet(", "Text.gret("))
    assert [%{"severity" => 2, "message" => message, "range" => %{"start" => %{"line" => 3}}}] = found
    assert message =~ "HostCheckDemo.Ui.Lib.Text.gret/1 is undefined or private"
  end

  test "a file that Lyn's compiler rejects gets nothing more, nor does a file outside an app" do
    assert check("/nowhere/bad.lynx", "def Bad( do\n") == []
    assert check("/nowhere/card.lynx", "def Card(title) do\n  <h2>{title}</h2>\nend\n") == []
    assert lines(check("/nowhere/card.lynx", "def Card(title) do\n  <h2>{titel}</h2>\nend\n"), 1) == [1]
  end

  # (every file of every example is compiled)
  @tag timeout: 600_000
  test "the example apps, the UI kit and the test fixtures have no findings" do
    files =
      (Path.wildcard("examples/**/*.lynx") ++ Path.wildcard("priv/**/*.lynx") ++ Path.wildcard("test/fixtures/**/*.lynx"))
      |> Enum.reject(&String.contains?(&1, ".lyn-cache"))

    assert length(files) > 50

    Enum.reduce(files, %{}, fn file, loaded ->
      {found, loaded} = HostCheck.diagnostics(file, File.read!(file), loaded)
      assert {file, found} == {file, []}
      loaded
    end)
  end

  test "the server publishes Lyn's diagnostics at once and the compiler's after them", %{page: page} do
    me = self()
    {:ok, checker} = HostCheck.start_link(&send(me, {:out, &1}), delay: 10)
    state = %{docs: %{}, shutdown: false, exit: false, checker: checker}
    uri = "file://" <> page
    open = %{"jsonrpc" => "2.0", "method" => "textDocument/didOpen", "params" => %{"textDocument" => %{"uri" => uri, "text" => String.replace(@page, "greet(name)", "greet(nosuchvar)")}}}

    assert {[], state} = Server.handle_message(open, state)
    assert_receive {:out, %{"params" => %{"uri" => ^uri, "diagnostics" => []}}}, 5_000
    assert_receive {:out, %{"params" => %{"uri" => ^uri, "diagnostics" => found}}}, 30_000
    assert lines(found, 1) == [3]

    fixed = %{"jsonrpc" => "2.0", "method" => "textDocument/didChange", "params" => %{"textDocument" => %{"uri" => uri}, "contentChanges" => [%{"text" => @page}]}}
    assert {[], _} = Server.handle_message(fixed, state)
    # (what the compiler said, until it has looked again)
    assert_receive {:out, %{"params" => %{"diagnostics" => [_ | _]}}}, 5_000
    assert_receive {:out, %{"params" => %{"diagnostics" => []}}}, 30_000
    HostCheck.flush(checker)

    # Lyn's own error replaces the compiler's at once
    broken = put_in(fixed, ["params", "contentChanges"], [%{"text" => "def Index() do\n  <p>x</b>\nend\n"}])
    assert {[], _} = Server.handle_message(broken, state)
    assert_receive {:out, %{"params" => %{"diagnostics" => [%{"source" => "lyn-elixir"}]}}}, 5_000
    HostCheck.flush(checker)
    refute_received {:out, _}
  end

  test "text in any script and Windows line ends give the place the editor counts", %{page: page} do
    # (editors count UTF-16 units: the thumb is two)
    text = String.replace(@page, "text = HostCheckDemo.Ui.Lib.Text.greet(name)", ~s[text = "Zoë — 👍" <> nosuchvar])
    [error] = for d <- check(page, text), d["severity"] == 1, do: d
    at = length(String.to_charlist(~s(    text = "Zoë — )) ++ [0xD83D, 0xDC4D] ++ String.to_charlist(~s(" <> )))
    assert error["range"]["start"] == %{"line" => 3, "character" => at}
    assert error["range"]["end"] == %{"line" => 3, "character" => at + 9}

    crlf = String.replace(String.replace(@page, "greet(name)", "greet(nosuchvar)"), "\n", "\r\n")
    assert lines(check(page, crlf), 1) == [3]
    assert check(page, String.replace(@page, "\n", "\r\n")) == []
  end

  test "a long page: the line is the one in the file", %{page: page} do
    filler = for i <- 1..3000, into: "", do: "    _ = #{i}\n"
    text = @page |> String.replace("    text =", filler <> "    text =") |> String.replace("greet(name)", "greet(nosuchvar)")
    assert lines(check(page, text), 1) == [3003]
  end

  test "an app whose lyn.json can't be read gets nothing more (lynx check reports it), and the checker goes on", %{page: page, root: root} do
    me = self()
    {:ok, checker} = HostCheck.start_link(&send(me, {:out, &1}), delay: 0)
    uri = "file://" <> page
    File.write!(Path.join(root, "lyn.json"), "{")

    # (the crash of the check is logged)
    ExUnit.CaptureLog.capture_log(fn ->
      said =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          HostCheck.changed(checker, uri, String.replace(@page, "greet(name)", "greet(nosuchvar)"), [], 0)
          assert_receive {:out, %{"params" => %{"diagnostics" => []}}}, 5_000
          HostCheck.flush(checker)
        end)

      assert said =~ "with the Elixir compiler failed"
    end)

    refute_received {:out, _}
    File.write!(Path.join(root, "lyn.json"), ~s({"sources": {"ui": "HostCheckDemo.Ui"}}))
    HostCheck.changed(checker, uri, String.replace(@page, "greet(name)", "greet(nosuchvar)"), [], 0)
    assert_receive {:out, %{"params" => %{"diagnostics" => []}}}, 5_000
    assert_receive {:out, %{"params" => %{"diagnostics" => [_ | _]}}}, 30_000
  end

  test "a check that takes too long is stopped, and the next one runs", %{page: page} do
    me = self()
    {:ok, checker} = HostCheck.start_link(&send(me, {:out, &1}), delay: 0, timeout: 1)
    uri = "file://" <> page

    log =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        HostCheck.changed(checker, uri, String.replace(@page, "greet(name)", "greet(nosuchvar)"), [])
        assert_receive {:out, %{"params" => %{"diagnostics" => []}}}, 5_000
        HostCheck.flush(checker)
      end)

    assert log =~ "took longer than"
    refute_received {:out, _}
  end

  test "a check that takes too long ends with everything it started", %{page: page} do
    me = self()
    {:ok, checker} = HostCheck.start_link(&send(me, {:out, &1}), delay: 0)
    long = String.replace(@page, "    text =", String.duplicate("    _ = 1\n", 20_000) <> "    text =")
    # (Elixir also starts small helpers, which end by themselves: the one that compiles holds megabytes)
    started_by = fn task ->
      for pid <- Process.list(),
          Process.info(pid, :parent) == {:parent, task},
          {:total_heap_size, words} when words > 1_000_000 <- [Process.info(pid, :total_heap_size)],
          do: pid
    end

    said =
      ExUnit.CaptureIO.capture_io(:stderr, fn ->
        HostCheck.changed(checker, "file://" <> page, long, [])
        wait_until(fn -> :sys.get_state(checker).running != nil end)
        {ref, _, _, task, _} = :sys.get_state(checker).running
        # (Elixir compiles in a process that the check starts. Its time is up while that one works)
        wait_until(fn -> with [pid | _] <- started_by.(task), do: send(me, {:compiling, pid}), else: (_ -> nil) end, 4000)
        assert_received {:compiling, compiling}
        for pid <- [task, compiling], do: Process.monitor(pid)
        send(checker, {:kill, ref})
        HostCheck.flush(checker)
        send(me, {:stopped, task, compiling})
      end)

    assert said =~ "the Elixir compiler took longer than 30s"
    assert_received {:stopped, task, compiling}
    assert_receive {:DOWN, _, _, ^task, :killed}, 10_000
    # (Now and then it finds the tables of the stopped check gone before it is stopped itself: an end, too)
    assert_receive {:DOWN, _, _, ^compiling, reason}, 10_000
    assert reason == :killed or match?({:error, :badarg, _stack, _}, reason)

    HostCheck.changed(checker, "file://" <> page, String.replace(@page, "greet(name)", "greet(nosuchvar)"), [])
    HostCheck.flush(checker)
    assert_receive {:out, %{"params" => %{"diagnostics" => [%{"message" => ~s(undefined variable "nosuchvar")} | _]}}}
  end

  test "a result for an older text is dropped; a close clears the file and drops its check", %{page: page} do
    me = self()
    {:ok, checker} = HostCheck.start_link(&send(me, {:out, &1}), delay: 0)
    uri = "file://" <> page
    undefined = String.replace(@page, "greet(name)", "greet(nosuchvar)")

    # a newer text comes while the first one is checked: only the newer one's findings come. (A long text, so that its
    # check is still running when the next one comes)
    long = String.replace(undefined, "    text =", String.duplicate("    _ = 1\n", 20_000) <> "    text =")
    HostCheck.changed(checker, uri, long, [])
    wait_until(fn -> :sys.get_state(checker).running != nil end)
    HostCheck.changed(checker, uri, String.replace(@page, "greet(name)", "greet(other)"), [])
    HostCheck.flush(checker)
    assert_receive {:out, %{"params" => %{"diagnostics" => []}}}
    assert_receive {:out, %{"params" => %{"diagnostics" => []}}}
    assert_receive {:out, %{"params" => %{"diagnostics" => [found | _]}}}
    assert found["message"] == ~s(undefined variable "other")
    refute_received {:out, _}

    # (a change and another one before it is checked: one check)
    HostCheck.changed(checker, uri, undefined, [], 200)
    HostCheck.changed(checker, uri, undefined, [], 0)
    HostCheck.flush(checker)
    assert_receive {:out, %{"params" => %{"diagnostics" => [%{"message" => ~s(undefined variable "other")} | _]}}}
    assert_receive {:out, %{"params" => %{"diagnostics" => [%{"message" => ~s(undefined variable "other")} | _]}}}
    assert_receive {:out, %{"params" => %{"diagnostics" => [%{"message" => ~s(undefined variable "nosuchvar")} | _]}}}
    refute_received {:out, _}

    # closed while it is checked, and while it waits for its check: cleared, and nothing after
    HostCheck.changed(checker, uri, String.replace(long, "nosuchvar", "name"), [])
    wait_until(fn -> :sys.get_state(checker).running != nil end)
    HostCheck.closed(checker, uri)
    HostCheck.changed(checker, "file:///nowhere/other.lynx", "def X() do\n  <p>x</p>\nend\n", [], 10_000)
    HostCheck.closed(checker, "file:///nowhere/other.lynx")
    HostCheck.flush(checker)
    assert_receive {:out, %{"params" => %{"uri" => ^uri, "diagnostics" => [_ | _]}}}
    assert_receive {:out, %{"params" => %{"uri" => ^uri, "diagnostics" => []}}}
    assert_receive {:out, %{"params" => %{"uri" => "file:///nowhere/other.lynx", "diagnostics" => []}}}
    assert_receive {:out, %{"params" => %{"uri" => "file:///nowhere/other.lynx", "diagnostics" => []}}}
    refute_received {:out, _}

    # a file that isn't on disk isn't checked; other messages are written in order
    HostCheck.changed(checker, "untitled:Untitled-1", @page, [])
    HostCheck.write(checker, %{"id" => 1})
    send(checker, :something_else)
    # (the time of a text that has a newer one since)
    send(checker, {:due, uri, 0})
    HostCheck.flush(checker)
    assert_receive {:out, %{"params" => %{"uri" => "untitled:Untitled-1"}}}
    assert_receive {:out, %{"id" => 1}}
    refute_received {:out, _}
  end

  test "the server without a checker answers at once, and closing clears the file" do
    state = %{docs: %{}, shutdown: false, exit: false}
    uri = "file:///nowhere/card.lynx"
    open = %{"method" => "textDocument/didOpen", "params" => %{"textDocument" => %{"uri" => uri, "text" => "def Card() do\n  <p>x</b>\nend\n"}}}
    assert {[%{"params" => %{"diagnostics" => [_]}}], state} = Server.handle_message(open, state)
    save = %{"method" => "textDocument/didSave", "params" => %{"textDocument" => %{"uri" => uri}}}
    assert {[%{"params" => %{"diagnostics" => [_]}}], state} = Server.handle_message(save, state)
    close = %{"method" => "textDocument/didClose", "params" => %{"textDocument" => %{"uri" => uri}}}
    assert {[%{"params" => %{"uri" => ^uri, "diagnostics" => []}}], state} = Server.handle_message(close, state)
    assert state.docs == %{}
  end

  test "hover, definitions, methods it doesn't know, and frames it can't read" do
    state = %{docs: %{}, shutdown: false, exit: false}
    uri = "untitled:Untitled-1"
    text = "def shout(s) do\n  s\nend\n\ndef Card() do\n  t = shout(\"x\")\n  <p>{t}</p>\nend\n"
    assert {[], state} = Server.handle_message(%{"method" => "initialized"}, state)
    assert {[_], state} = Server.handle_message(%{"method" => "textDocument/didOpen", "params" => %{"textDocument" => %{"uri" => uri, "text" => text}}}, state)
    ask = fn method, params -> Server.handle_message(%{"id" => 7, "method" => method, "params" => Map.put(params, "textDocument", %{"uri" => uri})}, state) end
    assert {[%{"result" => nil}], _} = ask.("textDocument/hover", %{})
    assert {[%{"result" => %{"range" => %{"start" => %{"line" => 0}}}}], _} = ask.("textDocument/definition", %{"position" => %{"line" => 5, "character" => 7}})
    assert {[%{"result" => nil}], _} = ask.("textDocument/definition", %{"position" => %{"line" => 3, "character" => 0}})
    assert {[%{"error" => %{"code" => -32601}}], _} = ask.("textDocument/rename", %{})
    assert {[], _} = Server.handle_message(%{"method" => "$/cancelRequest"}, state)
    assert Lyn.Lsp.Analyzer.uri_to_path(uri) == uri

    # (a header it doesn't need; a body shorter than it says)
    {0, out} = stdio("Content-Type: x\r\n" <> Server.frame(%{"jsonrpc" => "2.0", "id" => 1, "method" => "shutdown"}) <> "Content-Length: 50\r\n\r\n{}")
    assert [%{"id" => 1}] = frames(out)
    assert {0, ""} = stdio("Content-Length: 0\r\n\r\n")
  end

  test "over standard input and output: the compiler's findings come after Lyn's, and the end of input ends it", %{page: page} do
    uri = "file://" <> page
    text = String.replace(@page, ~s("Ana"), ~s("Zoë — 👍")) |> String.replace("greet(name)", "greet(nosuchvar)")

    messages = [
      %{"jsonrpc" => "2.0", "id" => 1, "method" => "initialize", "params" => %{}},
      %{"jsonrpc" => "2.0", "method" => "textDocument/didOpen", "params" => %{"textDocument" => %{"uri" => uri, "text" => text}}},
      %{"jsonrpc" => "2.0", "method" => "textDocument/didSave", "params" => %{"textDocument" => %{"uri" => uri}}},
      %{"jsonrpc" => "2.0", "method" => "textDocument/didClose", "params" => %{"textDocument" => %{"uri" => uri}}},
      %{"jsonrpc" => "2.0", "id" => 2, "method" => "shutdown"}
    ]

    {code, out} = stdio(Enum.map_join(messages, &Server.frame/1) <> "Content-Length: 2\r\n\r\n[]")
    assert code == 0
    frames = frames(out)
    assert for(f <- frames, f["id"], do: f["id"]) == [1, 2]
    published = for f <- frames, f["method"] == "textDocument/publishDiagnostics", do: f["params"]["diagnostics"]
    # (Lyn's twice, then cleared: the check of a file that is closed is dropped)
    assert List.last(published) == []
    assert Enum.any?(frames, &(&1["error"]["code"] == -32700))

    # exit after shutdown: 0; without: 1
    exit = %{"jsonrpc" => "2.0", "method" => "exit"}
    assert {0, _} = stdio(Server.frame(%{"jsonrpc" => "2.0", "id" => 1, "method" => "shutdown"}) <> Server.frame(exit))
    assert {1, ""} = stdio(Server.frame(exit))
  end

  defp wait_until(fun, tries \\ 500) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("never happened")
      true -> Process.sleep(5); wait_until(fun, tries - 1)
    end
  end

  # Runs the server with this as its standard input: its exit code and what it wrote
  defp stdio(input) do
    {:ok, io} = StringIO.open(input, encoding: :latin1)
    me = self()

    {pid, ref} =
      spawn_monitor(fn ->
        Process.group_leader(self(), io)
        send(me, {:code, Server.run_stdio()})
      end)

    code = receive do {:code, c} -> c after 60_000 -> Process.exit(pid, :kill); flunk("no answer") end
    receive do {:DOWN, ^ref, _, _, _} -> :ok end
    {:ok, {_, out}} = StringIO.close(io)
    {code, out}
  end

  defp frames(""), do: []

  defp frames("Content-Length: " <> rest) do
    {length, "\r\n\r\n" <> rest} = Integer.parse(rest)
    <<body::binary-size(^length), rest::binary>> = rest
    [JSON.decode!(body) | frames(rest)]
  end
end
