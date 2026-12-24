defmodule Lyn.MailerTest do
  @moduledoc "What the mail services and a mail server get of a message: all of it, and a Bcc only as an address to send to."
  use ExUnit.Case, async: false

  alias Lyn.Config.Env
  alias Lyn.Mail.{Mailer, Message}

  setup do
    Mailer.reset()
    on_exit(&Mailer.reset/0)
  end

  defp full do
    Message.make()
    |> Message.from("app@shop.example", "Shop")
    |> Message.to("ann@x.example", "Ann")
    |> Message.cc("cy@x.example")
    |> Message.cc("di@x.example", "Dí")
    |> Message.bcc("bo@x.example")
    |> Message.reply_to("help@shop.example")
    |> Message.subject("Your order")
    |> Message.text("Hello")
    |> Message.html("<p>Hello</p>")
    |> Message.header("X-Order", "7")
    |> Message.attach_data(<<0, 255, "bytes">>, "a.bin", "application/x-a")
  end

  defp simple, do: Message.make() |> Message.from("app@shop.example") |> Message.to("ann@x.example") |> Message.subject("s") |> Message.text("t")

  # What a service gets for a message
  defp request(use_it, message) do
    me = self()

    sender = fn request ->
      send(me, {:request, request})
      {:ok, %{status: 200, headers: %{}, body: ~s({"id": "m1"})}}
    end

    use_it.(sender)
    assert "m1" == Mailer.send(message)
    assert_received {:request, request}
    request
  end

  test "Resend gets the whole message" do
    request = request(&Mailer.use_resend("key", sender: &1), full())
    body = JSON.decode!(request.body)
    assert %{"cc" => ["cy@x.example", _], "bcc" => ["bo@x.example"], "headers" => %{"X-Order" => "7"}} = body
    assert [%{"filename" => "a.bin", "content_type" => "application/x-a", "content" => content}] = body["attachments"]
    assert Base.decode64!(content) == <<0, 255, "bytes">>
    assert "help@shop.example" in List.wrap(body["reply_to"])
    body = JSON.decode!(request(&Mailer.use_resend("key", sender: &1), simple()).body)
    assert Enum.sort(Map.keys(body)) == ~w(from subject text to)
  end

  test "Postmark gets the whole message" do
    request = request(&Mailer.use_postmark("key", sender: &1), full())
    assert request.headers["X-Postmark-Server-Token"] == "key"
    body = JSON.decode!(request.body)
    assert %{"Bcc" => "bo@x.example", "ReplyTo" => "help@shop.example", "Headers" => [%{"Name" => "X-Order", "Value" => "7"}], "TextBody" => "Hello", "HtmlBody" => "<p>Hello</p>"} = body
    assert "cy@x.example, " <> _ = body["Cc"]
    assert [%{"Name" => "a.bin", "ContentType" => "application/x-a", "Content" => content}] = body["Attachments"]
    assert Base.decode64!(content) == <<0, 255, "bytes">>
    body = JSON.decode!(request(&Mailer.use_postmark("key", sender: &1), simple()).body)
    assert Enum.sort(Map.keys(body)) == ~w(From Subject TextBody To)
  end

  test "Mailgun gets the whole message, as a form with files when there are some" do
    use_it = &Mailer.use_mailgun("key", "mg.shop.example", sender: &1)
    request = request(use_it, %{full() | attachments: []})
    assert request.headers["Content-Type"] == "application/x-www-form-urlencoded"
    form = URI.decode_query(request.body)
    assert %{"bcc" => "bo@x.example", "h:Reply-To" => "help@shop.example", "h:X-Order" => "7", "subject" => "Your order", "text" => "Hello"} = form
    assert "cy@x.example, " <> _ = form["cc"]

    request = request(use_it, full())
    assert "multipart/form-data; boundary=" <> boundary = request.headers["Content-Type"]
    parts = String.split(request.body, "--" <> boundary)
    assert List.last(parts) == "--\r\n"
    assert Enum.any?(parts, &(&1 == "\r\nContent-Disposition: form-data; name=\"bcc\"\r\n\r\nbo@x.example\r\n"))
    assert Enum.any?(parts, &(&1 == "\r\nContent-Disposition: form-data; name=\"attachment\"; filename=\"a.bin\"\r\nContent-Type: application/x-a\r\n\r\n" <> <<0, 255, "bytes">> <> "\r\n"))
    assert Enum.sort(Map.keys(URI.decode_query(request(use_it, simple()).body))) == ~w(from subject text to)
  end

  test "a field of the message given as a header is that field" do
    message =
      simple()
      |> Message.header("Bcc", ~s("Doe, Bo" <bo@x.example>, cy@x.example))
      |> Message.header("cc", "Dé <de@x.example>")
      |> Message.header("TO", "eve@x.example")
      |> Message.header("Reply-To", ~s("A \\"B\\"" <help@x.example>))
      |> Message.header("From", "Shop <new@shop.example>")
      |> Message.header("Subject", "Other")

    assert message.bcc == [%{email: "bo@x.example", name: "Doe, Bo"}, %{email: "cy@x.example", name: nil}]
    assert message.cc == [%{email: "de@x.example", name: "Dé"}]
    assert Enum.map(message.to, & &1.email) == ["ann@x.example", "eve@x.example"]
    assert {message.reply_to, message.from.email, message.subject, message.headers} == {%{email: "help@x.example", name: ~s(A "B")}, "new@shop.example", "Other", %{}}
    %{raw: raw} = Message.to_mime(message)
    refute raw =~ ~r/bcc|bo@x|cy@x/i
    # No address, and a line break
    assert_raise ArgumentError, fn -> Message.header(simple(), "Bcc", "nobody") end
    assert_raise ArgumentError, fn -> Message.header(simple(), "Bcc", "a@x.example\r\nX: 1") end
  end

  test "a long attachment comes in lines, whole" do
    for size <- [0, 1, 56, 57, 58, 114, 5000] do
      bytes = :crypto.strong_rand_bytes(size)
      %{raw: raw} = simple() |> Message.attach_data(bytes, "a", "application/x-a") |> Message.to_mime()
      [_, part] = String.split(raw, "application/x-a", parts: 2)
      [_, content] = String.split(part, "\r\n\r\n", parts: 2)
      lines = content |> String.split("\r\n--") |> hd() |> String.split("\r\n", trim: true)
      assert Enum.all?(lines, &(byte_size(&1) <= 76))
      assert lines |> Enum.join() |> Base.decode64!() == bytes
    end
  end

  # A mail server for one message: what it was told, line by line
  defp smtp(answers \\ %{}) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5000)
        :gen_tcp.send(socket, "220 hello\r\n")
        talk(socket, answers, [])
      end)

    {port, server}
  end

  defp talk(socket, answers, said) do
    case :gen_tcp.recv(socket, 0, 5000) do
      {:ok, line} ->
        word = line |> String.trim() |> String.split([" ", ":"]) |> hd()

        case answers[word] || word do
          "EHLO" -> :gen_tcp.send(socket, "250-me\r\n250 AUTH PLAIN\r\n")
          "AUTH" -> :gen_tcp.send(socket, "235 ok\r\n")
          "DATA" -> :gen_tcp.send(socket, "354 go\r\n")
          "." -> :gen_tcp.send(socket, "250 kept\r\n")
          known when known in ["MAIL", "RCPT"] -> :gen_tcp.send(socket, "250 ok\r\n")
          <<_, _::binary>> = answer when is_map_key(answers, word) -> :gen_tcp.send(socket, answer)
          _ -> :ok
        end

        if word == "." and is_map_key(answers, "QUIT"), do: :gen_tcp.close(socket)
        talk(socket, answers, [String.trim_trailing(line) | said])

      {:error, _} ->
        Enum.reverse(said)
    end
  end

  test "a mail server gets a line for each address, and no word of the Bcc in the message" do
    {port, server} = smtp()
    Mailer.use_smtp(host: "127.0.0.1", port: port, encryption: :none, username: "u", password: "p")
    assert "<" <> _ = Mailer.send(full() |> Message.header("Bcc", "ann@x.example, eve@x.example"))
    said = Task.await(server)
    assert Enum.filter(said, &String.starts_with?(&1, "RCPT")) == for(name <- ~w(ann cy di bo eve), do: "RCPT TO:<#{name}@x.example>")
    {_, message} = Enum.split_while(said, &(&1 != "DATA"))
    refute Enum.any?(message, &(&1 =~ ~r/\Abcc:|bo@x|eve@x/i))
    assert "X-Order: 7" in message
  end

  test "a server that hangs up once it has the message has it: it isn't sent again" do
    {port, server} = smtp(%{"." => "250 kept\r\n", "QUIT" => "421 bye\r\n"})
    Mailer.use_smtp(host: "127.0.0.1", port: port, encryption: :none)
    assert "<" <> _ = Mailer.send(simple())
    assert List.last(Task.await(server)) in ["QUIT", "."]
  end

  test "a server that refuses gives an error that says why" do
    {port, server} = smtp(%{"RCPT" => "550 no such person\r\n"})
    Mailer.use_smtp(host: "127.0.0.1", port: port, encryption: :none)
    assert_raise RuntimeError, ~r/no such person/, fn -> Mailer.send(simple()) end
    Task.await(server)
  end

  test "without a transport it goes nowhere here, and production says so; a message without an address is refused first" do
    assert is_binary(ExUnit.CaptureLog.with_log(fn -> Mailer.send(simple()) end) |> elem(0))
    before = Env.raw("LYN_ENV")
    Env.set("LYN_ENV", "production")
    on_exit(fn -> Env.set("LYN_ENV", before || "") end)
    assert_raise RuntimeError, "No mail transport configured in production", fn -> Mailer.send(simple()) end
    assert_raise ArgumentError, ~r/recipient/, fn -> Mailer.send(%{simple() | to: []}) end
    assert_raise ArgumentError, ~r/From/, fn -> Mailer.send(%{simple() | from: nil}) end
  end
end
