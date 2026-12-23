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
    assert {200, _, "got:abc"} = post(address, ["Transfer-Encoding: chunked"], "3\r\nabc\r\n0\r\nX-Sum: 1\r\nX-More: 2\r\n\r\n")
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

  test "a body in pieces is read whole, wherever the network cuts it" do
    address = serve(&Response.text("got:" <> &1.body))
    whole = "POST / HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nabcde\r\n3\r\nfgh\r\n0\r\n\r\n"
    %{port: port} = URI.parse(address)

    # (after "abc", in the length, in the line break behind a piece, and byte by byte)
    for cuts <- [[69], [66], [74], [80], Enum.to_list(1..(byte_size(whole) - 1))] do
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false, nodelay: true])

      for {from, to} <- Enum.zip([0 | cuts], cuts ++ [byte_size(whole)]) do
        :ok = :gen_tcp.send(socket, binary_part(whole, from, to - from))
        Process.sleep(2)
      end

      assert {:ok, answer} = :gen_tcp.recv(socket, 0, 2000)
      assert answer =~ ~r/\AHTTP\/1\.1 200 OK\r\n/
      assert answer |> String.split("\r\n\r\n") |> List.last() =~ "got:abcdefgh" or :gen_tcp.recv(socket, 0, 2000) == {:ok, "got:abcdefgh"}
      :gen_tcp.close(socket)
    end
  end

  test "a visitor who leaves in the middle, or never ends the headers, takes nobody along" do
    address = serve(&Response.text("got:" <> &1.body))
    %{port: port} = URI.parse(address)

    for part <- ["", "GET / HT", "POST / HTTP/1.1\r\nContent-Length: 9\r\n\r\nabc", "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n9\r\nabc", "POST / HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n9"] do
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
      :ok = :gen_tcp.send(socket, part)
      :ok = :gen_tcp.shutdown(socket, :write)
      assert :gen_tcp.recv(socket, 0, 2000) == {:error, :closed}
    end

    assert {400, _, _} = Http.raw(address, "GET / HTTP/1.1\r\nX: " <> String.duplicate("x", 70_000))
    assert {200, _, "got:"} = Http.ask(address, "/")
  end

  test "each status goes out with its name" do
    address = serve(&Response.text("", String.to_integer(String.trim_leading(&1.path, "/"))))

    for {status, name} <- [{204, "No Content"}, {301, "Moved Permanently"}, {304, "Not Modified"}, {308, "Permanent Redirect"}, {405, "Method Not Allowed"}, {415, "Unsupported Media Type"}, {502, "Bad Gateway"}, {206, "OK"}, {418, "Status 418"}] do
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, URI.parse(address).port, [:binary, active: false, packet: :line])
      :ok = :gen_tcp.send(socket, "GET /#{status} HTTP/1.1\r\nHost: x\r\n\r\n")
      assert :gen_tcp.recv(socket, 0, 2000) == {:ok, "HTTP/1.1 #{status} #{name}\r\n"}
      :gen_tcp.close(socket)
    end

    for host <- ["localhost", "0.0.0.0", "no address"] do
      {:ok, server} = Server.start(&Response.text(&1.path), port: 0, host: host)
      assert {200, _, "/x"} = Http.ask("http://127.0.0.1:#{server.port}", "/x")
      Server.stop(server)
    end
  end

  test "a body that is too large is refused, in one piece or in many" do
    address = serve(&Response.text("got:" <> &1.body), max_body_bytes: 8)
    assert {200, _, "got:12345678"} = post(address, ["Content-Length: 8"], "12345678")
    assert {413, _, _} = post(address, ["Content-Length: 9"], "")
    assert {413, _, _} = post(address, ["Transfer-Encoding: chunked"], "9\r\n")
    assert {413, _, _} = post(address, ["Transfer-Encoding: chunked"], "5\r\nabcde\r\n5\r\nabcde\r\n0\r\n\r\n")
  end

  test "a refusal reaches a visitor who is still sending" do
    address = serve(fn _ -> Response.text("ok") end, max_body_bytes: 8)
    much = String.duplicate("x", 6_000_000)

    for {status, lines} <- [{413, ["Content-Length: 6000000"]}, {413, ["Transfer-Encoding: chunked"]}, {400, ["Content-Length: none"]}] do
      {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, URI.parse(address).port, [:binary, active: false], 5000)
      head = Enum.join(["POST / HTTP/1.1", "Host: localhost" | lines], "\r\n") <> "\r\n\r\n"
      :ok = :gen_tcp.send(sock, [head, if(status == 413 and hd(lines) =~ "chunked", do: "5b8d80\r\n", else: "")])
      # (it answers before anything of the body was sent)
      Process.sleep(50)
      assert {status, :ok} == {status, :gen_tcp.send(sock, much)}
      assert {:ok, "HTTP/1.1 " <> answer} = :gen_tcp.recv(sock, 0, 5000)
      assert answer =~ "#{status} "
      assert {status, {:error, :closed}} == {status, to_the_end(sock)}
    end
  end

  defp to_the_end(sock) do
    with {:ok, _} <- :gen_tcp.recv(sock, 0, 5000), do: to_the_end(sock)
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
