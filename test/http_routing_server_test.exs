defmodule Lyn.HttpRoutingServerTest do
  use ExUnit.Case, async: false

  alias Lyn.Config.Env
  alias Lyn.Http.{App, Cors, Pipeline, Request, Response, SecurityHeaders, Server}
  alias Lyn.Integration.Islands
  alias Lyn.Project
  alias Lyn.Runtime.{BrowserRuntime, ComponentRegistry, ServerRegistry}
  alias Lyn.State
  alias Lyn.Testing.{AppTester, TestResponse}

  setup do
    State.reset_request_state()
    Env.reset()
    ComponentRegistry.reset()
    ServerRegistry.reset()
    Request.reset_trusted_proxies()

    on_exit(fn ->
      State.reset_request_state()
      Env.reset()
      ComponentRegistry.reset()
      ServerRegistry.reset()
      Request.reset_trusted_proxies()
    end)

    :ok
  end

  describe "Browser runtime files: versioned links and caching" do
    test "pages link each part with ?v=<hash>, and only that address is kept for good" do
      dir = Path.join(System.tmp_dir!(), "lyn_rt_#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join(dir, "ui/pages"))
      on_exit(fn -> File.rm_rf!(dir) end)
      File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "App.Ui"}, "cache": ".lyn-cache", "navigation": "spa"}))
      File.write!(Path.join(dir, "ui/pages/index.lynx"), "def Index() do\n  <p>hi</p>\nend\n")

      t = dir |> Project.from_dir() |> App.new() |> App.hot() |> AppTester.new()
      v = BrowserRuntime.version()
      body = AppTester.get(t, "/") |> TestResponse.body()
      links = Regex.scan(~r/src="([^"]*lyn\.js[^"]*)"/, body) |> Enum.map(fn [_, u] -> String.replace(u, "&amp;", "&") end)
      assert links == ["/_lyn/lyn.js?v=#{v}", "/_lyn/lyn.js?part=nav&v=#{v}", "/_lyn/lyn.js?part=hmr&v=#{v}"]

      cache = fn uri ->
        r = AppTester.get(t, uri)
        assert TestResponse.status(r) == 200
        TestResponse.header(r, "Cache-Control")
      end

      for link <- links do
        assert cache.(link) == "public, max-age=31536000, immutable"
        assert cache.(String.replace(link, v, "000000000000")) == "no-cache"
        assert cache.(String.replace(link, ~r/[?&]v=.*/, "")) == "no-cache"
      end
    end
  end

  describe "Request & Response security hardening" do
    test "H-09: no address of a page leads to another site, whatever a browser leaves out of it" do
      dir = Lyn.Test.DevApp.folder(%{"lyn.json" => "{}", "ui/pages/index.lynx" => "def Index(), do: <p>Hi</p>\n"})
      client = Lyn.Project.from_dir(dir) |> App.new() |> AppTester.new()

      for path <- ["//evil.example", "/\\evil.example", "/\t/evil.example", "/\n/evil.example", "/\r\n//evil.example/", "/\0/evil.example", "/\t\\evil.example", "\t//evil.example", "/ /evil.example"] do
        response = AppTester.get(client, path)
        location = TestResponse.header(response, "location")
        assert {path, 308} == {path, TestResponse.status(response)}
        # (as a browser reads it: without tabs and line ends, and with \\ as /)
        refute location =~ ~r/[\x00-\x20\\]/
        assert location =~ ~r/\A\/[^\/]/
      end

      assert TestResponse.header(AppTester.get(client, "/a//b/?x=1&y=%0A"), "location") == "/a/b?x=1&y=%0A"
      assert TestResponse.status(AppTester.get(client, "/%09/evil.example")) == 404
    end

    test "H-13/H-14: preserves // paths, trusted proxy right-to-left IP, and rejects CR/LF/NUL headers" do
      assert Request.path_of("//evil.com/x") == "//evil.com/x"

      Request.trust_proxies(["10.0.0.1"])
      assert Request.client_ip("10.0.0.1", "198.51.100.7, 203.0.113.5, 10.0.0.1") == "203.0.113.5"

      assert_raise ArgumentError, ~r/CR\/LF\/NUL/, fn ->
        Response.text("ok") |> Response.with_header("X-Test", "bad\r\nEvil: 1")
      end
    end

    test "H-08/H-09: SecurityHeaders defaults + HTTPS HSTS and Cors origin rules" do
      req_https = Request.new(method: "GET", path: "/", https: true)
      resp = SecurityHeaders.apply_headers(Response.html("<p>ok</p>"), req_https)
      assert resp.headers["X-Content-Type-Options"] == "nosniff"
      assert resp.headers["X-Frame-Options"] == "SAMEORIGIN"
      assert resp.headers["Referrer-Policy"] == "strict-origin-when-cross-origin"
      assert resp.headers["Cross-Origin-Opener-Policy"] == "same-origin"
      assert String.contains?(resp.headers["Strict-Transport-Security"], "max-age=")

      assert_raise ArgumentError, fn ->
        Cors.new(allowed_origins: ["*"], allow_credentials: true)
      end

      mw = Cors.new(allowed_origins: ["https://app.test"], allow_credentials: true)
      cors_req = Request.new(method: "OPTIONS", path: "/api/x", headers: %{"origin" => "https://app.test", "access-control-request-method" => "POST"})
      cors_resp = Pipeline.run(cors_req, [mw], fn _ -> Response.text("ok") end)
      assert cors_resp.status == 204
      assert cors_resp.headers["Access-Control-Allow-Origin"] == "https://app.test"
      assert cors_resp.headers["Access-Control-Allow-Credentials"] == "true"
    end
  end

  describe "H-10 static files & live TCP HTTP Server" do
    test "blocks traversal, double-encoded .., dotfiles, and symlink escape while serving valid files" do
      pub = Path.join(System.tmp_dir!(), "lyn_pub_#{System.unique_integer([:positive])}")
      outside = Path.join(System.tmp_dir!(), "lyn_out_#{System.unique_integer([:positive])}.txt")
      File.mkdir_p!(Path.join(pub, ".well-known"))
      File.write!(Path.join(pub, "app.css"), "body{color:red}")
      File.write!(Path.join(pub, ".env"), "SECRET=1")
      File.write!(Path.join(pub, ".well-known/security.txt"), "Contact: mailto:sec@test")
      File.write!(outside, "OUTSIDE_SECRET")
      File.ln_s!(outside, Path.join(pub, "escape.txt"))

      on_exit(fn ->
        File.rm_rf!(pub)
        File.rm(outside)
      end)

      assert App.serve_static_file(pub, Request.new(method: "GET", path: "/app.css")).status == 200
      assert App.serve_static_file(pub, Request.new(method: "GET", path: "/.well-known/security.txt")).status == 200
      assert App.serve_static_file(pub, Request.new(method: "GET", path: "/.env")).status == 403
      assert App.serve_static_file(pub, Request.new(method: "GET", path: "/%2e%2e/etc/passwd")).status == 403
      assert App.serve_static_file(pub, Request.new(method: "GET", path: "/escape.txt")).status == 403
    end

    test "real :gen_tcp HTTP server serves GET /, runtime JS, and enforces H-11 413 body cap" do
      proj = Project.from_file("examples/app.lynx")
      Project.boot(proj)
      app = App.new(proj)

      port = 18_400 + rem(System.unique_integer([:positive]), 4000)
      {:ok, srv} = Server.start(app, host: "127.0.0.1", port: port, max_body_bytes: 256)
      on_exit(fn -> Server.stop(srv) end)

      {:ok, sock} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 2000)
      :ok = :gen_tcp.send(sock, "GET / HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n")
      raw = recv_all(sock, "")
      :gen_tcp.close(sock)
      assert String.starts_with?(raw, "HTTP/1.1 200")
      assert String.contains?(raw, "Lyn Showcase")

      {:ok, sock2} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 2000)
      :ok = :gen_tcp.send(sock2, "POST /_lyn/rpc HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nContent-Length: 9999\r\nConnection: close\r\n\r\n")
      raw2 = recv_all(sock2, "")
      :gen_tcp.close(sock2)
      assert String.starts_with?(raw2, "HTTP/1.1 413")
    end

    test "Islands integration mounts single island with head & body scripts" do
      proj = Project.from_file("examples/app.lynx")
      Project.boot(proj)
      html = Islands.render("App.App", %{})
      assert String.contains?(html, "data-pe-comp=\"App.Counter\"")
      assert String.contains?(Islands.scripts(), "window.__lyn")
    end
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 2000) do
      {:ok, chunk} -> recv_all(sock, acc <> chunk)
      {:error, :closed} -> acc
    end
  end
end
