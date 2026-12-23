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
    RemoteDemo.document(@badge, more <> demo(code), "T")
    nil
  rescue
    e -> Exception.message(e)
  end

  describe "a demo" do
    test "is a page with the component in it, and works in the browser" do
      folders = fn -> System.tmp_dir!() |> Path.join("lyn-demo-#{System.pid()}-*") |> Path.wildcard() |> Enum.filter(&File.dir?/1) end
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
      env = Map.new(RemoteDemo.environment("/tmp/x", "the mark"))
      assert env["DEMO_TEST_SECRET"] == false
      assert env["HOME"] == "/tmp/x" and env["TMPDIR"] == "/tmp/x" and env["LYN_DEMO_MARK"] == "the mark"
      kept = for {name, value} <- env, value != false, do: name
      assert Enum.sort(kept) == ~w(BINDIR EMU ERL_CRASH_DUMP_BYTES HOME LYN_DEMO_MARK LYN_PACKAGE_ROOT PATH PROGNAME ROOTDIR TMPDIR)
      for {name, _} <- System.get_env(), name not in kept, do: assert(env[name] == false or name in ~w(LANG LC_ALL LC_CTYPE TZ LD_LIBRARY_PATH SYSTEMROOT), name)
    end

    test "starts with this Erlang's own settings for a second one left out" do
      for name <- ~w(ERL_FLAGS ERL_AFLAGS ERL_ZFLAGS ELIXIR_ERL_OPTIONS), do: System.put_env(name, "-sname nobody@here -eval halt(3)")
      on_exit(fn -> for name <- ~w(ERL_FLAGS ERL_AFLAGS ERL_ZFLAGS ELIXIR_ERL_OPTIONS), do: System.delete_env(name) end)
      assert render(demo("<p>here</p>")) =~ "<p>here</p>"
    end

    test "answers through the pipe: what it prints is left out, and no text of its own passes for the page" do
      # (an :io_lib text is all it can make; the mark is new each time)
      page = render(demo("<p>{\"LYN_DEMO_MARKp\" <> <<0::64>>}</p>"))
      assert page =~ "LYN_DEMO_MARKp"
      assert {?p, "<!doctype html>" <> _} = RemoteDemo.made(@badge, demo("<p>x</p>"), "T")
      assert {?e, "demo.lynx:2: undefined variable \"nope\"" <> _} = RemoteDemo.made(@badge, demo("nope"), "T")
      assert {?e, "** (throw) :tea"} = RemoteDemo.made(@badge, demo("throw(:tea)"), "T")
    end

    test "is stopped when it takes too long, or makes too much" do
      from = System.monotonic_time(:millisecond)
      assert said(demo("Enum.each(Stream.cycle([1]), fn _ -> 1 end)"), %{time: 2_000}) == "The demo was stopped: it took longer than 2.0 seconds"
      assert System.monotonic_time(:millisecond) - from < 8_000
      assert said(demo("<p>{String.duplicate(\"x\", 50_000)}</p>"), %{output: 40_000}) == "The demo was stopped: it made more than 40000 bytes"
      assert said(demo("list = Enum.to_list(1..100_000_000)\n  <p>{length(list)}</p>")) == "The demo doesn't work: it needs too much memory"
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

    # What the sandbox itself refuses, for a program that isn't checked before: the shell
    defp shell(script, dir, env) do
      case :os.type() do
        {:unix, :darwin} ->
          # (on macOS /bin/sh starts the shell that this link names)
          profile = RemoteDemo.profile(["/bin/sh", "/bin/bash", "/private/var/select/sh"], [dir, "/private/var/select"], dir)
          System.cmd("/usr/bin/sandbox-exec", ["-p", profile, "/bin/sh", "-c", script], stderr_to_stdout: true, cd: dir, env: env)

        _ ->
          bash = System.find_executable("bash") |> RealPath.of()
          {_, ["-c", _, port, "--confined" | _]} = RemoteDemo.command(:os.type(), dir, 10_000)
          files = [dir, dir] ++ ~w(/lib /lib64 /usr/lib /usr/lib64 /etc/ld.so.cache) ++ ["-x", bash, "--", bash, "-c", script]
          System.cmd(port, ["--confined" | files], stderr_to_stdout: true, cd: dir, env: env)
      end
    end

    test "is in the system's sandbox: no network, no other program, nothing written, no file but its own" do
      dir = Path.join(System.tmp_dir!(), "lyn demo \"test\" #{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "a"), "hello\n")
      outside = dir <> "-outside"
      File.write!(outside, "secret")
      on_exit(fn -> File.rm_rf!(dir); File.rm(outside) end)
      {:ok, listener} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(listener)
      run = &shell(&1, dir, [{"OUT", outside}, {"DIR", RealPath.of(dir)}])

      assert {"hello\n", 0} = run.(~S(while read l; do echo "$l"; done < "$DIR/a"))
      assert {text, _} = run.(~S(while read l || [ -n "$l" ]; do echo "$l"; done < "$OUT"))
      refute text =~ "secret"
      assert {_, status} = run.(~S(echo x > "$OUT"))
      assert status != 0 and File.read!(outside) == "secret"
      assert {_, status} = run.(~S(echo x > "$DIR/b"))
      assert status != 0 and File.ls!(dir) == ["a"]
      assert {_, status} = run.("/bin/ls /")
      assert status != 0
      assert {_, status} = run.("echo x > /dev/tcp/127.0.0.1/#{port}")
      assert status != 0
      assert {:error, :timeout} = :gen_tcp.accept(listener, 100)
    end

    test "isn't started where the system has no sandbox" do
      assert_raise RuntimeError, ~r/macOS and Linux only/, fn -> RemoteDemo.command({:win32, :nt}, "/tmp", 1000) end
      assert_raise RuntimeError, ~r/isn't built/, fn -> RemoteDemo.command({:unix, :linux}, "/tmp", 1000, nil) end
      # (always there on macOS)
      assert {"/bin/sh", ["-c", limits, "/usr/bin/sandbox-exec", "-p", "(version 1)\n(deny default)\n" <> _ | _]} = RemoteDemo.command({:unix, :darwin}, "/tmp", 1000, nil)
      assert limits =~ "ulimit -f 0"
      assert {"/bin/sh", ["-c", _, "/x/port", "--confined" | rest]} = RemoteDemo.command({:unix, :linux}, "/tmp/d", 1000, "/x/port")
      assert "/tmp/d" in rest and "-x" in rest
      # Erlang gets no node name, and its own files only
      assert not Enum.any?(rest, &(&1 in ~w(-sname -name -setcookie -remsh)))
    end

    # (macOS always has its own)
    if match?({_, :linux}, :os.type()) do
      test "says why when this Linux can't confine a program" do
        package = Path.join(System.tmp_dir!(), "lyn_package_#{System.unique_integer([:positive])}")
        program = Path.join(package, "priv/lyn_sqlite_port")
        File.mkdir_p!(Path.dirname(program))
        File.write!(program, "#!/bin/sh\necho 'No demo runs here: this Linux has no Landlock'\nexit 77\n")
        File.chmod!(program, 0o755)
        before = System.get_env("LYN_PACKAGE_ROOT")
        System.put_env("LYN_PACKAGE_ROOT", package)

        on_exit(fn ->
          if before, do: System.put_env("LYN_PACKAGE_ROOT", before), else: System.delete_env("LYN_PACKAGE_ROOT")
          File.rm_rf!(package)
        end)

        assert said(demo("<p>x</p>")) == "No demo runs here: this Linux has no Landlock"
      end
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
            {~S|apply(String, :upcase, ["a"])|, ":erlang.apply/3"},
            {~S|Code.eval_string("1")|, "Code.eval_string/1"},
            {~S|:erl_eval.exprs([], [])|, ":erl_eval.exprs/2"},
            {~S|:code.load_binary(:x, ~c"x", "")|, ":code.load_binary/3"},
            {~S|:erlang.load_nif(~c"/tmp/x", 0)|, ":erlang.load_nif/2"},
            {~S|:erlang.open_port({:spawn, ~c"id"}, [])|, ":erlang.open_port/2"},
            {~S|Port.open({:spawn, "id"}, [])|, ":erlang.open_port/2"},
            {~S|Node.connect(:"a@b")|, "Node.connect/1"},
            {~S|:persistent_term.put(:a, 1)|, ":persistent_term.put/2"},
            {~S|:ets.new(:a, [])|, ":ets.new/2"},
            {~S|Task.async(fn -> 1 end)|, "Task.async/1"},
            {~S|System.halt(0)|, "System.halt/1"},
            {~S|IO.puts("x")|, "IO.puts/1"},
            {~S|Lyn.Http.Outbound.request(:get, "http://127.0.0.1/_lyn/studio/api/overview")|, "Lyn.Http.Outbound.request/2"}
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
            {"@on_load :go\n", "@on_load"},
            {"@before_compile Enum\n", "@before_compile"},
            {"@after_compile Enum\n", "@after_compile"},
            {"@after_verify Enum\n", "@after_verify"},
            {"@on_definition Enum\n", "@on_definition"},
            {"@nifs [go: 0]\n", "@nifs"},
            {"@compile {:parse_transform, :x}\n", "@compile"},
            {"@external_resource \"/etc/hosts\"\n", "@external_resource"},
            {"@derive Enumerable\n", "@derive"},
            {"@doc File.read!(\"/etc/hosts\")\n", "@doc"},
            {"@auth \"a\#{System.halt(1)}\"\n", "@auth"},
            {"import Kernel, except: [to_string: 1]\n", "import"},
            {"require Logger\n", "require"},
            {"defprotocol P do\nend\n", "defprotocol"},
            {"defimpl String.Chars, for: Map do\nend\n", "defimpl"},
            {"defdelegate rm(a), to: File\n", "defdelegate"},
            {"def unquote(:x)(), do: 1\n", "unquote"},
            {"def x(a \\\\ unquote(1)), do: a\n", "unquote"},
            {"Code.eval_string(\"1\")\n", "A demo has only functions and components"},
            {"if true do\n  1\nend\n", "if runs code while it is compiled"},
            {"IO.puts(1)\n", "A demo has only functions and components"}
          ] do
        assert refused("<p>x</p>", more) =~ name, more
      end

      for code <- ["Kernel.use(GenServer)", "Kernel.defmodule(X, do: 1)", "<p title={Kernel.SpecialForms.require(Logger)}>x</p>"],
          do: assert(refused(code) =~ ~r/A demo can't use \w+: it runs code while it is compiled/, code)

      # A field of that name is only a field; and a text is made with String.Chars, whose modules hold data only
      assert refused("item = %{use: 1}\n  <p>{item.use} {\"a\#{:b}\"} {~s(c\#{1.5})} {~w(d e)a |> inspect()}</p>") == nil
      assert refused(~S|Exception.normalize(:error, :x, [{File, :read!, ["/etc/hosts"], []}])|) =~ "can't call normalize"
      assert refused(~S|f = &Exception.normalize/3|) =~ ~r/normalize/
      assert refused(~S|<p>{String.normalize("é", :nfd)}</p>|) == nil
      for code <- ["quote do: 1", "<p>{unquote(1)}</p>", "<p title={require Logger}>x</p>", "import File\n  read!(\"x\")"], do: assert(refused(code) =~ "while it is compiled", code)
      assert refused("<p>x</p>", "alias String, as: S\nalias Enum.{A, B}\n@doc \"x\"\n") == nil
      assert refused("<p>x</p>", "@doc since: \"1.0\", tags: %{a: {1, Enum}, b: [2.5, nil]}\n") == nil
      for value <- [~S|tags: %{a: {1, File.cwd!()}}|, ~S|tags: [1, node()]|, ~S|tags: {node(), 1}|], do: assert(refused("<p>x</p>", "@doc #{value}\n") =~ "@doc", value)
    end

    test "but a server function that no component calls isn't run, so it may be anything" do
      assert refused("<p>x</p>", "def save(name :: string), do: File.write!(\"x\", name)\n") == nil
      assert refused("<p>{save(\"a\")}</p>", "def save(name :: string), do: File.write!(\"x\", name)\n") =~ "File.write!/2"
      # Neither may what a component calls by way of others, or gives away as a function
      assert refused("<p>{Enum.map([\"a\"], &one/1)}</p>", "def one(a), do: two(a)\ndef two(a), do: File.rm(a)\n") =~ "File.rm/1"
      assert refused("<p>{Enum.map([\"a\"], &one/1)}</p>", "def one(a), do: two(a)\ndef two(a), do: String.upcase(a)\n") == nil
    end
  end

  test "its page has an origin of its own" do
    headers = RemoteDemo.headers()
    assert headers["Content-Security-Policy"] =~ "sandbox allow-scripts;"
    refute headers["Content-Security-Policy"] =~ "allow-same-origin"
  end
end
