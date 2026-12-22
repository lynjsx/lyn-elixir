defmodule Lyn.RemoteDemoTest do
  @moduledoc """
  Demos of components from GitHub: somebody else's code, compiled and rendered in an Erlang of its own that gets nothing
  of the app and runs only what builds a page.
  """
  use ExUnit.Case, async: false

  alias Lyn.Project.RealPath
  alias Lyn.Ui.RemoteDemo

  @badge """
  def Badge(label :: string) do
    <span class="b">{label}</span>
  end
  """

  defp demo(code), do: "def Demo() do\n  #{code}\nend\n"
  defp render(demo, limits \\ %{}), do: RemoteDemo.render(@badge, demo, "Badge Demo", limits)

  # What stops a demo, or its page
  defp said(demo, limits \\ %{}) do
    render(demo, limits)
  rescue
    e in RuntimeError -> e.message
  end

  # In this process: quicker, and nothing of it runs when it is refused
  defp refused(code, more \\ "") do
    ExUnit.CaptureIO.capture_io(:stderr, fn ->
      result =
        try do
          RemoteDemo.document(@badge, more <> demo(code), "T")
          nil
        rescue
          e -> Exception.message(e)
        end

      send(self(), {:refused, result})
    end)

    receive do: ({:refused, result} -> result)
  end

  describe "a demo" do
    test "is a page with the component in it, and works in the browser" do
      folders = fn -> System.tmp_dir!() |> Path.join("lyn-demo-*") |> Path.wildcard() |> Enum.filter(&File.dir?/1) end
      before = folders.()

      page =
        render("""
        def Row(n), do: <li>{n}</li>

        def Demo() do
          count = state(1)
          names = for n <- 1..3, do: "é" <> to_string(n)
          <ul>
            <Badge label={"Hello " <> String.upcase("é") <> " </script>"} />
            {for name <- Enum.reverse(names), do: <li>{name}</li>}
            <button onClick={fn -> count = count + 1 end}>{count}</button>
            <p>{Date.to_iso8601(~D[2026-01-02])} {:io_lib.format("~2..0b", [7]) |> to_string()} {inspect(%{a: MapSet.new([1])})}</p>
          </ul>
        end
        """)

      assert page =~ "<title>Badge Demo</title>"
      assert page =~ ~s(<span class="b">Hello É &lt;/script&gt;</span>)
      assert page =~ "é3" and page =~ "2026-01-02 07"
      # (nothing to load from the app: its script is in the page)
      assert page =~ "__lyn" and not (page =~ ~s(src="/_lyn))
      assert before == folders.(), "its folder is gone"
    end

    test "without one called Demo, its last component is shown" do
      assert RemoteDemo.document(@badge, "def First() do\n  <p>first</p>\nend\n\ndef Last() do\n  <p>last</p>\nend\n", "T") =~ "last"
    end

    test "that doesn't work says why" do
      assert said("def Demo() do\n  <p>never closed\nend\n") =~ ~r/\AThe demo doesn't work: demo.lynx:\d+:/
      assert said(demo("raise \"No tea\"")) == "The demo doesn't work: No tea"
      assert said("def helper(), do: 1\n") =~ "The demo has no component"
      assert said("def Demo() do\n  <p>\xFF</p>\nend\n") =~ "demo.lynx isn't UTF-8 text"
      assert said(demo("<Missing />")) =~ "The demo doesn't work: "
      refute said(demo("raise \"No tea\"")) =~ System.tmp_dir!()
    end
  end

  describe "its program" do
    test "gets nothing of the app's environment" do
      System.put_env("DEMO_TEST_SECRET", "abc")
      on_exit(fn -> System.delete_env("DEMO_TEST_SECRET") end)
      env = Map.new(RemoteDemo.environment("/tmp/x"))
      assert env[~c"DEMO_TEST_SECRET"] == false
      assert env[~c"HOME"] == ~c"/tmp/x" and env[~c"TMPDIR"] == ~c"/tmp/x"
      kept = for {name, value} <- env, value != false, do: to_string(name)
      assert Enum.sort(kept) == ~w(ERL_CRASH_DUMP_BYTES HOME LYN_PACKAGE_ROOT PATH TMPDIR)
      for {name, _} <- System.get_env(), name not in kept, do: assert(env[to_charlist(name)] == false or name in ~w(LANG LC_ALL LC_CTYPE TZ LD_LIBRARY_PATH SYSTEMROOT), name)
    end

    test "is stopped when it takes too long, or makes too much" do
      from = System.monotonic_time(:millisecond)
      assert said(demo("Enum.each(Stream.cycle([1]), fn _ -> 1 end)"), %{time: 2_000}) == "The demo was stopped: it took longer than 2.0 seconds"
      assert System.monotonic_time(:millisecond) - from < 8_000
      assert said(demo("<p>{String.duplicate(\"x\", 50_000)}</p>"), %{output: 40_000}) == "The demo was stopped: it made more than 40000 bytes"
      assert said(demo("<p>{String.duplicate(\"x\", 900_000_000) <> String.duplicate(\"y\", 900_000_000)}</p>")) =~ "The demo "
    end

    test "runs once at a time for one demo, and another beside it" do
      # (one that holds the lock as long as the test wants)
      code = demo("<p>one</p>")
      lock = {{RemoteDemo, :crypto.hash(:sha256, [@badge, 0, code])}, self()}
      true = :global.set_lock(lock, [node()])
      other = Task.async(fn -> said(demo("<p>two</p>")) end)
      mine = Task.async(fn -> said(code) end)
      assert Task.await(other, 20_000) =~ "two"
      :global.del_lock(lock, [node()])
      assert Task.await(mine, 40_000) =~ "one"
    end

    if :os.type() == {:unix, :darwin} do
      test "is in macOS's sandbox: no network, no programs, only its own folder" do
        dir = Path.join(System.tmp_dir!(), "lyn demo \"test\" #{System.unique_integer([:positive])}")
        File.mkdir_p!(dir)
        outside = dir <> "-outside"
        File.write!(outside, "secret")
        on_exit(fn -> File.rm_rf!(dir); File.rm(outside) end)
        {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
        {:ok, port} = :inet.port(listener)

        [program | start] = RemoteDemo.sandbox(dir)
        run = fn script -> System.cmd(program, start ++ ["/bin/sh", "-c", script], stderr_to_stdout: true, env: [{"OUT", outside}, {"DIR", RealPath.of(dir)}]) end

        assert {"hello\n", 0} = run.(~S(echo hello > "$DIR/a"; while read l; do echo "$l"; done < "$DIR/a"))
        assert {text, status} = run.(~S(while read l || [ -n "$l" ]; do echo "$l"; done < "$OUT"))
        assert status != 0 or not (text =~ "secret")
        assert {_, status} = run.(~S(echo x > "$OUT"))
        assert status != 0 and File.read!(outside) == "secret"
        assert {_, status} = run.("/bin/ls /")
        assert status != 0
        assert {_, status} = run.("echo x > /dev/tcp/127.0.0.1/#{port}")
        assert status != 0
        assert {:error, :timeout} = :gen_tcp.accept(listener, 100)
      end
    end

    test "is started without one where the system has none" do
      assert RemoteDemo.sandbox("/tmp", "/nowhere/sandbox-exec") == []
    end
  end

  describe "a demo is refused before it runs" do
    test "when it would do more than build a page" do
      for {code, name} <- [
            {~S|System.cmd("id", [])|, "System.cmd/2"},
            {~S|File.read!("/etc/passwd")|, "File.read!/1"},
            {~S|:os.cmd(~c"id")|, ":os.cmd/1"},
            {~S|:gen_tcp.connect(~c"127.0.0.1", 80, [])|, ":gen_tcp.connect/3"},
            {~S|System.get_env("HOME")|, "System.get_env/1"},
            {~S|Lyn.Db.statement("DROP TABLE users")|, "Lyn.Db.statement/1"},
            {~S|spawn(fn -> 1 end)|, ":erlang.spawn/1"},
            {~S|send(self(), 1)|, ":erlang."},
            {~S|Enum.map(["/"], &File.ls/1)|, "File.ls/1"},
            {~S|Process.list()|, ":erlang.processes/0"},
            {~S|:erlang.binary_to_term(<<131>>)|, ":erlang.binary_to_term/1"},
            {~S|apply(String, :upcase, ["a"])|, ":erlang.apply/3"}
          ],
          do: assert(refused(code) =~ "The demo calls " <> name, code)
    end

    test "when it calls a module by a name it makes up, or makes one out of a text" do
      assert refused("m = hd([String])\n  m.upcase(\"a\")") =~ "by a name that it makes up"
      for code <- [~S|String.to_atom("Elixir.File")|, ~S|String.to_existing_atom("Elixir.File")|, ~S|List.to_atom(~c"file")|, ~S|:erlang.binary_to_atom("file")|, ~S|Enum.map(["file"], &String.to_atom/1)|],
          do: assert(refused(code) =~ "makes a name out of a text", code)
    end

    test "when it makes a struct of a module that does more" do
      for code <- [
            ~S|Enum.to_list(%{__struct__: File.Stream, path: "/etc/hosts", modes: [], line_or_bytes: :line, raw: true, node: :nonode@nohost})|,
            ~S|Enum.into(["x"], %IO.Stream{device: :standard_io, raw: true, line_or_bytes: :line})|,
            ~S|Map.put(%{}, hd(Map.keys(~D[2026-01-01])), Lyn.Cache.Store)["key"]|
          ],
          do: assert(refused(code) =~ ~r/The demo uses [\w.]+\. Studio runs only demos that build a page/, code)

      # The ones that only hold data are fine
      assert refused("<p>{inspect({1..2, ~r/a/, MapSet.new([1]), ~U[2026-01-01 00:00:00Z]})}</p>") == nil
      assert refused("try do\n    raise ArgumentError, \"x\"\n  rescue\n    e in ArgumentError -> <p>{Exception.message(e)}</p>\n  end") == nil
    end

    test "when it runs code while it is compiled" do
      for {more, name} <- [
            {"@secret System.get_env()\n", "@secret"},
            {"@route File.read!(\"/etc/hosts\")\n", "@route"},
            {"use GenServer\n", "use"},
            {"import File\n", "import"},
            {"defmodule X do\nend\n", "defmodule"},
            {"defmacro x(), do: 1\n", "defmacro"},
            {"IO.puts(1)\n", "A demo has only functions and components"}
          ] do
        assert refused("<p>x</p>", more) =~ name, more
      end

      for code <- ["quote do: 1", "<p>{unquote(1)}</p>", "<p title={require Logger}>x</p>", "import File\n  read!(\"x\")"], do: assert(refused(code) =~ "while it is compiled", code)
      assert refused("<p>x</p>", "alias String, as: S\nalias Enum.{A, B}\n@doc \"x\"\n") == nil
    end

    test "but a server function that no component calls isn't run, so it may be anything" do
      assert refused("<p>x</p>", "def save(name :: string), do: File.write!(\"x\", name)\n") == nil
      assert refused("<p>{save(\"a\")}</p>", "def save(name :: string), do: File.write!(\"x\", name)\n") =~ "File.write!/2"
    end
  end

  test "its page has an origin of its own" do
    headers = RemoteDemo.headers()
    assert headers["Content-Security-Policy"] =~ "sandbox allow-scripts;"
    refute headers["Content-Security-Policy"] =~ "allow-same-origin"
  end
end
