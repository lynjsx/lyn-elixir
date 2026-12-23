defmodule Lyn.Test.Http do
  @moduledoc "Requests over a real connection to a server of these tests, byte for byte as given."

  @doc "`{status, header lines, body}`, or `:closed` when the server said nothing."
  def ask(address, method \\ "GET", path, headers \\ [], body \\ "") do
    length = if body == "" and method in ["GET", "HEAD"], do: [], else: ["Content-Length: #{byte_size(body)}"]
    host = if Enum.any?(headers, &(&1 =~ ~r/\Ahost:/i)), do: [], else: ["Host: localhost"]
    raw(address, Enum.join(["#{method} #{path} HTTP/1.1"] ++ host ++ headers ++ length, "\r\n") <> "\r\n\r\n" <> body)
  end

  def raw(address, bytes) do
    %URI{port: port} = URI.parse(address)
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 5000)
    :ok = :gen_tcp.send(sock, bytes)
    answer = read(sock, "")
    :gen_tcp.close(sock)

    case String.split(answer, "\r\n\r\n", parts: 2) do
      [head, body] ->
        ["HTTP/1.1 " <> status | headers] = String.split(head, "\r\n")
        {status |> String.slice(0, 3) |> String.to_integer(), headers, body}

      _ ->
        :closed
    end
  end

  defp read(sock, got) do
    case :gen_tcp.recv(sock, 0, 30_000) do
      {:ok, more} -> read(sock, got <> more)
      _ -> got
    end
  end
end
