defmodule Lyn.DebuggingTest do
  @moduledoc "Breakpoints in handlers: the source map, the files `lynx new` writes for VS Code, and `lynx serve --reuse`."
  use ExUnit.Case, async: false

  alias Lyn.Compiler.FileCompiler
  alias Lyn.Cli.AppScaffold
  alias Lyn.Dev.Hmr
  alias Lyn.Http.{App, Server}
  alias Lyn.{Project, State}
  alias Lyn.Testing.{AppTester, TestResponse}

  @source """
  def find_secret(x) do
    "SERVER ONLY " <> x
  end

  def Index() do
    count = state(0)
    level = state("low")
    level = if count > 2, do: "high", else: level

    add = fn n ->
      count = count + n
      if count > 4 do
        count = 0
      end
    end

    <main>
      <b>{level}</b>
      <button onClick={fn -> add.(1) end}>{count}</button>
      <button onClick={fn ->
        window.setTimeout(fn ->
          count = 7
        end, 1)
      end}>later</button>
    </main>
  end
  """

  defp dir do
    State.reset_all()
    dir = Path.join(System.tmp_dir!(), "lyn_debug_#{System.unique_integer([:positive])}")

    on_exit(fn ->
      State.reset_all()
      File.rm_rf!(dir)
    end)

    dir
  end

  @digits ~c"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"

  defp vlq(segment) do
    {numbers, _, _} =
      for c <- String.to_charlist(segment), reduce: {[], 0, 0} do
        {out, value, shift} ->
          d = Enum.find_index(@digits, &(&1 == c))
          value = value + Bitwise.bsl(Bitwise.band(d, 31), shift)

          cond do
            Bitwise.band(d, 32) != 0 -> {out, value, shift + 5}
            Bitwise.band(value, 1) == 1 -> {[-Bitwise.bsr(value, 1) | out], 0, 0}
            true -> {[Bitwise.bsr(value, 1) | out], 0, 0}
          end
      end

    Enum.reverse(numbers)
  end

  # [{line of the source, line of code}], and the map
  defp mapped(js) do
    [_, base64] = Regex.run(~r/base64,(\S+)/, js)
    map = base64 |> Base.decode64!() |> JSON.decode!()

    {lines, _} =
      Enum.zip(String.split(map["mappings"], ";"), String.split(js, "\n"))
      |> Enum.flat_map_reduce(0, fn
        {"", _}, line ->
          {[], line}

        {segment, code}, line ->
          assert [0, 0, down, _] = vlq(segment)
          {[{line + down + 1, code}], line + down}
      end)

    {lines, map}
  end

  defp page(dir, source) do
    File.mkdir_p!(Path.join(dir, "ui/pages"))
    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "DebugTest.Ui"}}))
    File.write!(Path.join(dir, "ui/pages/index.lynx"), source)
    Project.from_dir(dir)
  end

  defp components(html), do: Regex.scan(~r/<script data-lyn-components[^>]*>(.*?)<\/script>/s, html, capture: :all_but_first) |> List.flatten()

  test "a handler's statement is on a line of its own that leads to its line in the file" do
    dir = dir()
    html = page(dir, @source) |> App.new() |> App.hot() |> AppTester.new() |> AppTester.get("/") |> TestResponse.assert_ok!() |> TestResponse.body()
    js = html |> components() |> Enum.find(&(&1 =~ "sourceMappingURL"))
    {lines, map} = mapped(js)

    for n <- [11, 12, 13, 19, 21, 22] do
      assert {^n, code} = List.keyfind(lines, n, 0)
      refute code =~ "register"
      refute code =~ "texts:"
      refute code =~ "__lh_add ="
    end

    assert {11, ~s|s["count"] = (s["count"] + n); |} in lines
    assert js =~ "//# sourceURL=lyn:///DebugTest.Ui.Pages.Index.js"
    assert map["sources"] == ["file://" <> Path.join(dir, "ui/pages/index.lynx")]
  end

  test "the map has the text of the handlers, at their lines, and nothing of the rest of the component or the file" do
    [_, literal] = Regex.run(~r/debug_js: (".*"),\n/, FileCompiler.compile_source(@source, file: "/app/a b.lynx").elixir_code)
    {_, map} = literal |> Code.eval_string() |> elem(0) |> mapped()
    assert map["sources"] == ["file:///app/a%20b.lynx"]
    [text] = map["sourcesContent"]
    refute text =~ "SERVER ONLY"
    kept = for {line, n} <- text |> String.split("\n") |> Enum.with_index(1), line != "", do: n
    assert kept == [11, 12, 13, 19, 21, 22]
    assert text |> String.split("\n") |> Enum.at(10) == "    count = count + n"
  end

  test "each component of a page is a script of its own while debugging" do
    dir = dir()

    source = """
    def One() do
      n = state(1)
      <b onClick={fn -> n = 2 end}>{n}</b>
    end

    def Index() do
      n = state(1)
      <main><One /><p onClick={fn -> n = 2 end}>{n}</p></main>
    end
    """

    html = page(dir, source) |> App.new() |> App.hot() |> AppTester.new() |> AppTester.get("/") |> TestResponse.body()
    scripts = html |> components() |> Enum.filter(&(&1 =~ "register"))
    assert length(scripts) == 2
    for js <- scripts, do: assert(length(String.split(js, "sourceMappingURL")) == 2)
  end

  test "without hot reloading there is one script, with no map and no lines of its own" do
    html = page(dir(), @source) |> App.new() |> AppTester.new() |> AppTester.get("/") |> TestResponse.body()
    assert [js] = components(html)
    refute html =~ "sourceMappingURL"
    refute js =~ "\x01"
    assert js =~ ~s|const __lh_add = (s, p, n) => { s["count"] = (s["count"] + n); if (|
  end

  test "lynx new writes files that VS Code can use" do
    dir = dir()

    for preset <- AppScaffold.presets() do
      AppScaffold.create_app(Path.join(dir, preset), preset)
      read = fn name -> Path.join([dir, preset, ".vscode", name]) |> File.read!() |> JSON.decode!() end
      tasks = read.("tasks.json")["tasks"]
      assert [%{"type" => "chrome", "name" => "Lyn: browser only", "url" => "http://127.0.0.1:8080"}] = configs = read.("launch.json")["configurations"]
      for c <- configs, do: assert(c["preLaunchTask"] in Enum.map(tasks, & &1["label"]))
      assert read.("settings.json") == %{"debug.allowBreakpointsEverywhere" => true}
    end
  end

  # (another Erlang, as serve never returns)
  defp serve(dir, args) do
    code = "Application.ensure_all_started(:lyn); Lyn.Cli.Application.main(System.argv())"
    ebin = Path.join(Path.dirname(to_string(:code.lib_dir(:lyn))), "lyn/ebin")

    Port.open({:spawn_executable, System.find_executable("elixir")}, [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      line: 1000,
      cd: dir,
      env: [{~c"LYN_CALLER_CWD", String.to_charlist(dir)}],
      args: ["-pa", ebin, "-e", code, "--", "serve" | args]
    ])
  end

  defp until(port, done, seen \\ []) do
    receive do
      {^port, {:data, {_, line}}} -> if line =~ done, do: line, else: until(port, done, [line | seen])
      {^port, {:exit_status, code}} -> flunk("exit #{code}: #{Enum.join(Enum.reverse(seen), "\n")}")
    after
      30_000 -> flunk("nothing like #{inspect(done)} in #{inspect(Enum.reverse(seen))}")
    end
  end

  defp exit_status(port, seen \\ "") do
    receive do
      {^port, {:data, {_, line}}} -> exit_status(port, seen <> line <> "\n")
      {^port, {:exit_status, code}} -> {code, seen}
    after
      30_000 -> flunk("it still runs: #{seen}")
    end
  end

  defp free_port do
    {:ok, s} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(s)
    :gen_tcp.close(s)
    port
  end

  test "serve --reuse: a free port, this project's server, another project's, another program" do
    dir = dir()
    for name <- ["one", "two"], do: AppScaffold.create_app(Path.join(dir, name), "minimal")
    tasks = Path.join(dir, "one/.vscode/tasks.json") |> File.read!() |> JSON.decode!()
    [%{"command" => "lynx serve --reuse", "problemMatcher" => %{"background" => %{"endsPattern" => pattern}}}] = tasks["tasks"]
    ready = Regex.compile!(pattern)
    n = free_port()

    first = serve(Path.join(dir, "one"), ["--reuse", "--port=#{n}"])
    {:os_pid, pid} = Port.info(first, :os_pid)
    on_exit(fn -> System.cmd("kill", [to_string(pid)], stderr_to_stdout: true) end)
    assert until(first, ready) =~ "http://127.0.0.1:#{n}"

    assert {0, out} = exit_status(serve(Path.join(dir, "one"), ["--reuse", "--port=#{n}"]))
    assert out =~ ready
    assert {1, out} = exit_status(serve(Path.join(dir, "one"), ["--port=#{n}"]))
    assert out =~ "Port #{n} is in use by another server"
    refute out =~ ready
    assert {1, out} = exit_status(serve(Path.join(dir, "two"), ["--reuse", "--port=#{n}"]))
    refute out =~ ready
  end

  test "the project's header is a hash, and only the development server has it" do
    dir = dir()
    proj = page(dir, "def Index() do\n  <p>x</p>\nend\n")
    id = Hmr.project_id(proj)
    assert id =~ ~r/\A[0-9a-f]{16}\z/

    {:ok, dev} = proj |> App.new() |> App.hot() |> Server.start(port: 0)
    assert Hmr.serves?(proj, "127.0.0.1", dev.port)
    refute Hmr.serves?(%{proj | root: System.tmp_dir!()}, "127.0.0.1", dev.port)
    Server.stop(dev)

    {:ok, plain} = proj |> App.new() |> Server.start(port: 0)
    refute Hmr.serves?(proj, "127.0.0.1", plain.port)
    Server.stop(plain)
  end
end
