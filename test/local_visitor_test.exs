defmodule Lyn.LocalVisitorTest do
  @moduledoc """
  Who counts as the developer at this computer. A tunnel (ngrok, cloudflared) connects from 127.0.0.1 for visitors
  anywhere: they must not get Studio, source maps, the Admin Console without a sign-in, or its quick sign-in.
  """
  use ExUnit.Case, async: false

  alias Lyn.{Admin, Auth, Db, Project, State}
  alias Lyn.Auth.{RateLimiter, Session}
  alias Lyn.Config.Env
  alias Lyn.Db.{Query, Schema, Table}
  alias Lyn.Http.{App, LocalVisitor, Request, Response, Server}
  alias Lyn.Runtime.ComponentRegistry
  alias Lyn.Test.OsProcess
  alias Lyn.Testing.{AppTester, TestResponse}

  # What visitors of a tunnel send: its own name, or the Host rewritten to localhost, with each kind of header
  @tunnels [
    {"its own name", %{"host" => "abc.example-tunnel.dev", "x-forwarded-for" => "203.0.113.9", "origin" => "https://abc.example-tunnel.dev"}},
    {"Host rewritten", %{"host" => "localhost:8080", "x-forwarded-for" => "203.0.113.9"}},
    {"a visitor who says 127.0.0.1", %{"host" => "localhost", "x-forwarded-for" => "127.0.0.1, 203.0.113.9"}},
    {"a tunnel in front of a local proxy", %{"host" => "localhost", "x-forwarded-for" => "203.0.113.9:4000, 127.0.0.1"}},
    {"IPv6", %{"host" => "localhost", "x-forwarded-for" => "2001:db8::7"}},
    {"IPv6 with a port", %{"host" => "localhost", "x-forwarded-for" => "[2001:db8::7]:4711"}},
    {"X-Real-IP", %{"host" => "localhost", "x-real-ip" => "203.0.113.9"}},
    {"CF-Connecting-IP", %{"host" => "127.0.0.1:8080", "cf-connecting-ip" => "203.0.113.9"}},
    {"True-Client-IP", %{"host" => "localhost", "true-client-ip" => "203.0.113.9"}},
    {"X-Client-IP", %{"host" => "localhost", "x-client-ip" => "203.0.113.9"}},
    {"X-Cluster-Client-IP", %{"host" => "localhost", "x-cluster-client-ip" => "203.0.113.9"}},
    {"Fly-Client-IP", %{"host" => "localhost", "fly-client-ip" => "203.0.113.9"}},
    {"Forwarded", %{"host" => "localhost", "forwarded" => "for=127.0.0.1, for=\"[2001:db8::7]:4711\";proto=https"}},
    {"Forwarded after a quote left open", %{"host" => "localhost", "forwarded" => "for=\"127.0.0.1:, for=\"203.0.113.9:4711\";host=\"localhost:8080\""}},
    {"the same with a bracket", %{"host" => "localhost", "forwarded" => "for=\"[::1], for=\"[2001:db8::7]:4711\""}},
    {"the same without quotes of its own", %{"host" => "localhost", "forwarded" => "for=\"127.0.0.1:, for=203.0.113.9"}},
    {"two addresses in one place of Forwarded", %{"host" => "localhost", "forwarded" => "for=127.0.0.1 for=203.0.113.9;proto=https"}},
    {"text after the quotes", %{"host" => "localhost", "forwarded" => "for=\"127.0.0.1\"x"}},
    {"an address after the quotes", %{"host" => "localhost", "forwarded" => "for=\"127.0.0.1\"203.0.113.9"}},
    {"an address after empty quotes", %{"host" => "localhost", "forwarded" => "proto=http;for=\"\" 203.0.113.9"}},
    {"a separator in quotes", %{"host" => "localhost", "forwarded" => "for=\",\""}},
    {"an address after a space", %{"host" => "localhost", "forwarded" => "proto=https for=203.0.113.9"}},
    {"text without a name", %{"host" => "localhost", "forwarded" => "for=127.0.0.1, 203.0.113.9"}},
    {"a proxy's own name for it", %{"host" => "localhost", "x-original-real-ip" => "203.0.113.9"}},
    {"a cloud's name for it", %{"host" => "localhost", "x-edge-connecting-ip" => "203.0.113.9"}},
    {"a quote that doesn't end", %{"host" => "localhost", "forwarded" => "for=\"127.0.0.1"}},
    {"a quote left open before it", %{"host" => "localhost", "forwarded" => "by=\"x, For=203.0.113.9"}},
    {"Forwarded that hides the address", %{"host" => "localhost", "forwarded" => "for=_hidden"}},
    {"more than an address", %{"host" => "localhost", "x-forwarded-for" => "127.0.0.1:80 203.0.113.9"}},
    {"a name that begins like an address", %{"host" => "localhost", "x-forwarded-for" => "127.0.0.1.evil.test"}},
    {"unknown", %{"host" => "localhost", "x-forwarded-for" => "unknown"}},
    {"X-Original-Forwarded-For", %{"host" => "localhost", "x-original-forwarded-for" => "203.0.113.9"}},
    {"another name with the same end", %{"host" => "localhost", "x-forwarded-for" => "127.0.0.1", "x_envoy.cf-connecting-ip" => "203.0.113.9"}},
    {"not text", %{"host" => "localhost", "x-forwarded-for" => <<255, 254>>}},
    {"a NUL", %{"host" => "localhost", "x-forwarded-for" => "127.0.0.1\0"}},
    {"another spelling of the header", %{"host" => "localhost", "x_forwarded.for" => "203.0.113.9"}},
    {"only the name", %{"host" => "localhost", "x-forwarded-host" => "abc.example-tunnel.dev"}},
    {"only the name, in Forwarded", %{"host" => "localhost", "forwarded" => "proto=https;Host=\"abc.example-tunnel.dev:443\""}},
    {"the name in Forwarded, after a local address", %{"host" => "localhost", "forwarded" => "for=127.0.0.1;host=abc.example-tunnel.dev"}},
    {"a name that begins like a local one", %{"host" => "localhost", "x-forwarded-host" => "[::1].evil.example"}},
    {"no name", %{"host" => "localhost", "x-forwarded-host" => "localhost:80@evil.example"}},
    {"the name after a local one", %{"host" => "localhost", "x-forwarded-host" => "localhost, abc.example-tunnel.dev"}}
  ]

  @local [
    {"localhost", %{"host" => "localhost:8080", "origin" => "http://localhost:8080", "sec-fetch-site" => "same-origin"}},
    {"127.0.0.1", %{"host" => "127.0.0.1:8080"}},
    {"[::1]", %{"host" => "[::1]:8080"}},
    {"app.localhost", %{"host" => "app.localhost"}},
    {"no Host", %{"host" => ""}},
    {"a proxy that says 127.0.0.1", %{"host" => "localhost:8080", "x-forwarded-for" => "127.0.0.1", "x-forwarded-host" => "localhost:8080", "x-forwarded-proto" => "http"}},
    {"two local proxies", %{"host" => "localhost", "x-forwarded-for" => "127.0.0.1, ::1"}},
    {"a proxy with other headers", %{"host" => "localhost", "forwarded" => "for=\"[::1]:4711\";proto=http;host=localhost:8080", "x-real-ip" => "::1"}},
    {"a proxy that writes spaces", %{"host" => "localhost", "forwarded" => "for = \"127.0.0.1\" ; proto=http , For=127.0.0.1 ;by=\"203.0.113.1\""}},
    {"another proxy's header with 127.0.0.1", %{"host" => "localhost", "x-original-forwarded-for" => "127.0.0.1"}},
    {"a name that only looks alike", %{"host" => "localhost", "x-forwarded-for-count" => "2", "x-realip" => "no address", "x-not-forwarded" => "for=203.0.113.9"}},
    {"an empty header", %{"host" => "localhost", "x-forwarded-for" => "", "x-forwarded-host" => " "}}
  ]

  # What a browser never sends as a Host, and a server in between may read another way than this one
  @no_names ["[::1].evil.example", "[::1]evil.example", "[::1]:80x", "[127.0.0.1]", "localhost:80evil.example", "localhost:80:80", "localhost:80@evil.example", "127.0.0.1:80@evil.example", "user:pw@localhost", "localhost:abc", "localhost/x", "localhost.", ".localhost", "*.localhost", "a b.localhost", "localhost\n", "[::1]]", "[[::1]]"]

  @admin_call %{"x-lyn-admin" => "1"}
  @studio_call %{"x-lyn-studio" => "1"}

  setup do
    reset()
    Auth.configure(pbkdf2_iterations: 100_000)
    dir = Path.join(System.tmp_dir!(), "lyn_local_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ui/pages"))
    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "LocalV.Ui"}}))
    File.write!(Path.join(dir, "ui/pages/index.lynx"), "def Index() do\n  <h1>Hello</h1>\nend\n")

    on_exit(fn ->
      reset()
      File.rm_rf!(dir)
    end)

    {:ok, dir: dir, project: Project.from_dir(dir)}
  end

  defp reset do
    Db.reset()
    Auth.reset()
    Admin.reset()
    Session.reset()
    Env.reset()
    State.reset_all()
  end

  defp users do
    Db.connect("sqlite::memory:")
    Schema.create("users", fn t -> t |> Table.id() |> Table.string("name") |> Table.string("email") |> Table.string("password") |> Table.string("role") end)
    Db.table("users") |> Query.insert(%{"name" => "Maya", "email" => "maya@example.com", "password" => Auth.hash("secret123"), "role" => "admin"})
  end

  # What `lynx serve` runs
  defp hot(project, opts \\ []), do: project |> App.new() |> App.hot(opts)

  defp with_session(client, response) do
    Enum.reduce(TestResponse.cookies(response), client, fn header, acc ->
      [name, value] = header |> String.split(";", parts: 2) |> hd() |> String.split("=", parts: 2)
      AppTester.with_cookie(acc, name, value)
    end)
  end

  defp quick(client, headers), do: AppTester.post(client, "/_lyn/admin/api/dev-login", %{"id" => 1}, Map.merge(@admin_call, headers))
  defp login_page(client, headers), do: client |> AppTester.get("/_lyn/admin/login", headers) |> TestResponse.body()
  defp schema(client, headers), do: AppTester.get(client, "/_lyn/admin/api/schema", Map.merge(@admin_call, headers))
  defp overview(client, headers), do: AppTester.get(client, "/_lyn/studio/api/overview", Map.merge(@studio_call, headers))
  defp hmr(client, headers), do: AppTester.get(client, "/_lyn/hmr", headers)
  defp status(response), do: TestResponse.status(response)
  defp error(response), do: TestResponse.json(response)["error"]

  describe "the rule" do
    test "addresses and hosts of this computer" do
      for ip <- ["127.0.0.1", "127.8.9.10", "::1", "0:0:0:0:0:0:0:1", "::ffff:127.0.0.1", " 127.0.0.1 ", "localhost"], do: assert(LocalVisitor.loopback?(ip), ip)

      for ip <- ["", "128.0.0.1", "10.0.0.1", "0.0.0.0", "::", "::2", "::ffff:10.0.0.1", "2001:db8::1", "127.0.0.1.evil.test", "127.evil.example", "127.0.0.evil.example", "127.0.0.1%lo0", "127.1", "127.0.0.01", "0x7f.0.0.1", "0177.0.0.1", "127.0.0.300", "2130706433", "unknown", "::1%lo0", "127.0.0.1\n", "é", nil],
          do: refute(LocalVisitor.loopback?(ip), inspect(ip))

      for host <- ["localhost", "LOCALHOST:8080", "a.localhost", "127.0.0.1:80", "[::1]", "[::1]:80", "::1"], do: assert(LocalVisitor.local_host?(host), host)

      for host <- ["", ":80", "[]", "[::1", "evil.test", "localhost.evil.test", "127.evil.example", "127.evil.example:8080", "127.0.0.1.evil.test", "[127.evil.example]", "127.1", "0177.0.0.1", "0x7f.0.0.1", "evillocalhost", "localhost@evil.test", "192.168.1.5", "0.0.0.0", "[2001:db8::1]", "localhost\0", <<255>>, nil] ++ @no_names,
          do: refute(LocalVisitor.local_host?(host), inspect(host))
    end

    test "every header that names somebody else makes a visitor remote, and none makes one local" do
      for {name, headers} <- @tunnels do
        assert LocalVisitor.remote_header(headers) != nil, name
        refute LocalVisitor.local?("127.0.0.1", headers), name
      end

      for {name, headers} <- @local do
        assert LocalVisitor.remote_header(headers) == nil, name
        assert LocalVisitor.local?("127.0.0.1", headers) and LocalVisitor.local?("::1", headers), name
        for peer <- ["192.168.1.20", "", "unknown"], do: refute(LocalVisitor.local?(peer, headers), "#{name}, from '#{peer}'")
      end
    end

    test "a Host is read to its end" do
      for {host, name} <- [{"App.Example:8080", "app.example"}, {" localhost ", "localhost"}, {"localhost:", "localhost"}, {"[::1]:", "::1"}, {"192.168.1.5:80", "192.168.1.5"}, {"münchen.example", "münchen.example"}, {"my_app-1.test", "my_app-1.test"}],
          do: assert(LocalVisitor.host_name(host) == name, host)

      for host <- @no_names -- ["localhost.", ".localhost", "[::1]]"], do: assert(LocalVisitor.host_name(host) == nil, inspect(host))
      for ip <- ["127.0.0.1", "::1", "2001:db8::1", "::ffff:1.2.3.4"], do: assert(LocalVisitor.ip?(ip), ip)
      for text <- ["127.1", "localhost", "", "::1%lo0", "1.2.3.4.5"], do: refute(LocalVisitor.ip?(text), text)
      # (without a Host there is nothing to compare the name with)
      assert LocalVisitor.remote_header(%{"x-forwarded-host" => "no name"}) != nil
    end

    test "such a Host opens nothing", %{project: project} do
      users()
      client = project |> hot() |> AppTester.new()
      ComponentRegistry.set_debug(true)

      for host <- @no_names do
        assert {host, client |> overview(%{"host" => host}) |> status()} == {host, 403}
        assert {host, client |> quick(%{"host" => host}) |> status()} == {host, 403}
        assert {host, client |> schema(%{"host" => host}) |> status()} == {host, 403}
        refute client |> AppTester.get("/", %{"host" => host}) |> TestResponse.body() =~ "sourceMappingURL"
      end
    end

    test "a refusal names the header, the same one each time" do
      headers = [{"Fly-Client-IP", "203.0.113.1"}, {"X_Forwarded_For", "127.0.0.1"}, {"X-Real-IP", "203.0.113.2"}, {"X-Forwarded-For", "203.0.113.3"}]
      assert LocalVisitor.remote_header(headers) == "X-Forwarded-For: 203.0.113.3"
      assert LocalVisitor.remote_header(Enum.reverse(headers)) == "X-Forwarded-For: 203.0.113.3"
      # The name an app is known by, passed on by a proxy of this computer
      assert LocalVisitor.remote_header(%{"host" => "myapp.test", "x-forwarded-host" => "MyApp.test:443"}) == nil
      assert LocalVisitor.reason(%{}) == ""
      assert LocalVisitor.reason(%{"x-real-ip" => "203.0.113.9"}) =~ "(X-Real-Ip: 203.0.113.9)"
      assert String.length(LocalVisitor.reason(%{"x-forwarded-for" => String.duplicate("9", 5000)})) < 300
      assert String.valid?(LocalVisitor.reason(%{"x-forwarded-for" => <<255>>}))
    end

    test "a request made without an address is nobody's" do
      assert Request.new(path: "/").raw_peer == ""
      assert %Request{}.raw_peer == ""
      assert Request.new(raw_peer: nil).raw_peer == ""
      assert Request.new(ip: "127.0.0.1").raw_peer == "127.0.0.1"
      assert Request.new(headers: [{"X-Forwarded-For", "127.0.0.1"}, {"x-forwarded-for", "203.0.113.9"}]).headers == %{"x-forwarded-for" => "127.0.0.1, 203.0.113.9"}
      # For what isn't about the developer, the address is what it was
      assert Request.new(path: "/").ip == "127.0.0.1"
    end
  end

  describe "Studio" do
    test "are for this computer", %{project: project} do
      client = project |> hot() |> AppTester.new()

      for {name, headers} <- @local do
        assert client |> overview(headers) |> status() == 200, name
        assert client |> hmr(headers) |> status() == 200, name
      end

      # An allowed name isn't an allowed visitor
      Env.set("LYN_STUDIO_HOSTS", "abc.example-tunnel.dev,myapp.test")

      for {name, headers} <- @tunnels do
        assert client |> overview(headers) |> status() == 403, name
        assert client |> AppTester.get("/_lyn/studio", headers) |> status() == 403, name
      end

      assert client |> overview(%{"host" => "localhost", "x-real-ip" => "203.0.113.9"}) |> error() =~ "restricted to localhost unless an explicit guard is configured. This request is from another computer, or came through a proxy or tunnel (X-Real-Ip: 203.0.113.9)"
      behind = %{"host" => "myapp.test", "x-forwarded-for" => "127.0.0.1", "x-forwarded-host" => "myapp.test"}
      assert client |> overview(behind) |> status() == 200
      assert client |> hmr(behind) |> status() == 200
      for call <- [&overview/2, &hmr/2], do: assert(client |> call.(%{"host" => "evil.test"}) |> status() == 403)

      lan = AppTester.with_ip(client, "192.168.1.20")
      assert lan |> overview(%{"host" => "192.168.1.5:8080", "x-forwarded-for" => "127.0.0.1"}) |> status() == 403
    end

    test "compare allowed names whole", %{project: project} do
      Env.set("LYN_STUDIO_HOSTS", "myapp.test, tunnel.dev")
      Env.set("LYN_ADMIN_HOSTS", "myapp.test, tunnel.dev")
      client = project |> hot() |> AppTester.new()

      for {host, answer} <- [{"myapp.test", 200}, {"MyApp.test:8080", 200}, {"myapp.test.", 403}, {"evil-myapp.test", 403}, {"evil.tunnel.dev", 403}, {"myapp.test.evil.example", 403}, {"test", 403}, {"myapp", 403}, {"", 200}] do
        assert {host, answer} == {host, client |> overview(%{"host" => host}) |> status()}
        assert {host, answer} == {host, client |> schema(%{"host" => host}) |> status()}
      end
    end

    test "don't take their visitor from a trusted proxy's header", %{project: project} do
      Request.trust_proxies(["127.0.0.1", "192.168.1.0/24"])
      app = project |> hot()

      for peer <- ["192.168.1.20", "127.0.0.1"], path <- ["/_lyn/studio/api/overview", "/_lyn/admin/api/schema"] do
        headers = Map.merge(@studio_call, %{"x-lyn-admin" => "1", "host" => "localhost", "x-forwarded-for" => if(peer == "127.0.0.1", do: "203.0.113.9", else: "127.0.0.1")})
        assert App.handle(app, Request.new(path: path, raw_peer: peer, headers: headers)).status == 403, "#{peer} #{path}"
      end
    end

    test "with a guard, it decides, and pages reload for everybody", %{project: project} do
      guard = fn request -> Request.header(request, "x-key") == "k" end
      client = project |> hot(guard: guard) |> AppTester.new()
      {_, tunnel} = hd(@tunnels)
      assert client |> overview(Map.put(tunnel, "x-key", "k")) |> status() == 200
      assert client |> overview(tunnel) |> status() == 403
      assert client |> hmr(Map.put(tunnel, "x-key", "k")) |> status() == 200
      assert client |> hmr(tunnel) |> status() == 200
      assert client |> hmr(%{"host" => "localhost"}) |> status() == 200
      assert client |> AppTester.get("/", tunnel) |> TestResponse.body() =~ "lyn-hmr"
    end

    test "a Host that isn't text, or only begins like an address, is refused", %{project: project} do
      client = project |> hot() |> AppTester.new()

      for host <- [<<255, 254>>, "a\0b", "127.evil.example", "127.0.0.1.evil.test:8080"] do
        assert client |> overview(%{"host" => host}) |> status() == 403
        assert client |> schema(%{"host" => host}) |> status() == 403
        assert client |> quick(%{"host" => host}) |> status() == 403
      end
    end
  end

  describe "hot reloading" do
    @phone "192.168.1.20"

    # What it sends must stay this little: phones and visitors of a tunnel get it too
    test "tells a phone and visitors of a tunnel that a file changed, and nothing else", %{project: project, dir: dir} do
      client = project |> hot() |> AppTester.new()
      phone = AppTester.with_ip(client, @phone)
      at_ip = %{"host" => "192.168.1.5:8080"}
      Env.set("LYN_STUDIO_HOSTS", "abc.example-tunnel.dev")

      for {name, headers} <- @tunnels, do: assert(client |> hmr(headers) |> status() == 200, name)

      before = phone |> hmr(at_ip) |> TestResponse.json()
      File.write!(Path.join(dir, "ui/pages/index.lynx"), "def Index() do\n  <h1>Secret plans</h1>\nend\n")
      later = phone |> hmr(at_ip) |> TestResponse.json()
      assert before["code"] != later["code"] and before["css"] == later["css"]

      for answer <- [before, later] do
        assert answer |> Map.keys() |> Enum.sort() == ["code", "css"]
        for {_, print} <- answer, do: assert(print =~ ~r/\A[0-9a-f]{16}\z/)
      end

      body = phone |> AppTester.get("/", at_ip) |> TestResponse.body()
      assert body =~ "Secret plans" and body =~ ~s(<meta name="lyn-hmr" content="/_lyn/hmr">) and body =~ "part=hmr"
    end

    test "asks for a host of this computer, a number or an allowed name, and for no other site", %{project: project} do
      client = project |> hot() |> AppTester.new()

      for peer <- ["127.0.0.1", @phone],
          headers <- [
            %{"host" => "evil.test"},
            %{"host" => "127.evil.example"},
            %{"host" => "192.168.1.5", "origin" => "https://evil.test"},
            %{"host" => "192.168.1.5", "sec-fetch-site" => "cross-site"}
          ] do
        assert client |> AppTester.with_ip(peer) |> hmr(headers) |> status() == 403, inspect({peer, headers})
      end
    end

    test "opens nothing else to a phone", %{project: project} do
      phone = project |> hot() |> AppTester.new() |> AppTester.with_ip(@phone)
      at_ip = %{"host" => "192.168.1.5:8080"}
      assert phone |> hmr(at_ip) |> status() == 200
      assert phone |> overview(at_ip) |> status() == 403
      assert phone |> AppTester.get("/_lyn/studio", at_ip) |> status() == 403
      assert phone |> schema(at_ip) |> status() == 403
      users()
      assert phone |> quick(at_ip) |> status() == 403
    end
  end

  describe "source maps" do
    setup %{dir: dir} do
      File.write!(Path.join(dir, "ui/pages/index.lynx"), """
      defp secret_sum(n), do: n + 48151623

      def Index() do
        n = state(rem(secret_sum(0), 2))
        <button onClick={fn -> n = n + 1 end}>{n}</button>
      end
      """)

      {:ok, project: Project.from_dir(dir)}
    end

    # The page, and what is in its maps
    defp page(client, headers) do
      response = AppTester.get(client, "/", headers)
      assert status(response) == 200
      body = TestResponse.body(response)
      assert body =~ "__lyn.register("
      maps = ~r/sourceMappingURL=data:application\/json;charset=utf-8;base64,([A-Za-z0-9+\/=]+)/ |> Regex.scan(body) |> Enum.map(fn [_, map] -> Base.decode64!(map) end)
      {body, Enum.join(maps)}
    end

    defp refute_source(client, headers, name) do
      {body, maps} = page(client, headers)
      assert maps == "", name
      for text <- ["sourceMappingURL", "sourceURL", "48151623", "index.lynx"], do: refute(body =~ text, "#{name}: #{text}")
    end

    test "are in the developer's pages only", %{project: project} do
      client = project |> hot() |> AppTester.new()

      for {name, headers} <- @local do
        {_, maps} = page(client, headers)
        assert maps =~ "48151623", name
      end

      Env.set("LYN_STUDIO_HOSTS", "abc.example-tunnel.dev,myapp.test")
      for {name, headers} <- @tunnels, do: refute_source(client, headers, name)
      phone = AppTester.with_ip(client, "192.168.1.20")
      for host <- ["192.168.1.5:8080", "localhost", "myapp.test"], do: refute_source(phone, %{"host" => host, "x-forwarded-for" => "127.0.0.1"}, "a phone at #{host}")
      # (and one visitor's answer isn't the next one's)
      assert client |> page(%{"host" => "myapp.test"}) |> elem(1) =~ "48151623"
    end

    test "don't reach others through a cache, in either order", %{project: project, dir: dir} do
      test = self()

      # An app that lets caches keep its pages
      caching = fn request, next ->
        response = next.(request)
        send(test, {:inner, response.headers["Cache-Control"]})
        Response.with_headers(response, %{"cache-control" => "public, max-age=600", "ETag" => ~s("v1"), "Last-Modified" => "Wed, 23 Dec 2026 00:00:00 GMT"})
      end

      client = project |> App.new() |> App.use_middleware(caching) |> App.hot() |> AppTester.new()
      developer = %{"host" => "localhost"}
      {_, tunnel} = hd(@tunnels)

      # A cache in front, which keeps what it may
      ask = fn headers, kept ->
        response = kept || AppTester.get(client, "/", Map.put(headers, "if-none-match", ~s("v1")))
        assert status(response) == 200
        names = response.response.headers |> Map.new(fn {name, value} -> {String.downcase(name), value} end)
        if kept == nil, do: assert_received({:inner, "no-store"})
        {TestResponse.body(response) =~ "sourceMappingURL", names, if(names["cache-control"] =~ "no-store", do: nil, else: response)}
      end

      for order <- [[developer, tunnel, developer], [tunnel, developer, tunnel]] do
        Enum.reduce(order, nil, fn headers, kept ->
          {maps?, names, kept} = ask.(headers, kept)
          assert maps? == (headers == developer)
          assert names["cache-control"] == "no-store"
          for name <- ["etag", "last-modified", "expires"], do: refute(Map.has_key?(names, name))
          kept
        end)
      end

      # A page without a map is the same for everybody, and stays as the app says
      File.write!(Path.join(dir, "ui/pages/plain.lynx"), "def Plain() do\n  <p>Hi</p>\nend\n")
      assert client |> AppTester.get("/plain", developer) |> TestResponse.header("ETag") == ~s("v1")
    end

    test "aren't for a name that a website can point at this machine, also with a guard", %{project: project} do
      for opts <- [[], [guard: fn _ -> true end]], host <- ["evil.test", "127.evil.example", "127.0.0.1.evil.test", <<255>>] do
        project |> hot(opts) |> AppTester.new() |> refute_source(%{"host" => host}, inspect({opts, host}))
      end
    end

    test "aren't for others with --no-hot either, or where nobody knows who asks", %{project: project} do
      ComponentRegistry.set_debug(true)
      client = project |> App.new() |> AppTester.new()
      assert client |> page(%{"host" => "localhost"}) |> elem(1) =~ "48151623"
      {_, tunnel} = hd(@tunnels)
      refute_source(client, tunnel, "a tunnel")
      client |> AppTester.with_ip("192.168.1.20") |> refute_source(%{"host" => "192.168.1.5"}, "a phone")

      # In a view of Phoenix, say, also after a page for the developer in the same process
      assert client |> page(%{"host" => "localhost"}) |> elem(1) != ""
      Lyn.Integration.Islands.render("Index")
      scripts = Lyn.Integration.Islands.scripts()
      assert scripts =~ "__lyn.register("
      refute scripts =~ "sourceMappingURL"
    end
  end

  describe "the Admin Console without a sign-in" do
    test "is for this computer", %{project: project} do
      client = project |> hot() |> AppTester.new()
      for {name, headers} <- @local, do: assert(client |> schema(headers) |> status() == 200, name)
      for {name, headers} <- @tunnels, do: assert(client |> schema(headers) |> status() == 403, name)

      Env.set("LYN_ADMIN_HOSTS", "abc.example-tunnel.dev,myapp.test")
      {_, tunnel} = hd(@tunnels)
      refused = schema(client, tunnel)
      assert {status(refused), error(refused)} == {403, "Lyn Admin is restricted to localhost in dev mode unless an ability, authenticator, or guard is configured" <> LocalVisitor.reason(tunnel)}
      assert client |> AppTester.get("/_lyn/admin", tunnel) |> TestResponse.body() =~ "X-Forwarded-For: 203.0.113.9"
      # A name from /etc/hosts still works, and so does localhost
      assert client |> schema(%{"host" => "myapp.test"}) |> status() == 200
      assert client |> schema(%{"host" => "localhost"}) |> status() == 200
      assert client |> schema(%{"host" => "other.test"}) |> error() =~ "Host 'other.test'. Add LYN_ADMIN_HOSTS=other.test to .env"
      assert client |> AppTester.with_ip("192.168.1.20") |> schema(%{"host" => "localhost", "x-forwarded-for" => "127.0.0.1"}) |> status() == 403
    end

    test "also when require_login: false says that nobody signs in", %{project: project} do
      Env.set("LYN_ADMIN_PASSWORD", "supersecret")

      for opts <- [[], [authenticate: fn _, _ -> false end]] do
        client = project |> App.new() |> App.admin([require_login: false] ++ opts) |> AppTester.new()
        assert client |> schema(%{"host" => "localhost"}) |> status() == 200
        for {name, headers} <- @tunnels, do: assert(client |> schema(headers) |> status() == 403, name)
        assert client |> schema(%{"host" => "evil.test"}) |> status() == 403
      end
    end

    test "is nobody's in production, whatever require_login: says", %{project: project} do
      for {password, opts} <- [{"supersecret", []}, {nil, [authenticate: fn _, _ -> true end]}, {"supersecret", [authenticate: fn _, _ -> true end]}] do
        Env.reset()
        Env.set("LYN_ENV", "production")
        if password, do: Env.set("LYN_ADMIN_PASSWORD", password)
        client = project |> App.new() |> App.admin([require_login: false] ++ opts) |> AppTester.new()

        for headers <- [%{"host" => "localhost"}, %{"host" => "admin.example.com"}, @tunnels |> hd() |> elem(1)] do
          assert {opts, client |> schema(headers) |> status()} == {opts, 403}
          assert client |> AppTester.post("/_lyn/admin/api/invoke", %{"id" => "x"}, Map.merge(@admin_call, headers)) |> status() == 403
          page = AppTester.get(client, "/_lyn/admin", headers)
          assert status(page) == 403 and TestResponse.body(page) =~ "require_login: false needs a guard or an ability"
        end
      end
    end

    test "functions marked @admin follow it", %{project: project, dir: dir} do
      File.write!(Path.join(dir, "ui/pages/index.lynx"), """
      @admin group: "Ops"
      def purge() do
        "purged"
      end

      def Index() do
        <p onClick={fn -> purge() end}>x</p>
      end
      """)

      client = project |> hot() |> AppTester.new()
      call = fn headers -> client |> AppTester.rpc("LocalV.Ui.Pages.purge", [], headers) |> status() end
      assert call.(%{"host" => "localhost"}) == 200
      assert call.(%{"host" => "localhost", "x-forwarded-for" => "203.0.113.9"}) == 403
    end
  end

  describe "the quick sign-in" do
    test "is offered at this computer, under its own names", %{project: project} do
      users()
      client = project |> hot() |> AppTester.new()

      for {name, headers} <- @local do
        assert login_page(client, headers) =~ "Maya", name
        assert client |> quick(headers) |> status() == 200, name
      end

      others = @tunnels ++ [{"DNS rebinding", %{"host" => "evil.test"}}, {"a LAN address", %{"host" => "192.168.1.5"}}]

      # (the second time with the names that the refusal of an unknown Host asks for)
      for names <- [nil, "abc.example-tunnel.dev, evil.test"], {name, headers} <- others do
        if names, do: Env.set("LYN_ADMIN_HOSTS", names)
        refute login_page(client, headers) =~ "Maya", name
        response = quick(client, headers)
        assert {status(response), TestResponse.cookies(response)} == {403, []}, name
      end

      assert client |> AppTester.with_ip("192.168.1.20") |> quick(%{"host" => "localhost", "x-forwarded-for" => "127.0.0.1"}) |> status() == 403
    end

    test "tells the developer at another name where it works, and nobody else", %{project: project} do
      users()
      Env.set("LYN_ADMIN_HOSTS", "myapp.test,abc.example-tunnel.dev")
      client = project |> hot() |> AppTester.new()
      hint = ~s("openAtLocalhost":true)
      assert login_page(client, %{"host" => "myapp.test"}) =~ hint
      for headers <- [%{"host" => "localhost"}, %{"host" => "myapp.test", "x-forwarded-for" => "203.0.113.9"}, @tunnels |> hd() |> elem(1)], do: refute(login_page(client, headers) =~ hint)
      # (and it does work there)
      assert client |> quick(%{"host" => "localhost"}) |> status() == 200
    end

    test "isn't there once something else says who gets in", %{project: project} do
      users()

      for {name, value} <- [{"LYN_ADMIN_PASSWORD", "supersecret"}, {"LYN_ADMIN_PASSWORD_HASH", Auth.hash("supersecret")}] do
        Env.set(name, value)
        client = project |> hot() |> AppTester.new()

        for {case_name, headers} <- @local ++ @tunnels do
          refute login_page(client, headers) =~ "Maya", case_name
          assert client |> quick(headers) |> status() == 403, "#{name}, #{case_name}"
        end

        Env.reset()
      end

      for rule <- [[ability: "admin"], [guard: fn _ -> true end], [authenticate: fn _, _ -> false end]] do
        client = project |> App.new() |> App.admin([allow_loopback_dev: true] ++ rule) |> AppTester.new()
        assert client |> quick(%{"host" => "localhost"}) |> status() == 403, inspect(rule)
      end

      client = project |> hot() |> AppTester.new()
      assert client |> quick(%{"host" => "localhost"}) |> status() == 200
      Env.set("LYN_ENV", "production")
      assert client |> quick(%{"host" => "localhost"}) |> status() == 403
    end

    test "makes a session for this computer, that a password ends", %{project: project} do
      users()
      client = project |> hot() |> AppTester.new()
      here = %{"host" => "localhost"}
      sign_in = fn -> with_session(client, quick(client, here)) end

      dev = sign_in.()
      assert dev |> schema(here) |> status() == 200
      {_, rewritten} = Enum.at(@tunnels, 1)
      assert dev |> schema(rewritten) |> status() == 403
      assert dev |> schema(here) |> status() == 401, "its cookie was used from elsewhere"

      dev = sign_in.()
      Env.set("LYN_ADMIN_PASSWORD", "supersecret")
      assert dev |> schema(here) |> status() == 401
      Env.reset()
      assert dev |> schema(here) |> status() == 401, "it is over, not on hold"

      # Not at a name that is only allowed, either
      dev = sign_in.()
      Env.set("LYN_ADMIN_HOSTS", "myapp.test")
      assert dev |> schema(%{"host" => "myapp.test"}) |> status() == 401
    end

    test "ends together with the sign-in to the app that came with it", %{project: project} do
      users()
      client = project |> hot() |> AppTester.new()
      dev = with_session(client, quick(client, %{"host" => "localhost"}))
      assert signed_in_as(dev) == 1
      Env.set("LYN_ADMIN_PASSWORD", "supersecret")
      assert dev |> schema(%{"host" => "localhost"}) |> status() == 401
      assert signed_in_as(dev) == nil

      # With an ability instead, its account doesn't get in by that sign-in
      Env.reset()
      dev = with_session(client, quick(client, %{"host" => "localhost"}))
      Auth.define_gate("console", fn _ -> true end)
      own = %{dev | app: project |> App.new() |> App.admin(ability: "console")}
      assert own |> schema(%{"host" => "localhost"}) |> status() == 401
    end

    test "sessions from before 0.4.1 are over, and other people's sign-ins stay", %{project: project} do
      users()
      client = project |> hot() |> AppTester.new()

      for source <- [%{"kind" => "dev"}, %{"kind" => "dev", "id" => 1}] do
        old = session(client, fn -> Session.put("_lyn_admin_auth", %{"user" => %{"id" => 1, "role" => "admin"}, "source" => source}) end)
        assert old |> schema(%{"host" => "localhost"}) |> status() == 401
      end

      # Whoever else is signed in to the app in that browser stays so
      other = session(client, fn -> Auth.login(%{"id" => 2, "name" => "Bo"}); Session.put("_lyn_admin_auth", %{"user" => %{"id" => 1}, "source" => %{"kind" => "dev", "id" => 1}}) end)
      assert other |> schema(%{"host" => "localhost"}) |> status() == 401
      assert signed_in_as(other) == 2

      own = project |> App.new() |> App.admin(authenticate: fn _, password -> password == "pw" end) |> AppTester.new()
      {_, tunnel} = hd(@tunnels)
      response = AppTester.post(own, "/_lyn/admin/api/login", %{"identity" => "ops", "password" => "pw"}, @admin_call)
      assert status(response) == 200
      for headers <- [%{"host" => "localhost"}, tunnel], do: assert(own |> with_session(response) |> schema(headers) |> status() == 200)
    end

    defp session(client, fun) do
      State.reset_request_state()
      fun.()
      Session.save()
      AppTester.with_cookie(client, Session.cookie_name(), Session.id())
    end

    defp signed_in_as(client) do
      State.reset_request_state()
      Session.load_from_request(%Request{cookies: client.cookies})
      Session.get("_lyn_auth_id")
    end
  end

  describe "a password in the environment" do
    test "leaves the check of Host on in development, and lets its owner in through a tunnel", %{project: project} do
      Env.set("LYN_ADMIN_PASSWORD", "supersecret")
      {_, tunnel} = hd(@tunnels)
      sign_in = fn client, headers -> AppTester.post(client, "/_lyn/admin/api/login", %{"identity" => "admin", "password" => "supersecret"}, Map.merge(@admin_call, headers)) end

      # (hot/2 before or after admin/2)
      for app <- [hot(project), project |> App.new() |> App.admin() |> App.hot()] do
        client = AppTester.new(app)
        for headers <- [tunnel, %{"host" => "evil.test"}], do: assert(client |> sign_in.(headers) |> status() == 403)

        for {name, headers} <- @local do
          RateLimiter.reset()
          assert client |> sign_in.(headers) |> status() == 200, name
        end

        assert client |> sign_in.(%{"host" => "192.168.1.5"}) |> status() == 200
      end

      Env.set("LYN_ADMIN_HOSTS", "abc.example-tunnel.dev")
      client = project |> hot() |> AppTester.new()
      response = sign_in.(client, tunnel)
      assert status(response) == 200
      assert client |> with_session(response) |> schema(tunnel) |> status() == 200
      assert client |> sign_in.(%{"host" => "localhost"}) |> status() == 200
    end

    test "an app's own rule, and production, answer at the names they did", %{project: project} do
      for rule <- [[ability: "admin"], [authenticate: fn _, _ -> true end]] do
        client = project |> App.new() |> App.admin(rule) |> App.hot() |> AppTester.new()
        assert client |> schema(%{"host" => "admin.example.com"}) |> status() == 401
      end

      Env.set("LYN_ENV", "production")
      Env.set("LYN_ADMIN_PASSWORD", "supersecret")
      client = project |> App.new() |> App.admin() |> AppTester.new()
      assert client |> schema(%{"host" => "admin.example.com"}) |> status() == 401
      Env.set("LYN_ADMIN_HOSTS", "admin.example.com")
      assert client |> schema(%{"host" => "admin.example.com"}) |> status() == 401
      assert client |> schema(%{"host" => "localhost"}) |> status() == 403
    end
  end

  # Lines are sent as they are
  defp raw(port, lines, path \\ "/_lyn/studio/api/overview", ip \\ {127, 0, 0, 1}, method \\ "GET") do
    case :gen_tcp.connect(ip, port, [:binary, active: false], 2000) do
      {:ok, sock} ->
        :ok = :gen_tcp.send(sock, Enum.map_join(["#{method} #{path} HTTP/1.1" | lines], "", &(&1 <> "\r\n")) <> "\r\n")
        answer = read_all(sock, "")
        :gen_tcp.close(sock)
        answer

      {:error, _} ->
        ""
    end
  end

  defp read_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 10_000) do
      {:ok, more} -> read_all(sock, acc <> more)
      {:error, _} -> acc
    end
  end

  defp code(answer), do: answer |> String.split(" ") |> Enum.at(1)

  defp lan_address do
    {:ok, interfaces} = :inet.getifaddrs()
    Enum.find(for({_, opts} <- interfaces, {:addr, {a, _, _, _} = ip} <- opts, a not in [0, 127, 169], do: ip), fn ip -> match?({:ok, _}, :gen_tcp.listen(0, ip: ip)) end)
  end

  describe "over a socket" do
    setup %{project: project} do
      users()
      {:ok, server} = Server.start(hot(project), port: 0)
      on_exit(fn -> Server.stop(server) end)
      {:ok, port: server.port}
    end

    @ok ["Host: localhost", "X-Lyn-Studio: 1", "X-Lyn-Admin: 1"]

    test "a forwarded header closes all of it", %{port: port} do
      ways = [
        {"GET", "/_lyn/studio", "200"},
        {"GET", "/_lyn/studio/api/overview", "200"},
        # (let in, but it says for whom)
        {"POST", "/_lyn/admin/api/dev-login", "422"},
        # (with a users table, the console wants a sign-in)
        {"GET", "/_lyn/admin/api/schema", "401"}
      ]

      for {method, path, here} <- ways do
        assert {path, port |> raw(@ok, path, {127, 0, 0, 1}, method) |> code()} == {path, here}
        assert {path, port |> raw(@ok ++ ["X-Forwarded-For: 127.0.0.1"], path, {127, 0, 0, 1}, method) |> code()} == {path, here}

        for line <- ["X-Forwarded-For: 203.0.113.9", "Forwarded: for=203.0.113.9", "Forwarded: for=127.0.0.1 for=203.0.113.9", "CF-Connecting-IP: 203.0.113.9", "X-Forwarded-Host: abc.example-tunnel.dev", "X-Original-Forwarded-For: 203.0.113.9", "X-FORWARDED-FOR:203.0.113.9"] do
          assert {path, line, port |> raw(@ok ++ [line], path, {127, 0, 0, 1}, method) |> code()} == {path, line, "403"}
        end
      end
    end

    test "a header sent twice, or under another spelling, hides nothing", %{port: port} do
      for name <- ["X-Forwarded-For", "x-forwarded-for", "X_Forwarded_For", "X.Forwarded.For"],
          lines <- [["#{name}: 127.0.0.1", "X-Forwarded-For: 203.0.113.9"], ["X-Forwarded-For: 203.0.113.9", "#{name}: 127.0.0.1"]] do
        assert {lines, port |> raw(@ok ++ lines) |> code()} == {lines, "403"}
      end
    end

    test "a request with a broken header line, or two Hosts, is a bad one", %{port: port} do
      remote = "X-Forwarded-For: 203.0.113.9"

      for lines <- [["X-A: b", " c", remote], ["X-A", remote], ["X-Forwarded-For:", " 127.0.0.1, 203.0.113.9"], ["X-Forwarded-For : 203.0.113.9"], ["X-A: b\nX-B: c", remote], [": x"], ["Host: localhost"], ["host: evil.test"]] do
        assert {lines, port |> raw(@ok ++ lines) |> code()} == {lines, "400"}
      end

      assert port |> raw(["Host: \xFF", "X-Lyn-Studio: 1"]) |> code() == "403"
      assert port |> raw(@ok ++ ["Cookie: a=1", "Cookie: b=2", "X-Empty:"]) |> code() == "200"
    end

    test "a connection that is gone has no address" do
      {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      assert Server.peer_ip(socket) == ""
      :gen_tcp.close(socket)
      assert Server.peer_ip(socket) == ""
    end
  end

  @tag timeout: 120_000
  test "`lynx serve --host=0.0.0.0` answers this computer only", %{dir: dir} do
    port = OsProcess.free_port()
    ebin = :lyn |> :code.lib_dir() |> to_string() |> Path.join("ebin")
    run = "Application.ensure_all_started(:lyn); Lyn.Cli.Application.main(System.argv())"
    args = ["--erl", "+Bd", "-pa", ebin, "-e", run, "--", "serve", dir, "--host=0.0.0.0", "--port=#{port}"]
    os = OsProcess.start(System.find_executable("elixir"), args, env: [{"LYN_ENV", nil}, {"APP_ENV", nil}, {"LYN_ADMIN_PASSWORD", nil}, {"LYN_ADMIN_PASSWORD_HASH", nil}])
    assert OsProcess.output(os, "_lyn/admin") =~ "Studio: http://localhost:#{port}/_lyn/studio\n  Admin:  http://localhost:#{port}/_lyn/admin"

    for path <- ["/_lyn/studio/api/overview", "/_lyn/admin/api/schema"] do
      assert {path, port |> raw(@ok, path) |> code()} == {path, "200"}
      assert {path, port |> raw(@ok ++ ["X-Forwarded-For: 203.0.113.9"], path) |> code()} == {path, "403"}

      if ip = lan_address() do
        for host <- ["localhost", to_string(:inet.ntoa(ip))] do
          lines = ["Host: #{host}", "X-Lyn-Studio: 1", "X-Lyn-Admin: 1", "X-Forwarded-For: 127.0.0.1"]
          assert {path, host, port |> raw(lines, path, ip) |> code()} == {path, host, "403"}
          assert port |> raw(lines, "/_lyn/hmr", ip) |> code() == "200"
        end
      end
    end
  end
end
