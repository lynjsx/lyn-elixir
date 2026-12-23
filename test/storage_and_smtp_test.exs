defmodule Lyn.StorageAndSmtpTest do
  @moduledoc "Files on this computer and in a bucket, and the conversation with a mail server."
  use ExUnit.Case, async: false

  alias Lyn.Config.Env
  alias Lyn.Mail.{Message, SmtpTransport}
  alias Lyn.Storage
  alias Lyn.Storage.{LocalDisk, S3Disk}
  alias Lyn.Test.DevApp

  setup do
    DevApp.reset()
    on_exit(&DevApp.reset/0)
  end

  describe "a folder of this computer" do
    setup do
      dir = Path.join(System.tmp_dir!(), "lyn_disk_#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(dir) end)
      {:ok, dir: dir, disk: LocalDisk.new(Path.join(dir, "files"), base_url: "/f/", signing_key: String.duplicate("k3y-", 10))}
    end

    test "files are written, read, listed and removed by the names the app gives them", %{disk: disk, dir: dir} do
      Storage.configure(%{docs: disk}, :docs)
      assert Storage.put("a/ü b.txt", "one")
      assert Storage.put("./a//c.txt", "three")
      assert Storage.get("a/ü b.txt") == "one"
      assert Storage.get("a/c.txt", :docs) == "three"
      assert Storage.size("a/c.txt") == 5
      assert Storage.size("a") == nil
      assert Storage.list() == ["a/c.txt", "a/ü b.txt"]
      assert Storage.list("nothing/here") == []
      assert Storage.url("a/ü b.txt") == "/f/a/%C3%BC%20b.txt"
      assert Storage.exists?("a/c.txt")
      assert Storage.delete("a/c.txt")
      refute Storage.delete("a/c.txt")
      refute Storage.exists?("a/c.txt")
      assert Storage.get("a/c.txt") == nil
      # (nothing of a write that is over stays)
      assert File.ls!(Path.join(dir, "files/a")) == ["ü b.txt"]
    end

    test "a name can't lead out of the folder, also not over a link", %{disk: disk, dir: dir} do
      File.write!(Path.join(dir, "secret"), "x")
      File.ln_s!(dir, Path.join(dir, "files/out"))
      File.ln_s!("secret", Path.join(dir, "files/dead"))

      for name <- ["../secret", "a/../../secret", "a\\b", "a\0b", "", ".", "out/secret", "out/new"] do
        assert_raise ArgumentError, fn -> LocalDisk.get(disk, name) end
        assert_raise ArgumentError, fn -> LocalDisk.put(disk, name, "x") end
      end

      refute File.exists?(Path.join(dir, "new"))
      assert LocalDisk.list(disk) == []
    end

    test "a write that fails leaves nothing behind", %{disk: disk, dir: dir} do
      File.mkdir_p!(Path.join(dir, "files/taken/inside"))
      assert_raise File.RenameError, fn -> LocalDisk.put(disk, "taken", "x") end
      assert File.ls!(Path.join(dir, "files")) == ["taken"]
    end

    test "an address for a time is good for its file, its method and its time", %{disk: disk} do
      now = 1_700_000_000
      url = LocalDisk.temporary_url(disk, "a b.txt", 60, "put", now)
      assert "/f/a%20b.txt?" <> query = url
      %{"expires" => expires, "method" => "PUT", "signature" => signature} = URI.decode_query(query)
      expires = String.to_integer(expires)
      assert expires == now + 60
      assert LocalDisk.verify_temporary_url(disk, "a b.txt", expires, signature, "PUT", now)
      refute LocalDisk.verify_temporary_url(disk, "a b.txt", expires, signature, "GET", now)
      refute LocalDisk.verify_temporary_url(disk, "b.txt", expires, signature, "PUT", now)
      refute LocalDisk.verify_temporary_url(disk, "../b.txt", expires, signature, "PUT", now)
      refute LocalDisk.verify_temporary_url(disk, "a b.txt", expires + 1, signature, "PUT", now)
      refute LocalDisk.verify_temporary_url(disk, "a b.txt", expires, signature, "PUT", now + 61)
    end

    test "without a disk of its own an app has the folder storage, and a test one that goes to a temporary place" do
      dir = DevApp.folder(%{"lyn.json" => ~s({"sources": {"ui": "Disk.Ui"}}), "ui/pages/index.lynx" => "def Index(), do: <p>x</p>\n"})
      Lyn.Project.from_dir(dir)
      fake = Storage.fake()
      on_exit(fn -> File.rm_rf!(fake.root) end)
      assert Storage.put("x", "1")
      assert File.regular?(Path.join(fake.root, "x"))
      Env.set("APP_KEY", String.duplicate("k3y-", 10))
      assert Storage.temporary_url("x") =~ "signature="
    end
  end

  describe "a bucket" do
    # A bucket that answers as told, and tells the test what it was asked
    defp bucket(answers, opts \\ []) do
      me = self()

      sender = fn req ->
        send(me, {:asked, req})
        Process.put(:answers, tl(Process.get(:answers)) |> Kernel.++([hd(Process.get(:answers))]))

        case List.last(Process.get(:answers)) do
          {:error, _} = error -> error
          {status, headers, body} -> {:ok, %{status: status, headers: headers, body: body}}
        end
      end

      Process.put(:answers, answers)
      S3Disk.new(Keyword.merge([bucket: "docs", access_key: "AK", secret_key: "SK", endpoint: "https://s3.example.com", http_sender: sender], opts))
    end

    test "an address for a time has the signature of the example in Amazon's documentation" do
      disk =
        S3Disk.new(
          bucket: "examplebucket",
          access_key: "AKIAIOSFODNN7EXAMPLE",
          secret_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
          endpoint: "https://s3.amazonaws.com",
          path_style: false
        )

      url = S3Disk.temporary_url(disk, "test.txt", 86_400, "GET", 1_369_353_600)
      assert String.starts_with?(url, "https://examplebucket.s3.amazonaws.com/test.txt?X-Amz-Algorithm=AWS4-HMAC-SHA256")
      assert url =~ "X-Amz-Credential=AKIAIOSFODNN7EXAMPLE%2F20130524%2Fus-east-1%2Fs3%2Faws4_request"
      assert String.ends_with?(url, "X-Amz-Signature=aeeed9bbccd4d02ee5c0109b86d86835f995330da4c265957d157751f604d404")
    end

    test "every request is signed, and the answer is what the disk gives" do
      disk = bucket([{200, %{}, ""}])
      Storage.register("s3", disk, true)
      assert Storage.put("a/ü b.txt", "text", %{"Content-Type" => "text/plain"})
      assert_received {:asked, %{method: :put, url: "https://s3.example.com/docs/a/%C3%BC%20b.txt", body: "text"} = req}
      headers = Map.new(req.headers)
      assert headers["content-type"] == "text/plain"
      assert headers["x-amz-content-sha256"] == Base.encode16(:crypto.hash(:sha256, "text"), case: :lower)
      assert headers["authorization"] =~ ~r/^AWS4-HMAC-SHA256 Credential=AK\/\d{8}\/us-east-1\/s3\/aws4_request, SignedHeaders=content-type;host;x-amz-content-sha256;x-amz-date, Signature=[0-9a-f]{64}$/

      refute S3Disk.put(bucket([{403, %{}, ""}]), "a", "x")
      assert S3Disk.get(bucket([{200, %{}, "text"}]), "a") == "text"
      assert S3Disk.get(bucket([{404, %{}, ""}]), "a") == nil
      assert_raise RuntimeError, "S3 GET failed with HTTP 500", fn -> S3Disk.get(bucket([{500, %{}, ""}]), "a") end
      assert_raise RuntimeError, "S3 GET error: :timeout", fn -> S3Disk.get(bucket([{:error, :timeout}]), "a") end
      assert_raise RuntimeError, "S3 PUT error: :timeout", fn -> S3Disk.put(bucket([{:error, :timeout}]), "a", "x") end
      assert_raise ArgumentError, fn -> S3Disk.get(disk, "../a") end

      assert S3Disk.exists?(bucket([{200, %{}, ""}]), "a")
      refute S3Disk.exists?(bucket([{404, %{}, ""}]), "a")
      refute S3Disk.exists?(bucket([{:error, :timeout}]), "a")
      assert S3Disk.size(bucket([{200, %{"content-length" => "12"}, ""}]), "a") == 12
      assert S3Disk.size(bucket([{200, %{}, ""}]), "a") == nil
      assert S3Disk.size(bucket([{404, %{}, ""}]), "a") == nil
      assert S3Disk.delete(bucket([{204, %{}, ""}]), "a")
      assert S3Disk.delete(bucket([{404, %{}, ""}]), "a")
      refute S3Disk.delete(bucket([{403, %{}, ""}]), "a")
      refute S3Disk.delete(bucket([{:error, :timeout}]), "a")
    end

    test "a long list is read page by page, and a server that repeats itself ends it" do
      page = fn keys, more ->
        {200, %{}, "<R>#{Enum.map(keys, &"<Contents><Key>#{&1}</Key></Contents>")}<IsTruncated>#{more != nil}</IsTruncated>#{if more, do: "<NextContinuationToken>#{more}</NextContinuationToken>"}</R>"}
      end

      disk = bucket([page.(["b/2", "b/&amp;lt;&quot;&apos;&gt;"], "t&amp;1"), page.(["b/1"], nil)])
      assert S3Disk.list(disk, "b/") == ["b/&lt;\"'>", "b/1", "b/2"]
      assert_received {:asked, %{url: "https://s3.example.com/docs?list-type=2&prefix=b"}}
      assert_received {:asked, %{url: "https://s3.example.com/docs?continuation-token=t%261&list-type=2&prefix=b"}}

      assert S3Disk.list(bucket([page.(["a"], "same")])) == ["a", "a"]
      assert_raise RuntimeError, "S3 ListObjectsV2 failed with HTTP 403", fn -> S3Disk.list(bucket([{403, %{}, ""}])) end
      assert_raise RuntimeError, "S3 ListObjectsV2 error: :closed", fn -> S3Disk.list(bucket([{:error, :closed}])) end
    end

    test "the address of a file is the bucket's, or the one of what stands before it" do
      assert S3Disk.url(bucket([]), "a b") == "https://s3.example.com/docs/a%20b"
      assert S3Disk.url(bucket([], path_style: false), "a b") == "https://docs.s3.example.com/a%20b"
      assert S3Disk.url(bucket([], endpoint: "http://localhost:9000"), "a") == "http://localhost:9000/docs/a"
      assert S3Disk.url(bucket([], public_url: "https://cdn.example.com/"), "a/b c") == "https://cdn.example.com/a/b%20c"
      assert S3Disk.new(bucket: "b", access_key: "a", secret_key: "s", region: "eu-central-1").endpoint == "https://s3.eu-central-1.amazonaws.com"
    end
  end

  describe "a mail server" do
    # Answers line by line as told, and gives what it heard
    defp mail_server(replies) do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)

      task =
        Task.async(fn ->
          {:ok, socket} = :gen_tcp.accept(listener, 5000)
          heard = talk(socket, replies, [])
          :gen_tcp.close(socket)
          :gen_tcp.close(listener)
          heard
        end)

      {port, task}
    end

    defp talk(_socket, [], heard), do: Enum.reverse(heard)

    defp talk(socket, [reply | more], heard) do
      # (the other side may have gone already)
      _ = :gen_tcp.send(socket, reply)
      if more == [], do: Enum.reverse(heard), else: talk(socket, more, [hear(socket, List.last(heard) && hd(heard) == "DATA\r\n") | heard])
    end

    defp hear(socket, message?) do
      case :gen_tcp.recv(socket, 0, 5000) do
        {:ok, ".\r\n"} when message? -> ".\r\n"
        {:ok, line} -> if message?, do: line <> hear(socket, true), else: line
        {:error, _} -> ""
      end
    end

    defp message do
      Message.make()
      |> Message.from("me@example.com")
      |> Message.to("ada@example.com")
      |> Message.bcc("bob@example.com")
      |> Message.subject("Hi")
      |> Message.text("Hello")
    end

    defp smtp(port, opts), do: SmtpTransport.new([host: "127.0.0.1", port: port, timeout: 5.0] ++ opts)

    test "a message is handed over with everybody it goes to" do
      ok = "250 ok\r\n"
      {port, task} = mail_server(["220 hi\r\n", "250-me\r\n250-SIZE 100\r\n250 AUTH PLAIN\r\n", "235 in\r\n", ok, ok, "251 forwarded\r\n", "354 go\r\n", ok])
      id = SmtpTransport.send(smtp(port, encryption: :none, username: "me", password: "pw"), message())
      assert ["EHLO lyn.local\r\n", auth, "MAIL FROM:<me@example.com>\r\n", "RCPT TO:<ada@example.com>\r\n", "RCPT TO:<bob@example.com>\r\n", "DATA\r\n", text] = Task.await(task)
      assert auth == "AUTH PLAIN #{Base.encode64("\0me\0pw")}\r\n"
      assert text =~ "Subject: Hi\r\n" and text =~ id
      refute text =~ "bob@example.com"
      assert String.ends_with?(text, "\r\n.\r\n")
    end

    test "a server without PLAIN gets name and password one after the other" do
      ok = "250 ok\r\n"
      {port, task} = mail_server(["220 hi\r\n", "250-me\r\n250 AUTH LOGIN\r\n", "334 VXNlcm5hbWU6\r\n", "334 UGFzc3dvcmQ6\r\n", "235 in\r\n", ok, ok, ok, "354 go\r\n", ok])
      assert is_binary(SmtpTransport.send(smtp(port, encryption: :none, username: "me", password: "pw"), message()))
      assert [_, "AUTH LOGIN\r\n", name, password | _] = Task.await(task)
      assert {name, password} == {Base.encode64("me") <> "\r\n", Base.encode64("pw") <> "\r\n"}
    end

    test "nothing is sent to a server that can't encrypt, that refuses, or that talks nonsense" do
      {port, task} = mail_server(["220 hi\r\n", "250-me\r\n250 AUTH PLAIN\r\n", ""])
      assert_raise RuntimeError, ~r/does not advertise STARTTLS/, fn -> SmtpTransport.send(smtp(port, username: "me", password: "pw"), message()) end
      assert Task.await(task) == ["EHLO lyn.local\r\n", ""]

      {port, task} = mail_server(["220 hi\r\n", "250-me\r\n250 STARTTLS\r\n", "220 go\r\n", "no TLS here\r\n"])
      assert_raise RuntimeError, ~r/STARTTLS handshake failed/, fn -> SmtpTransport.send(smtp(port, username: "me", password: "pw"), message()) end
      refute Enum.join(Task.await(task)) =~ "AUTH"

      {port, _} = mail_server(["220 hi\r\n", "250 me\r\n", "550 not you\r\n"])
      assert_raise RuntimeError, "SMTP unexpected reply (550): 550 not you", fn -> SmtpTransport.send(smtp(port, encryption: :none), message()) end

      {port, _} = mail_server(["hello\r\n"])
      assert_raise RuntimeError, ~r/malformed reply/, fn -> SmtpTransport.send(smtp(port, encryption: :none), message()) end

      {port, _} = mail_server([""])
      assert_raise RuntimeError, ~r/SMTP read error: :closed/, fn -> SmtpTransport.send(smtp(port, encryption: :none), message()) end

      {:ok, closed} = :gen_tcp.listen(0, [])
      {:ok, port} = :inet.port(closed)
      :gen_tcp.close(closed)
      assert_raise RuntimeError, ~r/SMTP connect failed/, fn -> SmtpTransport.send(smtp(port, encryption: :none), message()) end
      assert_raise RuntimeError, ~r/SMTPS connect failed/, fn -> SmtpTransport.send(smtp(port, encryption: :ssl), message()) end
      assert_raise ArgumentError, ~r/must be :tls, :ssl, or :none/, fn -> SmtpTransport.new(encryption: :maybe) end
    end
  end
end
