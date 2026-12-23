defmodule Lyn.CallsAndEndpointsTest.Closed do
  def call(req, next), do: if(Lyn.Http.Request.header(req, "x-closed"), do: Lyn.Http.Response.text("Closed today", 423), else: next.(req))
end

defmodule Lyn.CallsAndEndpointsTest.Cached do
  def call(_req, _next, answer), do: Lyn.Http.Response.make(answer, "application/json", 200)
end

defmodule Lyn.CallsAndEndpointsTest do
  @moduledoc "What a call from the browser, an address of an API, a file and a live channel take, and what they answer to everything else."
  use ExUnit.Case, async: false

  alias Lyn.{Auth, Db, Live}
  alias Lyn.Http.{App, Cors, Request, Response, UploadedFile}
  alias Lyn.Runtime.{RpcError, ServerRegistry}
  alias Lyn.Test.DevApp
  alias Lyn.Testing.{AppTester, TestResponse}

  @source ~S'''
  alias Lyn.CallsAndEndpointsTest.{Cached, Closed}

  def add(a :: integer, b :: integer \\ 1) do
    a + b
  end

  def kinds(f :: float, s :: string, b :: boolean, l :: list, m :: map, n :: integer | nil \\ nil) do
    %{f: f, s: s, b: b, l: l, m: m, n: n, kind: :done}
  end

  def nothing_there() do
    exit(:gone)
  end

  def refuse() do
    raise Lyn.Runtime.RpcError.new("No more of these", 409, %{"left" => 0})
  end

  @auth true
  def mine() do
    Lyn.Auth.user()["name"]
  end

  @auth "refund"
  def refund() do
    "done"
  end

  @permission "orders.see"
  def orders() do
    "orders"
  end

  @rate_limit max: 1, decay: 60, by: :who
  def once(who) do
    who
  end

  @middleware Closed
  def guarded() do
    "open"
  end

  @middleware {Cached, "{\"from\":\"cache\"}"}
  def cached() do
    "fresh"
  end

  @middleware {Cached, "no json"}
  def cached_text() do
    "fresh"
  end

  def Index() do
    x = state(nil)

    <main>
      <button onClick={fn -> x = add(1, 2) end}>{x}</button>
      <button onClick={fn -> x = kinds(1.5, "s", true, [], %{}) end}>k</button>
      <button onClick={fn -> x = nothing_there() end}>e</button>
      <button onClick={fn -> x = refuse() end}>r</button>
      <button onClick={fn -> x = mine() end}>m</button>
      <button onClick={fn -> x = refund() end}>f</button>
      <button onClick={fn -> x = orders() end}>o</button>
      <button onClick={fn -> x = once("a") end}>1</button>
      <button onClick={fn -> x = guarded() end}>g</button>
      <button onClick={fn -> x = cached() end}>c</button>
      <button onClick={fn -> x = cached_text() end}>c</button>
    </main>
  end
  '''

  @api ~S'''
  @route "/api/items/{id}"
  def item(id :: integer, full :: boolean \\ false) do
    if id == 0, do: nil, else: %{"id" => id, "full" => full}
  end

  @route "/api/items/{id}", method: :put
  def change(id :: integer, name :: string, note :: string | nil \\ nil) do
    %{"id" => id, "name" => name, "note" => note}
  end

  @route "/api/files", method: :post
  def upload(file :: UploadedFile, label :: string \\ "none") do
    %{"name" => file.name, "size" => file.size, "label" => label}
  end

  @route "/api/raw", method: :post
  def raw(request) do
    Lyn.Http.Response.text("got " <> request.body, 201)
  end

  @route "/api/fails"
  def fails(how :: string) do
    case how do
      "rule" -> Lyn.Validation.Validator.validate!(%{"a" => ""}, %{"a" => "required"})
      "told" -> raise Lyn.Runtime.RpcError.new("Too late", 410, %{"since" => 1})
      "plain" -> raise Lyn.Runtime.RpcError.new("Too early", 425)
      "exit" -> exit(:gone)
    end
  end

  @route "/api/one"
  @rate_limit max: 1, decay: 60
  @rate_limit max: 5, decay: 3600
  def one() do
    "1"
  end

  @route "/api/mine"
  @auth true
  def mine() do
    "mine"
  end

  @route "/api/refund"
  @auth "refund"
  def refund() do
    "refund"
  end
  '''

  setup do
    DevApp.reset()
    dir = DevApp.folder(%{"lyn.json" => ~s({"sources": {"ui": "Calls.Ui"}}), "ui/pages/index.lynx" => @source, "ui/api.lynx" => @api})
    {:ok, dir: dir, client: dir |> Lyn.Project.from_dir() |> App.new() |> AppTester.new()}
  end

  defp f(name), do: "Calls.Ui.Pages." <> name
  defp call(client, name, args), do: client |> AppTester.rpc(f(name), args) |> then(&{TestResponse.status(&1), TestResponse.json(&1)})
  defp post(client, body, headers), do: client |> AppTester.request("POST", "/_lyn/rpc", body, headers) |> then(&{TestResponse.status(&1), TestResponse.json(&1)["error"]})
  defp said(response), do: {TestResponse.status(response), TestResponse.json(response)}

  describe "a call from the browser" do
    test "is only taken as Lyn's own script sends it", %{client: client} do
      ok = %{"content-type" => "application/json", "x-lyn-rpc" => "1", "host" => "app.example.com"}
      body = JSON.encode!(%{"fn" => f("add"), "args" => [1, 2]})

      assert post(client, body, ok) == {200, nil}
      assert post(client, body, Map.merge(ok, %{"origin" => "http://app.example.com", "sec-fetch-site" => "same-origin"})) == {200, nil}
      assert TestResponse.status(AppTester.get(client, "/_lyn/rpc")) == 405
      assert post(client, body, %{ok | "content-type" => "text/plain"}) == {415, "Content-Type must be application/json"}
      assert post(client, body, Map.delete(ok, "x-lyn-rpc")) == {403, "Missing X-Lyn-Rpc header"}
      assert post(client, body, Map.put(ok, "sec-fetch-site", "cross-site")) == {403, "Cross-site RPC request blocked"}

      for origin <- ["http://else.example.com", "http://app.example.com:8080", "null", "nonsense"] do
        assert post(client, body, Map.put(ok, "origin", origin)) == {403, "Origin mismatch"}
      end

      for {host, origin, status} <- [{"[::1]:8000", "http://[::1]:8000", 200}, {"[::1]", "http://[::1]", 200}, {"[::1", "http://[::1]", 403}, {"a:b", "http://a", 403}, {"a:81", "http://a:81", 200}] do
        assert {^status, _} = post(client, body, Map.merge(ok, %{"host" => host, "origin" => origin}))
      end

      assert post(client, body, Map.put(ok, "content-length", "99999999")) == {413, "Request body too large"}
      assert post(client, ~s({"fn":"#{String.duplicate("x", ServerRegistry.max_body_bytes())}"}), ok) == {413, "Request body too large"}
      assert post(client, "{", ok) == {400, "Invalid JSON RPC body"}
      assert post(client, "[]", ok) == {400, "Invalid JSON RPC body"}
      assert post(client, "{}", ok) == {400, "Missing 'fn' in RPC payload"}
      assert {400, "JSON nesting depth exceeds" <> _} = post(client, String.duplicate("[", 200), ok)
      # (what stands in a text isn't depth)
      assert {404, _} = post(client, JSON.encode!(%{"fn" => "x", "args" => [String.duplicate("[\"\\", 200)]}), ok)
      assert post(client, ~s({"fn":"no name!"}), ok) == {404, "Server function 'no name!' not found"}
      assert post(client, JSON.encode!(%{"fn" => f("add"), "args" => "1"}), ok) == {400, "RPC 'args' must be a list or object"}
    end

    test "several in one go each get their own answer", %{client: client} do
      ok = %{"content-type" => "application/json", "x-lyn-rpc" => "1"}
      send_all = fn calls -> client |> AppTester.request("POST", "/_lyn/rpc", JSON.encode!(%{"batch" => calls}), ok) |> said() end

      assert {200, %{"ok" => true, "results" => results}} =
               send_all.([%{"fn" => f("add"), "args" => [1]}, %{"fn" => f("refuse")}, %{"fn" => f("nope")}, %{"what" => 1}])

      assert results == [
               %{"ok" => true, "result" => 2},
               %{"ok" => false, "error" => "No more of these", "status" => 409, "data" => %{"left" => 0}},
               %{"ok" => false, "error" => "Server function '#{f("nope")}' not found", "status" => 404},
               %{"ok" => false, "error" => "Invalid batch entry", "status" => 400}
             ]

      assert {400, %{"error" => "Batch cannot be empty"}} = send_all.([])
      assert {400, %{"error" => "Batch exceeds" <> _}} = send_all.(List.duplicate(%{"fn" => f("add"), "args" => [1]}, 200))
    end

    test "gives each parameter a value of its type, or is refused", %{client: client} do
      assert call(client, "add", [2]) == {200, %{"ok" => true, "result" => 3}}
      assert call(client, "add", [2.0, 3]) == {200, %{"ok" => true, "result" => 5}}
      assert call(client, "add", %{"b" => 5, "a" => 1}) == {200, %{"ok" => true, "result" => 6}}
      assert call(client, "add", %{"a" => 1}) == {200, %{"ok" => true, "result" => 2}}

      for {args, message} <- [
            {[], "Too few arguments for #{f("add")}(): expected at least 1, got 0"},
            {[1, 2, 3], "Too many arguments for #{f("add")}(): expected at most 2, got 3"},
            {["1"], "Argument 'a' must be an integer"},
            {[1.5], "Argument 'a' must be an integer"},
            {[nil], "Argument 'a' cannot be null (expected integer)"},
            {%{"c" => 1}, "Unknown named argument(s) for #{f("add")}(): c"},
            {%{"b" => 1}, "Missing required argument 'a' for #{f("add")}()"}
          ] do
        assert {400, %{"ok" => false, "error" => ^message}} = call(client, "add", args)
      end

      assert call(client, "kinds", [2, "s", true, %{"x" => 1}, %{}, nil]) ==
               {200, %{"ok" => true, "result" => %{"f" => 2.0, "s" => "s", "b" => true, "l" => %{"x" => 1}, "m" => %{}, "n" => nil, "kind" => "done"}}}

      # (2 == 2.0, but not to a guard like is_float/1)
      assert {200, %{"result" => %{"f" => f}}} = call(client, "kinds", [2, "s", true, [], %{}])
      assert is_float(f)

      good = [1.5, "s", true, [1], %{}]

      for {at, bad, message} <- [
            {0, "1.5", "Argument 'f' must be a float"},
            {1, 7, "Argument 's' must be a string"},
            {2, 1, "Argument 'b' must be a boolean"},
            {3, "x", "Argument 'l' must be a list/array"},
            {4, [1], "Argument 'm' must be a map/object"}
          ] do
        assert {400, %{"error" => ^message}} = call(client, "kinds", List.replace_at(good, at, bad))
      end
    end

    test "meets the guards of its function", %{client: client} do
      Auth.configure(user_resolver: fn id -> %{"id" => id, "name" => Enum.at(["", "Ada", "Bob"], id)} end)
      Auth.define_gate("refund", fn user -> user["name"] == "Ada" end)
      ada = AppTester.acting_as(client, %{"id" => 1, "name" => "Ada"})
      bob = AppTester.acting_as(client, %{"id" => 2, "name" => "Bob"})

      assert {401, %{"error" => "Unauthenticated"}} = call(client, "mine", [])
      assert {200, %{"result" => "Ada"}} = call(ada, "mine", [])
      assert {401, _} = call(client, "refund", [])
      assert {403, %{"error" => "Forbidden"}} = call(bob, "refund", [])
      assert {200, %{"result" => "done"}} = call(ada, "refund", [])
      assert {401, _} = call(client, "orders", [])
      assert {403, %{"error" => "Missing permission 'orders.see'"}} = call(ada, "orders", [])

      # Whatever the case and the spaces, it is the same one
      assert {200, _} = call(client, "once", ["Ada@x.io"])
      assert {429, %{"error" => "Too Many Requests", "data" => %{"retryAfter" => seconds}}} = call(client, "once", [" ada@X.io "])
      assert seconds in 1..60
      for value <- [true, false, nil, 7, [1], %{"a" => 1}], do: assert({{200, _}, {429, _}} = {call(client, "once", [value]), call(client, "once", [value])})
    end

    test "passes the middleware of its function, which may answer itself", %{client: client} do
      assert call(client, "guarded", []) == {200, %{"ok" => true, "result" => "open"}}
      assert {423, %{"error" => "Closed today"}} = client |> AppTester.with_header("x-closed", "1") |> call("guarded", [])
      assert call(client, "cached", []) == {200, %{"ok" => true, "result" => %{"from" => "cache"}}}
      assert call(client, "cached_text", []) == {200, %{"ok" => true, "result" => nil}}
    end

    test "that ends otherwise is told to the app, which can make an answer of it", %{client: client} do
      me = self()
      ServerRegistry.configure(logger: fn e, context -> send(me, {:logged, e, context}) end)
      assert {500, %{"ok" => false, "error" => _}} = call(client, "nothing_there", [])
      assert_received {:logged, _, "RPC Calls.Ui.Pages.nothing_there"}

      ServerRegistry.configure(exception_mapper: fn _ -> RpcError.new("Come back later", 503, %{"in" => 5}) end)
      assert call(client, "nothing_there", []) == {503, %{"ok" => false, "error" => "Come back later", "data" => %{"in" => 5}}}
      refute_received {:logged, _, _}

      ServerRegistry.configure(guard: fn name, args -> name == f("add") and args == [1] end)
      assert {200, _} = call(client, "add", [1])
      assert {403, %{"error" => "Forbidden"}} = call(client, "add", [2])
    end
  end

  describe "an address of an API" do
    test "takes its values from the path, the query and the body", %{client: client} do
      assert client |> AppTester.get("/api/items/3?full=true") |> said() == {200, %{"id" => 3, "full" => true}}
      assert client |> AppTester.get("/api/items/0") |> TestResponse.status() == 204
      head = AppTester.request(client, "HEAD", "/api/items/3")
      assert {TestResponse.status(head), TestResponse.body(head)} == {200, ""}
      assert {400, %{"error" => "Invalid value for parameter 'full'"}} = client |> AppTester.get("/api/items/3?full=perhaps") |> said()

      json = %{"content-type" => "application/json"}
      put = fn body, headers -> client |> AppTester.request("PUT", "/api/items/3", body, headers) |> said() end
      assert put.(~s({"name":"n","note":null}), json) == {200, %{"id" => 3, "name" => "n", "note" => nil}}
      assert put.(~s({"name":"n"}), %{"content-type" => "application/vnd.api+json"}) == {200, %{"id" => 3, "name" => "n", "note" => nil}}
      assert put.(~s({}), json) == {400, %{"error" => "Missing required parameter 'name'"}}
      assert put.(~s({"name":7}), json) == {400, %{"error" => "Invalid value for parameter 'name'"}}
      assert put.(~s({"name":"n","id":4}), json) == {400, %{"error" => "Body parameters cannot override URL path parameters"}}
      assert put.("[1]", json) == {400, %{"error" => "Request body must be a valid JSON object"}}
      assert put.(String.duplicate("[", 100), json) == {400, %{"error" => "JSON nesting depth exceeded"}}
      assert put.("name=n", %{"content-type" => "application/x-www-form-urlencoded"}) == {415, %{"error" => "Unsupported Media Type"}}
      assert put.(~s({"name":"#{String.duplicate("x", ServerRegistry.max_body_bytes())}"}), json) == {413, %{"error" => "Payload Too Large"}}
      assert put.("", %{"sec-fetch-site" => "cross-site"}) == {403, %{"error" => "Cross-site request blocked"}}
    end

    test "says which methods it knows", %{client: client} do
      options = AppTester.request(client, "OPTIONS", "/api/items/3")
      assert {TestResponse.status(options), TestResponse.header(options, "allow")} == {204, "GET, OPTIONS, PUT"}
      other = AppTester.delete(client, "/api/items/3")
      assert {TestResponse.status(other), TestResponse.header(other, "allow")} == {405, "GET, OPTIONS, PUT"}
      assert client |> AppTester.get("/api/raw") |> TestResponse.status() == 404
    end

    test "takes files and whole requests", %{client: client} do
      file = UploadedFile.fake("a.txt", "hello", "text/plain")
      assert {200, %{"name" => "a.txt", "size" => 5, "label" => "mine"}} = client |> AppTester.post_multipart("/api/files", %{"label" => "mine"}, %{"file" => file}) |> said()
      assert {400, %{"error" => "Missing required uploaded file 'file'"}} = client |> AppTester.post_multipart("/api/files", %{"label" => "mine"}, %{}) |> said()
      raw = AppTester.request(client, "POST", "/api/raw", "<x/>", %{"content-type" => "application/xml"})
      assert {TestResponse.status(raw), TestResponse.body(raw)} == {201, "got <x/>"}
    end

    test "answers what went wrong, and its guards answer before it", %{client: client} do
      assert {422, %{"error" => _, "errors" => %{"a" => _}}} = client |> AppTester.get("/api/fails?how=rule") |> said()
      assert client |> AppTester.get("/api/fails?how=told") |> said() == {410, %{"error" => "Too late", "data" => %{"since" => 1}}}
      assert client |> AppTester.get("/api/fails?how=plain") |> said() == {425, %{"error" => "Too early"}}
      assert {500, %{"error" => _}} = client |> AppTester.get("/api/fails?how=exit") |> said()

      first = AppTester.get(client, "/api/one")
      assert TestResponse.header(first, "x-ratelimit-limit") == "5"
      second = AppTester.get(client, "/api/one")
      assert {TestResponse.status(second), TestResponse.header(second, "x-ratelimit-remaining")} == {429, "0"}
      assert String.to_integer(TestResponse.header(second, "retry-after")) in 1..60

      assert client |> AppTester.get("/api/mine") |> said() == {401, %{"error" => "Unauthenticated"}}
      assert client |> AppTester.acting_as(%{"id" => 2}) |> AppTester.get("/api/refund") |> said() == {403, %{"error" => "Forbidden"}}
    end
  end

  describe "a file of the folder public" do
    test "is sent with its type, and nothing beside the folder is", %{dir: dir} do
      types = %{
        "css" => "text/css; charset=utf-8", "js" => "application/javascript; charset=utf-8", "mjs" => "application/javascript; charset=utf-8",
        "json" => "application/json; charset=utf-8", "svg" => "image/svg+xml", "png" => "image/png", "jpg" => "image/jpeg", "jpeg" => "image/jpeg",
        "gif" => "image/gif", "webp" => "image/webp", "ico" => "image/x-icon", "woff2" => "font/woff2", "woff" => "font/woff",
        "txt" => "text/plain; charset=utf-8", "xml" => "application/xml; charset=utf-8", "html" => "text/html; charset=utf-8", "bin" => "application/octet-stream"
      }

      DevApp.write(dir, Map.new(types, fn {ending, _} -> {"public/a b.#{ending}", ending} end))
      DevApp.write(dir, %{"public/.env" => "x", "public/.well-known/ok.txt" => "ok", "secret.txt" => "secret"})
      File.ln_s!(Path.join(dir, "secret.txt"), Path.join(dir, "public/link.txt"))
      client = dir |> Lyn.Project.from_dir() |> App.new(public_dir: Path.join(dir, "public")) |> AppTester.new()

      for {ending, type} <- types do
        response = AppTester.get(client, "/a%20b.#{ending}")
        assert {TestResponse.status(response), TestResponse.body(response), TestResponse.header(response, "content-type")} == {200, ending, type}
      end

      assert client |> AppTester.request("HEAD", "/a%20b.txt") |> TestResponse.body() == ""
      assert client |> AppTester.get("/.well-known/ok.txt") |> TestResponse.body() == "ok"

      for path <- ["/.env", "/link.txt", "/..%2fsecret.txt", "/%2e%2e/secret.txt", "/%252e%252e/secret.txt", "/a%5cb.txt", "/a%00.txt"] do
        response = AppTester.get(client, path)
        assert {path, TestResponse.status(response)} == {path, 403}
      end

      assert TestResponse.status(AppTester.post(client, "/a%20b.txt")) in [404, 405]
    end

    test "Lyn's own script is kept for a year under its version only", %{client: client} do
      version = Lyn.Runtime.BrowserRuntime.version()
      assert client |> AppTester.get("/_lyn/lyn.js?v=#{version}") |> TestResponse.header("cache-control") == "public, max-age=31536000, immutable"
      assert client |> AppTester.get("/_lyn/lyn.js?part=&v=old") |> TestResponse.header("cache-control") == "no-cache"
      assert client |> AppTester.get("/_lyn/lyn.js?part=../secret") |> TestResponse.status() == 404
    end
  end

  describe "a live channel" do
    test "is read by who may, and says when nothing is new", %{client: client} do
      Db.connect("sqlite::memory:")
      Live.channel("news", fn -> true end, watch: false)
      Live.channel("staff", fn _ -> false end, watch: false)
      path = Live.path()

      post = AppTester.post(client, path)
      assert {TestResponse.status(post), TestResponse.header(post, "allow")} == {405, "GET"}
      assert {400, %{"error" => "Specify at least one channel"}} = client |> AppTester.get(path <> "?channels=,") |> said()
      many = Enum.map_join(1..33, ",", &"c#{&1}")
      assert {400, %{"error" => "Too many channels (max 32)"}} = client |> AppTester.get("#{path}?channels=#{many}") |> said()
      assert {403, %{"error" => "Forbidden channel: staff"}} = client |> AppTester.live(["news", "staff"]) |> said()

      # (without a place to go on listening, which every answer would name)
      Live.push(false)
      Live.publish("news", %{"n" => 1})
      first = AppTester.live(client, ["news"])
      assert %{"events" => [%{"payload" => %{"n" => 1}}], "cursor" => cursor} = TestResponse.json(first)
      etag = TestResponse.header(first, "etag")
      again = AppTester.live(client, ["news"], cursor, %{"if-none-match" => etag})
      assert {TestResponse.status(again), TestResponse.header(again, "etag")} == {304, etag}
      Live.publish("news", %{"n" => 2})
      assert %{"events" => [%{"payload" => %{"n" => 2}}]} = client |> AppTester.live(["news"], cursor, %{"if-none-match" => etag}) |> TestResponse.json()
    end
  end

  describe "other sites" do
    defp through(cors, method, origin) do
      req = %Request{method: method, path: "/", headers: if(origin, do: %{"origin" => origin}, else: %{})}
      Lyn.Http.Pipeline.run(req, [cors], fn _ -> Response.new(200, %{"Vary" => "Accept"}, "x") end)
    end

    test "are let in as the app says" do
      open = through(Cors.new(), "GET", "https://a.example")
      assert {Response.header(open, "access-control-allow-origin"), Response.header(open, "vary")} == {"*", "Accept"}
      some = Cors.new(allowed_origins: ["https://a.example"], allow_credentials: true, max_age: 5)
      let_in = through(some, "GET", "https://a.example")
      assert Response.header(let_in, "access-control-allow-origin") == "https://a.example"
      assert Response.header(let_in, "access-control-allow-credentials") == "true"
      assert Response.header(let_in, "vary") == "Accept, Origin"
      asked = through(some, "OPTIONS", "https://a.example")
      assert {asked.status, Response.header(asked, "access-control-max-age")} == {204, "5"}
      assert Response.header(asked, "access-control-allow-methods") =~ "PATCH"
      assert through(some, "GET", "https://b.example") |> Response.header("access-control-allow-origin") == nil
      assert through(some, "GET", nil) |> Response.header("access-control-allow-origin") == nil
      assert_raise ArgumentError, ~r/CORS cannot combine/, fn -> Cors.new(allow_credentials: true) end
      kept = Response.new(200, %{"Vary" => "*"}, "")
      assert Cors.add_vary(kept, "Origin") == kept
      assert Response.new(200, %{"Vary" => "origin"}, "") |> Cors.add_vary("Origin") |> Response.header("vary") == "origin"
    end

    test "what isn't a middleware is named" do
      assert_raise RuntimeError, ~r/does not export call\/2/, fn -> through(String, "GET", nil) end
      assert_raise RuntimeError, ~r/Invalid middleware/, fn -> through("text", "GET", nil) end
    end
  end
end
