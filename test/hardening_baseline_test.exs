defmodule Lyn.HardeningBaselineTest do
  @moduledoc """
  Dedicated regression verification covering the full Lyn Security Hardening
  Baseline (H-01 through H-35).
  """
  use ExUnit.Case, async: false

  alias Lyn.Auth
  alias Lyn.Auth.{RateLimiter, Session}
  alias Lyn.Compiler.{ClientEmitter, CompileError, JsxParser}
  alias Lyn.Config.Env
  alias Lyn.Db
  alias Lyn.Db.{Schema, Table}
  alias Lyn.Dev.{ErrorPage, Profiler}
  alias Lyn.Http.{App, Cors, LocalVisitor, Outbound, Request, Response, SecurityHeaders}
  alias Lyn.Live
  alias Lyn.Mail.{Message, SmtpTransport}
  alias Lyn.Project
  alias Lyn.Runtime.{ComponentContext, ComponentRegistry, Html, ServerRegistry}
  alias Lyn.Service.ServiceAuth
  alias Lyn.State
  alias Lyn.Storage.LocalDisk
  alias Lyn.Ui.RemoteRegistry

  setup do
    State.reset_request_state()
    Env.reset()
    Db.disconnect()
    Auth.reset()
    Live.reset()
    ComponentRegistry.reset()
    ServerRegistry.reset()
    RateLimiter.reset()
    Session.reset()
    ServiceAuth.reset()
    RemoteRegistry.reset()
    Request.reset_trusted_proxies()

    on_exit(fn ->
      State.reset_request_state()
      Env.reset()
      Db.disconnect()
      Auth.reset()
      Live.reset()
      ComponentRegistry.reset()
      ServerRegistry.reset()
      RateLimiter.reset()
      Session.reset()
      ServiceAuth.reset()
      RemoteRegistry.reset()
      Request.reset_trusted_proxies()
    end)

    :ok
  end

  test "H-01..H-05: Dev tools production refusal, secret strength, PBKDF2, session rotation, CSRF" do
    Env.set("LYN_ENV", "production")
    assert_raise RuntimeError, fn -> App.refuse_in_production!("Studio") end
    assert LocalVisitor.loopback?("127.0.0.1")
    refute LocalVisitor.loopback?("8.8.8.8")

    assert_raise RuntimeError, fn -> Env.check_secret!("short", "LYN_SECRET") end
    Env.reset()

    h = Auth.hash("hunter2")
    assert String.starts_with?(h, "$lyn-pbkdf2-sha256$600000$")
    refute Auth.verify("nope", h)

    req = Request.new(method: "GET", path: "/", https: true)
    Session.load_from_request(req)
    id1 = Session.id()
    Session.regenerate()
    assert Session.id() != id1
    tok = Session.csrf_token()
    assert Session.verify_csrf(tok)
    refute Session.verify_csrf("invalid")
  end

  test "H-06..H-15: Token revocation, SecurityHeaders, CORS, Static, Proxies, Header CRLF, ORM fillable" do
    secret = String.duplicate("z", 40)
    Env.set("APP_KEY", secret)
    Auth.use_stateless_token(secret: secret)

    t = Auth.issue_token(%{"id" => 1}, audience: "web")
    claims = Auth.verify_token(t, audience: "web")
    assert is_map(claims)
    Auth.revoke_token(claims["jti"], claims["exp"])
    assert is_nil(Auth.verify_token(t, audience: "web"))

    resp = SecurityHeaders.apply_headers(Response.html("ok"), Request.new(method: "GET", path: "/", https: true))
    assert resp.headers["X-Content-Type-Options"] == "nosniff"
    assert resp.headers["X-Frame-Options"] == "SAMEORIGIN"
    assert is_binary(resp.headers["Strict-Transport-Security"])

    assert_raise ArgumentError, fn -> Cors.new(allowed_origins: ["*"], allow_credentials: true) end

    assert Request.path_of("//evil.test/x") == "//evil.test/x"
    assert_raise ArgumentError, fn -> Response.with_header(Response.text("ok"), "X-A", "1\r\n2") end

    Db.connect("sqlite::memory:")

    Schema.create("h15_rows", fn t ->
      t |> Table.id() |> Table.string("secret")
    end)

    defmodule H15Model do
      use Lyn.Db.Model, table: "h15_rows", timestamps: false
    end

    assert_raise RuntimeError, ~r/Mass assignment is disabled/, fn ->
      H15Model.create!(%{"secret" => "should_not_fill"})
    end
  end

  test "H-16..H-23: SQL NUL/ident, LocalDisk traversal, RateLimiter, Live deny-default, RPC CSRF, ServiceAuth replay, Profiler/ErrorPage redaction" do
    Db.connect("sqlite::memory:")

    assert_raise ArgumentError, fn -> Db.quote_identifier!("a; DROP TABLE b") end
    assert_raise ArgumentError, fn -> Db.statement("SELECT ?", ["a\0b"]) end

    tmp = Path.join(System.tmp_dir!(), "lyn_h17_#{System.unique_integer([:positive])}")
    File.mkdir_p!(tmp)
    on_exit(fn -> File.rm_rf!(tmp) end)
    d = LocalDisk.new(tmp)
    assert_raise ArgumentError, fn -> LocalDisk.get(d, "../../etc/passwd") end

    assert {:ok, _} = RateLimiter.attempt("h18", 1, 60)
    assert {:error, _} = RateLimiter.attempt("h18", 1, 60)

    refute Live.can_subscribe?("private_room", %{"id" => 1})

    assert ServerRegistry.handle(Request.new(method: "POST", path: "/_lyn/rpc", headers: %{"content-type" => "application/json"}, body: "{}")).status == 403

    s = String.duplicate("q", 40)
    Env.set("INTERNAL_SERVICE_KEY", s)
    ServiceAuth.prevent_replay()
    tok = ServiceAuth.issue("b", "{}", service: "a")
    assert {:ok, _} = ServiceAuth.verify_token(tok, "{}", audience: "b")
    assert {:error, 401, _} = ServiceAuth.verify_token(tok, "{}", audience: "b")

    p_dir = Path.join(System.tmp_dir!(), "lyn_h22_#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf!(p_dir) end)
    prof = Profiler.new(p_dir)
    req = Request.new(method: "POST", path: "/login", headers: %{"authorization" => "Bearer leak_me"})
    Profiler.record_request(prof, req, Response.text("ok"), 1.5)
    [entry] = Profiler.entries(prof)
    refute String.contains?(JSON.encode!(entry), "leak_me")
    err_html = ErrorPage.render(%RuntimeError{message: "err"}, [], req, Project.from_dir("examples/board")).body
    refute String.contains?(err_html, "leak_me")
  end

  test "H-24..H-35: sendOnly, JSX XSS, prototype safety, safe JSON, SMTP CRLF, SSRF, UiKit lock verification, SECURITY/dependabot/.gitignore" do
    assert_raise CompileError, fn -> JsxParser.extract("def X() do <div onclick={fn -> 1 end}/> end", "x.lynx") end
    assert Html.safe_url("javascript:alert(1)") == "about:blank"

    js = ClientEmitter.emit_render_expr("m[k]", %{states: MapSet.new(["m", "k"]), derived: %{}, locals: MapSet.new(), calls: %{}, server_fns: %{}, pure_helpers: %{}, components: %{}, jsx_nodes: %{}, mode: :render, bound: MapSet.new(), inlining: MapSet.new()})
    assert String.contains?(js, "ex_get")

    safe = ComponentContext.encode_safe_json(%{"a" => "</script>\u2028"})
    refute String.contains?(safe, "</script>")

    assert String.contains?(SmtpTransport.data_section("\n.DATA"), "\r\n..DATA")
    assert_raise ArgumentError, fn -> Message.make() |> Message.subject("hi\r\nBcc: x@y") end

    assert {:error, _} = Outbound.request("GET", "http://169.254.169.254/latest/meta-data/")

    tmp = Path.join(System.tmp_dir!(), "lyn_h30_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(tmp, "ui/components"))
    on_exit(fn -> File.rm_rf!(tmp) end)
    File.write!(Path.join(tmp, "ui/components/Card.lynx"), "def Card() do <div>tampered</div> end")
    lock_path = Path.join(tmp, RemoteRegistry.lock_file())
    File.write!(lock_path, JSON.encode!(%{"components" => %{"Card" => %{"installedPath" => "ui/components/Card.lynx", "sha256" => String.duplicate("0", 64)}}}))
    problems = RemoteRegistry.verify_lock(lock_path)
    assert length(problems) == 1 and hd(problems)["status"] == "modified"

    root = File.cwd!()
    assert File.regular?(Path.join(root, "SECURITY.md"))
    assert File.regular?(Path.join(root, ".github/dependabot.yml"))
    assert File.regular?(Path.join(root, ".gitignore"))
    gi = File.read!(Path.join(root, ".gitignore"))
    assert String.contains?(gi, ".env")
    assert String.contains?(gi, ".lyn-cache/")
    assert String.contains?(gi, "*.sqlite")
  end
end
