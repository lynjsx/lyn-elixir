defmodule Lyn.PlugAdapterTest do
  @moduledoc """
  `Lyn.Integration.Plug` against a stand-in for `Plug.Conn`, as Lyn has no dependencies. It knows what the adapter uses,
  and what it does is what Plug 1.18 does.
  """
  use ExUnit.Case, async: false

  alias Lyn.{Project, State}
  alias Lyn.Http.App

  defmodule Conn do
    defstruct method: "GET", request_path: "/", query_string: "", scheme: :http, remote_ip: {127, 0, 0, 1}, peer: nil, req_headers: [], resp_headers: [{"cache-control", "max-age=0, private, must-revalidate"}],
              unread: "", body_params: nil, status: nil, resp_body: nil, chunks: [], halted: false, piece: 4

    def put_resp_header(c, k, v), do: %{c | resp_headers: List.keystore(c.resp_headers, k, 0, {k, v})}
    def prepend_resp_headers(c, headers), do: %{c | resp_headers: headers ++ c.resp_headers}
    def send_resp(c, status, body), do: %{c | status: status, resp_body: body}
    def send_chunked(c, status), do: %{c | status: status}
    def chunk(c, "bye"), do: {:error, :closed} |> tap(fn _ -> c end)
    def chunk(c, data), do: {:ok, %{c | chunks: c.chunks ++ [data]}}
    def halt(c), do: %{c | halted: true}

    def get_peer_data(c), do: %{address: c.peer || c.remote_ip, port: 4711, ssl_cert: nil}

    # In pieces, as a large body comes
    def read_body(%{unread: body, piece: n} = c, _opts) when byte_size(body) > n do
      {:more, binary_part(body, 0, n), %{c | unread: binary_part(body, n, byte_size(body) - n)}}
    end

    def read_body(c, _opts), do: {:ok, c.unread, %{c | unread: ""}}
  end

  setup do
    State.reset_all()
    dir = Path.join(System.tmp_dir!(), "lyn_plug_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ui"))
    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "PlugTest.Ui"}}))

    File.write!(Path.join(dir, "ui/api.lynx"), """
    def greet(name :: string) do
      "Hello " <> name
    end

    def Hello() do
      <p onClick={fn -> greet("x") end}>x</p>
    end

    @route "/api/cookies"
    def cookies(request :: Request) do
      Lyn.Auth.Session.put("seen", true)
      Response.json(request.cookies) |> Response.add_cookie("a=1; Path=/") |> Response.add_cookie("b=2; Path=/")
    end

    @route "/api/who"
    def who(request :: Request) do
      %{"ip" => request.ip, "https" => Request.secure?(request)}
    end

    @route "/api/stream"
    def stream() do
      Response.sse(fn emit ->
        :ok = emit.("data: 1\\n\\n")
        :ok = emit.("data: 2\\n\\n")
        if emit.("bye") == :ok, do: emit.("data: never\\n\\n")
      end)
    end

    @route "/api/upload", method: :post
    def upload(file :: UploadedFile, title :: string) do
      %{"name" => file.name, "size" => file.size, "type" => file.mime_type, "title" => title}
    end

    @route "/api/away", method: :get
    def away(request :: Request) do
      Response.redirect(request.query["next"])
    end

    @route "/api/form", method: :post
    def form(request :: Request) do
      request.form
    end
    """)

    on_exit(fn ->
      State.reset_all()
      File.rm_rf!(dir)
    end)

    {:ok, app: dir |> Project.from_dir() |> App.new()}
  end

  defp call(app, conn), do: Lyn.Integration.Plug.call(struct(Conn, conn), Lyn.Integration.Plug.init(app: app, conn_module: Conn))
  defp rpc, do: [method: "POST", request_path: "/_lyn/rpc", req_headers: [{"x-lyn-rpc", "1"}, {"content-type", "application/json"}]]
  defp set_cookies(conn), do: for({"set-cookie", v} <- conn.resp_headers, do: v |> String.split("=") |> hd())

  test "reads the body itself, however many pieces it comes in", %{app: app} do
    conn = call(app, rpc() ++ [unread: JSON.encode!(%{"fn" => "PlugTest.Ui.greet", "args" => ["Ada Lovelace"]})])
    assert {conn.status, JSON.decode!(conn.resp_body)["result"], conn.halted} == {200, "Hello Ada Lovelace", true}
  end

  test "goes on with what Plug.Parsers made of the body", %{app: app} do
    conn = call(app, rpc() ++ [body_params: %{"fn" => "PlugTest.Ui.greet", "args" => ["Bo"]}])
    assert JSON.decode!(conn.resp_body)["result"] == "Hello Bo"

    path = Path.join(System.tmp_dir!(), "lyn_plug_upload_#{System.unique_integer([:positive])}")
    File.write!(path, "a,b\n1,2\n")
    on_exit(fn -> File.rm(path) end)
    upload = %{__struct__: Plug.Upload, path: path, filename: "rows.csv", content_type: "text/csv"}

    conn =
      call(app, method: "POST", request_path: "/api/upload", req_headers: [{"content-type", "multipart/form-data; boundary=x"}], body_params: %{"file" => upload, "title" => "Rows"})

    assert JSON.decode!(conn.resp_body) == %{"name" => "rows.csv", "size" => 8, "type" => "text/csv", "title" => "Rows"}

    conn = call(app, method: "POST", request_path: "/api/form", req_headers: [{"content-type", "application/x-www-form-urlencoded"}], body_params: %{"a" => "1"})
    assert JSON.decode!(conn.resp_body) == %{"a" => "1"}
  end

  test "a body over the limit is refused without reading all of it", %{app: app} do
    conn = call(app, rpc() ++ [unread: String.duplicate("x", 1_500_000), piece: 200_000])
    assert conn.status == 413
    assert byte_size(conn.unread) > 0
  end

  test "a redirect's address is written in ASCII", %{app: app} do
    conn = call(app, request_path: "/api/away", query_string: "next=/%C4%AF/other.example")
    assert {conn.status, List.keyfind(conn.resp_headers, "location", 0)} == {302, {"location", "/%C4%AF/other.example"}}
  end

  test "every cookie of an answer is sent, and the app's own stay", %{app: app} do
    conn = call(app, request_path: "/api/cookies", resp_headers: [{"set-cookie", "_host_key=abc"}])
    assert Enum.sort(set_cookies(conn)) == ["_host_key", "a", "b", "lyn_session"]
  end

  test "cookies that come in several headers, as with HTTP/2, all arrive", %{app: app} do
    conn = call(app, request_path: "/api/cookies", req_headers: [{"cookie", "x=1"}, {"cookie", "y=2"}])
    assert JSON.decode!(conn.resp_body) == %{"x" => "1", "y" => "2"}
  end

  describe "who the developer is" do
    defp overview(app, conn) do
      headers = [{"host", "localhost:4000"}, {"x-lyn-studio", "1"}] ++ Keyword.get(conn, :req_headers, [])
      call(App.hot(app), Keyword.merge(conn, request_path: "/_lyn/studio/api/overview", req_headers: headers)).status
    end

    test "the address that connected decides, not what a plug in front made of a header", %{app: app} do
      assert overview(app, []) == 200
      assert overview(app, peer: {0, 0, 0, 0, 0, 0, 0, 1}) == 200
      assert overview(app, peer: {192, 168, 1, 20}, remote_ip: {127, 0, 0, 1}, req_headers: [{"x-forwarded-for", "127.0.0.1"}]) == 403
      # A Unix socket has a web server at its other end
      assert overview(app, peer: {:local, ""}) == 403
      assert overview(app, peer: {:local, ""}, remote_ip: nil) == 403
    end

    test "a header that comes twice counts twice", %{app: app} do
      for {a, b} <- [{"127.0.0.1", "203.0.113.9"}, {"203.0.113.9", "127.0.0.1"}] do
        assert overview(app, req_headers: [{"x-forwarded-for", a}, {"x-forwarded-for", b}]) == 403
      end

      assert overview(app, req_headers: [{"x-forwarded-for", "127.0.0.1"}, {"x-forwarded-for", "::1"}]) == 200
    end

    test "without Plug the connection's remote_ip is asked, and nobody is local without one", %{app: app} do
      conn = %{request_path: "/_lyn/studio/api/overview", req_headers: [{"host", "localhost"}, {"x-lyn-studio", "1"}], status: nil, resp_headers: [], resp_body: nil}
      status = fn conn -> Lyn.Integration.Plug.call(conn, app: App.hot(app), conn_module: NoPlugHere).status end
      assert status.(Map.put(conn, :remote_ip, {127, 0, 0, 1})) == 200
      assert status.(Map.put(conn, :remote_ip, {10, 0, 0, 9})) == 403
      assert status.(conn) == 403
    end
  end

  test "behind a web server at a Unix socket, visitors keep their own address and https", %{app: app} do
    Lyn.Http.Request.trust_proxies(["127.0.0.1"])
    headers = [{"x-forwarded-for", "203.0.113.9"}, {"x-forwarded-proto", "https"}]
    conn = call(app, request_path: "/api/who", peer: {:local, ""}, remote_ip: {:local, ""}, req_headers: headers)
    assert JSON.decode!(conn.resp_body) == %{"ip" => "203.0.113.9", "https" => true}
  end

  test "streams are sent piece by piece, until the visitor is gone", %{app: app} do
    conn = call(app, request_path: "/api/stream")
    assert conn.status == 200
    assert {"content-type", "text/event-stream; charset=utf-8"} in conn.resp_headers
    assert conn.chunks == ["data: 1\n\n", "data: 2\n\n"]
    assert conn.halted
  end
end
