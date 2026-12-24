defmodule Lyn.ErrorDetailsTest do
  @moduledoc """
  What an error tells (its message, class, place, code, SQL, headers) reaches only a visitor at the developer's own
  computer, whichever way it is asked for, and never with a password. The terminal always has it. And whatever way code of
  the app ends, the visitor gets an answer.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Lyn.Config.Env
  alias Lyn.Dev.ErrorPage
  alias Lyn.Http.{App, Request, Response}
  alias Lyn.Project
  alias Lyn.Runtime.{Failure, ServerRegistry}
  alias Lyn.Test.{DevApp, Http}

  @password "S3cr-et@1"
  @fail ~S|raise("no route to mysql://app:" <> String.reverse("1@te-rc3S") <> "@db.example/shop") # the-source-line|
  # What none of the answers to somebody else may contain
  @details ["no route to", "RuntimeError", "the-source-line", ".lynx", ".ex:", "defmodule", @password]

  setup do
    DevApp.reset()

    dir =
      DevApp.folder(%{
        "lyn.json" => ~s({"sources": {"ui": "Ed.Ui"}}),
        "ui/pages/boom.lynx" => "def Boom() do\n  title = \"x\"\n  #{@fail}\n  <p>{title}</p>\nend\n",
        "ui/pages/index.lynx" => """
        def save() do
          #{@fail}
        end
        def leave(), do: exit(:gone)
        def lose(), do: Task.async(fn -> raise "no route to a task" end) |> Task.await()
        def Index() do
          n = state(0)
          <main><button onClick={fn -> n = save() end}>{n}</button><button onClick={fn -> n = leave() end}>x</button><button onClick={fn -> n = lose() end}>y</button></main>
        end
        """,
        "ui/pages/exits.lynx" => "def Exits() do\n  exit(:gone)\n  <p>never</p>\nend\n",
        "ui/pages/throws.lynx" => "def Throws() do\n  throw({:ball, \"the-value\"})\n  <p>never</p>\nend\n",
        "ui/pages/calls.lynx" => "def Calls() do\n  GenServer.call(:nobody_is_here, {:sign_in, String.reverse(\"1@te-rc3S\")})\n  <p>never</p>\nend\n",
        "ui/pages/loses.lynx" => "def Loses() do\n  Task.async(fn -> raise \"no route to a task\" end) |> Task.await()\n  <p>never</p>\nend\n",
        "ui/pages/fine.lynx" => "def Fine(), do: <p>Fine</p>\n",
        "ui/api/fail.lynx" => """
        @route "/api/fail"
        def fail() do
          #{@fail}
        end
        @route "/api/exits"
        def leaves(), do: exit(:gone)
        @route "/api/gone"
        def gone(), do: raise(RpcError.new("It is sold out", 409))
        """
      })

    {:ok, dir: dir}
  end

  @rpc ["Content-Type: application/json", "X-Lyn-Rpc: 1"]
  @json ["Accept: application/json"]
  defp call(name), do: ~s({"fn":"Ed.Ui.Pages.#{name}","args":[]})

  test "the developer reads them, everybody else only that something went wrong", %{dir: dir} do
    terminal =
      capture_io(:stderr, fn ->
        server = dir |> DevApp.hot() |> DevApp.serve()

        for {method, path, headers, body, details, plain} <- [
              {"GET", "/boom", [], "", ["no route to mysql://••••••••@db.example/shop", "RuntimeError", "the-source-line", "boom.lynx:3"], "Something went wrong"},
              {"GET", "/boom", @json, "", ["no route to", "RuntimeError", "boom.lynx", "\"line\":3"], ~s({"error":"Internal Server Error"})},
              {"POST", "/_lyn/rpc", @rpc, call("save"), ["no route to mysql://••••••••@db.example/shop"], "save() failed"},
              {"GET", "/api/fail", [], "", ["no route to mysql://••••••••@db.example/shop"], ~s({"error":"Internal Server Error"})}
            ] do
          {status, _, answer} = Http.ask(server, method, path, headers, body)
          assert {path, 500} == {path, status}
          for detail <- details, do: assert(answer =~ detail, "#{path}: #{detail} isn't in #{answer}")
          refute answer =~ @password

          for elsewhere <- ["X-Forwarded-For: 192.0.2.7", "CF-Connecting-IP: 192.0.2.7", "Forwarded: for=192.0.2.7"] do
            {status, _, answer} = Http.ask(server, method, path, [elsewhere | headers], body)
            assert {path, 500} == {path, status}
            assert answer =~ plain
            for detail <- @details, do: refute(answer =~ detail, "#{path} #{elsewhere}: #{detail} is in #{answer}")
          end
        end

        # An error made for the visitor is the same for everybody
        for headers <- [[], ["X-Forwarded-For: 192.0.2.7"]] do
          assert {409, _, body} = Http.ask(server, "GET", "/api/gone", headers)
          assert body =~ "It is sold out"
        end
      end)

    assert terminal =~ ~r/\[lyn\] GET \/boom at .*boom\.lynx:3: \(RuntimeError\) no route to mysql/
    assert terminal =~ "RPC Ed.Ui.Pages.save: (RuntimeError) no route to"
    assert terminal =~ "Endpoint Ed.Ui.Api.fail: (RuntimeError) no route to"
    refute terminal =~ @password
  end

  test "the address that connected counts, not one from a header or from the trusted proxies", %{dir: dir} do
    app = DevApp.hot(dir)
    ServerRegistry.configure(logger: fn _, _ -> :ok end)
    ask = fn peer, headers -> App.handle(app, Request.new(uri: "/boom", raw_peer: peer, headers: headers)).body end
    for peer <- ["127.0.0.1", "::1", "::ffff:127.0.0.1"], do: assert(ask.(peer, %{}) =~ "the-source-line", peer)
    for peer <- ["192.0.2.7", "", "10.0.0.4", "2001:db8::1"], do: assert(ask.(peer, %{}) =~ "Something went wrong", peer)

    Request.trust_proxies(["192.0.2.7"])
    assert ask.("192.0.2.7", %{"x-forwarded-for" => "127.0.0.1"}) =~ "Something went wrong"
    # (a call of another service of the app comes from this computer, for a visitor anywhere)
    assert ask.("127.0.0.1", %{"x-lyn-hop" => "1"}) =~ "Something went wrong"
  end

  test "a file that doesn't compile", %{dir: dir} do
    File.write!(Path.join(dir, "ui/pages/broken.lynx"), "def Broken() do\n  <main><p>no route to</main>\nend\n")
    app = DevApp.hot(dir)
    log = self()
    ServerRegistry.configure(logger: fn e, context -> send(log, {context, e}) end)
    ask = fn peer -> App.handle(app, Request.new(uri: "/broken", raw_peer: peer)) end
    assert %{status: 500, body: body} = ask.("127.0.0.1")
    assert body =~ "broken.lynx"
    assert %{status: 500, body: body} = ask.("192.0.2.7")
    assert body =~ "Something went wrong"
    for detail <- @details, do: refute(body =~ detail)
    assert_received {"GET /broken" <> _, %Lyn.Compiler.CompileError{}}
  end

  test "what the developer's own page leaves out", %{dir: dir} do
    File.write!(Path.join(dir, ".env"), "MAIL_PASSWORD=hunter2-mail\n")
    Env.load(Path.join(dir, ".env"))
    ServerRegistry.configure(logger: fn _, _ -> :ok end)

    headers = %{
      "Cookie" => "c-secret", "Set-Cookie" => "s-secret", "Authorization" => "Bearer a-secret", "Proxy-Authorization" => "Basic p-secret",
      "X-CSRF-Token" => "t-secret", "X-Api-Key" => "k-secret", "Referer" => "https://app.example/reset?token=r-secret&page=1", "User-Agent" => "LynTest/1.0"
    }

    request = Request.new(uri: "/reset?token=url-secret&page=2", raw_peer: "127.0.0.1", headers: headers)
    error = RuntimeError.exception("login with hunter2-mail failed")
    page = ErrorPage.render(error, [], request, Project.from_dir(dir)).body
    for secret <- ~w(c-secret s-secret a-secret p-secret t-secret k-secret r-secret url-secret hunter2-mail), do: refute(page =~ secret, secret)
    assert page =~ "login with •••••••• failed"
    assert page =~ "/reset?token=••••••••&amp;page=2"
    assert page =~ "LynTest/1.0"
  end

  describe "code that ends without an exception" do
    for mode <- [:hot, :plain] do
      test "is a 500 for a page, a server function and an address (#{mode})", %{dir: dir} do
        app = if unquote(mode) == :hot, do: DevApp.hot(dir), else: dir |> Project.from_dir() |> App.new()
        server = DevApp.serve(app)
        test = self()
        ServerRegistry.configure(logger: fn e, context -> send(test, {:logged, context, Exception.message(e)}) end)

        for {path, said} <- [{"/exits", "exit: :gone"}, {"/throws", "throw: {:ball"}, {"/calls", "exit: {:noproc, {GenServer, :call, 3}}"}, {"/loses", "no route to a task"}] do
          ExUnit.CaptureLog.capture_log(fn ->
            assert {500, _, body} = Http.ask(server, "GET", path)
            if unquote(mode) == :hot, do: assert(Lyn.Runtime.Html.escape(said) |> then(&(body =~ &1)), "#{path}: #{body}"), else: refute(body =~ said)
            refute body =~ @password
            assert {500, _, body} = Http.ask(server, "GET", path, ["X-Forwarded-For: 192.0.2.7"])
            refute body =~ said
          end)

          for _ <- 1..2 do
            assert_received {:logged, "GET " <> _, message}
            assert message =~ said
            refute message =~ @password
          end
        end

        assert {500, _, ~s({"error") <> _} = Http.ask(server, "GET", "/api/exits")
        assert {500, _, body} = Http.ask(server, "POST", "/_lyn/rpc", @rpc, call("leave"))
        assert body =~ ~s("ok":false)
        ExUnit.CaptureLog.capture_log(fn -> assert {500, _, ~s({) <> _} = Http.ask(server, "POST", "/_lyn/rpc", @rpc, call("lose")) end)
        assert {200, _, _} = Http.ask(server, "GET", "/fine")
      end
    end

    test "a server of a function of one's own" do
      server = DevApp.serve(fn req -> if req.path == "/", do: Response.text("hi"), else: Process.exit(self(), :kill) end)
      assert {200, _, "hi"} = Http.ask(server, "GET", "/")
      assert {500, _, "Internal Server Error"} = Http.ask(server, "GET", "/x")
    end

    test "as an exception" do
      assert %ArgumentError{message: "a"} = Failure.of(:exit, {{%ArgumentError{message: "a"}, [{:a, :b, 1, []}]}, {Task, :await, [1]}}, [])
      assert %ArithmeticError{} = Failure.of(:error, :badarith, [])
      assert Exception.message(Failure.of(:throw, :ball, [])) == "throw: :ball"
    end
  end
end
