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
end
