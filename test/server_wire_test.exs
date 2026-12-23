defmodule Lyn.ServerWireTest do
  # What goes over the connection, byte for byte: which requests are refused, what a HEAD request gets, and headers
  use ExUnit.Case, async: true

  alias Lyn.Http.{Response, Server}
  alias Lyn.Test.Http

  defp serve(handler, opts \\ []) do
    {:ok, server} = Server.start(handler, [port: 0] ++ opts)
    on_exit(fn -> Server.stop(server) end)
    "http://127.0.0.1:#{server.port}"
  end

  defp post(address, lines, body), do: Http.raw(address, Enum.join(["POST / HTTP/1.1", "Host: localhost" | lines], "\r\n") <> "\r\n\r\n" <> body)

  test "a body has one length, written with digits" do
    address = serve(&Response.text("got:" <> &1.body))

    assert {200, _, "got:abc"} = post(address, ["Content-Length: 3"], "abc")
    assert {200, _, "got:abc"} = post(address, ["Transfer-Encoding: Chunked"], "3\r\nabc\r\n0\r\n\r\n")
    assert {200, _, "got:abcde"} = post(address, ["Transfer-Encoding: chunked"], "3;x=1\r\nabc\r\n2\r\nde\r\n0\r\n\r\n")

    for {lines, body} <- [
          {["Content-Length: +3"], "abc"},
          {["Content-Length: -3"], "abc"},
          {["Content-Length: 3x"], "abc"},
          {["Content-Length: 3, 3"], "abc"},
          {["Content-Length:"], "abc"},
          {["Content-Length: 3", "Content-Length: 4"], "abc"},
          {["Content-Length: 3", "Transfer-Encoding: chunked"], "3\r\nabc\r\n0\r\n\r\n"},
          {["Transfer-Encoding: chunked", "Transfer-Encoding: identity"], "3\r\nabc\r\n0\r\n\r\n"},
          {["Transfer-Encoding: gzip, chunked"], "3\r\nabc\r\n0\r\n\r\n"},
          {["Transfer-Encoding: xchunked"], "3\r\nabc\r\n0\r\n\r\n"},
          {["Transfer-Encoding: chunked"], "+3\r\nabc\r\n0\r\n\r\n"},
          {["Transfer-Encoding: chunked"], "-3\r\nabc\r\n0\r\n\r\n"},
          {["Host: other.example"], ""},
          {["No colon"], ""},
          {["Bad name: x"], ""}
        ] do
      assert {lines, {400, "Bad Request"}} == {lines, address |> post(lines, body) |> then(&{elem(&1, 0), elem(&1, 2)})}
    end

    assert {400, _, _} = Http.raw(address, "GET /\r\n\r\n")
  end

  test "a body that is too large is refused, in one piece or in many" do
    address = serve(&Response.text("got:" <> &1.body), max_body_bytes: 8)
    assert {200, _, "got:12345678"} = post(address, ["Content-Length: 8"], "12345678")
    assert {413, _, _} = post(address, ["Content-Length: 9"], "")
    assert {413, _, _} = post(address, ["Transfer-Encoding: chunked"], "9\r\n")
    assert {413, _, _} = post(address, ["Transfer-Encoding: chunked"], "5\r\nabcde\r\n5\r\nabcde\r\n0\r\n\r\n")
  end

  test "HEAD gets the headers of GET and nothing after them" do
    address =
      serve(fn
        %{path: "/stream"} -> Response.sse(fn emit -> emit.("data: 1\n\n") end)
        %{path: "/none"} -> Response.new(200, %{"Content-Length" => "77"}, "")
        _ -> Response.text("twelve bytes")
      end)

    assert {200, headers, "twelve bytes"} = Http.ask(address, "/")
    assert "Content-Length: 12" in headers
    assert {200, ^headers, ""} = Http.ask(address, "HEAD", "/")
    assert {200, headers, ""} = Http.ask(address, "HEAD", "/none")
    assert Enum.filter(headers, &(&1 =~ ~r/length/i)) == ["Content-Length: 77"]
    assert {200, _, "data: 1\n\n"} = Http.ask(address, "/stream")
    assert {200, _, ""} = Http.ask(address, "HEAD", "/stream")
  end

  test "an answer whose headers can't be written is an error, not a header more" do
    address =
      serve(fn
        %{path: "/cookie"} -> %{Response.text("x") | cookies: ["a=1\r\nX-More: 1"]}
        %{path: "/length"} -> %{Response.text("four") | headers: %{"content-length" => "1", "connection" => "keep-alive"}}
        %{path: "/status/" <> status} -> Response.text("x", String.to_integer(status))
        _ -> %{Response.text("x") | headers: %{"X-A" => "1\r\nX-More: 1"}}
      end)

    for path <- ["/", "/cookie"] do
      assert {500, headers, "Internal Server Error"} = Http.ask(address, path)
      refute "X-More: 1" in headers
    end

    # The length is the server's to say
    assert {200, headers, "four"} = Http.ask(address, "/length")
    assert Enum.sort(headers) == ["Connection: close", "Content-Length: 4"]
    for status <- [201, 206, 303, 307, 418, 503], do: assert({^status, _, "x"} = Http.ask(address, "/status/#{status}"))
  end
end
