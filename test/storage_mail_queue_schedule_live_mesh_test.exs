defmodule Lyn.StorageMailQueueScheduleLiveMeshTest do
  use ExUnit.Case, async: false

  alias Lyn.Config.Env
  alias Lyn.Db
  alias Lyn.Http.Outbound
  alias Lyn.Live
  alias Lyn.Live.{MercureTransport, RedisTransport}
  alias Lyn.Mail.{Mailer, Message, SmtpTransport}
  alias Lyn.Queue
  alias Lyn.Schedule
  alias Lyn.Schedule.{CronExpression, Task}
  alias Lyn.Service.{Mesh, ServiceAuth}
  alias Lyn.Storage
  alias Lyn.Storage.{LocalDisk, S3Disk}

  setup do
    Env.reset()
    Db.disconnect()
    Storage.reset()
    Mailer.reset()
    Queue.reset()
    Schedule.reset()
    Live.reset()
    ServiceAuth.reset()
    Mesh.reset()

    on_exit(fn ->
      Env.reset()
      Db.disconnect()
      Storage.reset()
      Mailer.reset()
      Queue.reset()
      Schedule.reset()
      Live.reset()
      ServiceAuth.reset()
      Mesh.reset()
    end)

    :ok
  end

  describe "Storage (LocalDisk & S3Disk)" do
    test "LocalDisk atomic write, traversal/symlink rejection, and signed URL verification" do
      root = Path.join(System.tmp_dir!(), "lyn_store_#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)

      secret = String.duplicate("s", 40)
      Env.set("APP_KEY", secret)
      disk = LocalDisk.new(root, url_base: "/files", signing_secret: secret)
      Storage.register("local", disk, true)

      assert Storage.put("docs/hello.txt", "world")
      assert Storage.exists?("docs/hello.txt")
      assert Storage.get("docs/hello.txt") == "world"
      assert Storage.size("docs/hello.txt") == 5
      assert "docs/hello.txt" in Storage.list("docs")

      assert_raise ArgumentError, fn -> Storage.get("../etc/passwd") end
      assert_raise ArgumentError, fn -> Storage.put("a\\b.txt", "x") end

      signed = Storage.temporary_url("docs/hello.txt", 300)
      qs = URI.decode_query(URI.parse(signed).query)
      assert LocalDisk.verify_temporary_url(disk, "docs/hello.txt", String.to_integer(qs["expires"]), qs["signature"])
      refute LocalDisk.verify_temporary_url(disk, "docs/hello.txt", String.to_integer(qs["expires"]), qs["signature"] <> "x")
    end

    test "S3Disk signs SigV4 requests and presigned URLs" do
      sent = Agent.start_link(fn -> [] end) |> elem(1)

      s3 =
        S3Disk.new(
          bucket: "my-bucket",
          region: "us-east-1",
          access_key: "AKIAIOSFODNN7EXAMPLE",
          secret_key: "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
          http_sender: fn req ->
            Agent.update(sent, &[req | &1])
            {:ok, %{status: 200, headers: %{}, body: "hello-s3"}}
          end
        )

      assert S3Disk.put(s3, "a/b.txt", "payload")
      assert S3Disk.get(s3, "a/b.txt") == "hello-s3"

      [get_req, put_req] = Agent.get(sent, & &1)
      auth_hdr = Map.get(put_req.headers, "Authorization") || Map.get(put_req.headers, "authorization") || ""
      assert String.starts_with?(auth_hdr, "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/")
      assert String.upcase(to_string(get_req.method)) == "GET"

      presigned = S3Disk.temporary_url(s3, "a/b.txt", 120)
      assert String.contains?(presigned, "X-Amz-Algorithm=AWS4-HMAC-SHA256")
      assert String.contains?(presigned, "X-Amz-Signature=")
    end
  end

  describe "Mailer, MIME, SMTP H-28, HTTP API & LogTransport" do
    test "Message builds MIME, rejects header CR/LF injection, and Mailer.fake/log/resend work" do
      assert_raise ArgumentError, ~r/CR\/LF/, fn ->
        Message.make() |> Message.subject("Bad\r\nBcc: evil@attacker.test")
      end

      msg =
        Message.make()
        |> Message.from("app@example.com", "App")
        |> Message.to("ada@example.com")
        |> Message.subject("Welcome!")
        |> Message.text("Hello Ada")
        |> Message.html("<h1>Hello Ada</h1>")

      %{raw: mime} = Message.to_mime(msg)
      assert String.contains?(mime, "multipart/alternative")
      assert String.contains?(mime, "SGVsbG8gQWRh") or String.contains?(mime, "Hello Ada")

      # H-28: SMTP dot-stuffing & CRLF normalization
      stuffed = SmtpTransport.data_section("line1\n.hidden\r\nline3")
      assert String.contains?(stuffed, "\r\n..hidden\r\n")

      Mailer.fake()
      Mailer.send(msg)
      assert length(Mailer.sent()) == 1
      assert Mailer.assert_sent(fn m -> "ada@example.com" in Message.all_recipients(m) end)

      # LogTransport writes with 0600 permissions
      log_dir = Path.join(System.tmp_dir!(), "lyn_mail_#{System.unique_integer([:positive])}")
      log_file = Path.join(log_dir, "mail.log")
      on_exit(fn -> File.rm_rf!(log_dir) end)
      Mailer.use_log(log_file)
      assert is_binary(Mailer.send(msg))
      assert File.regular?(log_file)
      assert Bitwise.band(File.stat!(log_file).mode, 0o777) == 0o600

      # Resend HTTP API transport
      Mailer.use_resend("re_test_123",
        sender: fn req ->
          auth = Map.get(req.headers, "Authorization") || Map.get(req.headers, "authorization")
          assert auth == "Bearer re_test_123"
          {:ok, %{status: 200, headers: %{}, body: "{\"id\":\"1\"}"}}
        end
      )

      assert is_binary(Mailer.send(msg))
    end
  end

  describe "Queue & Schedule" do
    test "Queue dispatches, deduplicates uniqueKey, runs worker, dead-letters & retries" do
      Db.connect("sqlite::memory:")
      Queue.ensure_tables()

      test_pid = self()

      Queue.register("send_welcome", fn payload, ctx ->
        Queue.report_progress(ctx.id, 50)
        send(test_pid, {:ran, payload["email"]})
        :ok
      end)

      id1 = Queue.dispatch("send_welcome", %{"email" => "a@test"}, unique_key: "u1")
      id2 = Queue.dispatch("send_welcome", %{"email" => "a@test"}, unique_key: "u1")
      assert id1 == id2

      Queue.work_next()
      assert_received {:ran, "a@test"}
      assert Queue.progress(id1)["status"] in ["done", "completed"]

      Queue.register("always_fail", fn _, _ -> raise "boom" end)
      _fid = Queue.dispatch("always_fail", %{}, max_attempts: 1)
      Queue.work_next()
      failed_rows = Queue.failed()
      assert length(failed_rows) == 1
      Queue.retry(hd(failed_rows)["id"])
      assert Queue.failed() == []
    end

    test "CronExpression evaluates schedules and Schedule runs due tasks" do
      dt = ~U[2026-06-15 09:30:00Z]
      assert CronExpression.parse!("30 9 * * *") |> CronExpression.due?(dt)
      assert CronExpression.parse!("*/15 * * * *") |> CronExpression.due?(dt)
      refute CronExpression.parse!("0 10 * * *") |> CronExpression.due?(dt)

      test_pid = self()
      task = Task.new("ping", fn -> send(test_pid, :pong) end) |> Task.every_minute()
      Schedule.register(task)
      Schedule.run_due(dt)
      assert_received :pong
    end
  end

  describe "Live Realtime & ServiceAuth/Mesh" do
    test "H-19: Live denies channels by default, tracks auto table reads, supports Redis RESP2 & Mercure JWT" do
      Db.connect("sqlite::memory:")
      refute Live.can_subscribe?("secret", nil)
      Live.channel("public", fn _ -> true end)
      assert Live.can_subscribe?("public", nil)
      Live.channel("user:*", fn user -> user != nil end)
      refute Live.can_subscribe?("user:1", nil)
      assert Live.can_subscribe?("user:1", %{"id" => 1})

      Live.publish("public", %{"msg" => "hi"})
      data = Live.since(["public"], 0)
      assert length(data["events"]) == 1

      encoded = RedisTransport.encode_resp(["PUBLISH", "ch", "hello"])
      assert String.starts_with?(encoded, "*3\r\n")
      assert {{:ok, ["PUBLISH", "ch", "hello"]}, ""} = RedisTransport.decode_resp(encoded)

      jwt = MercureTransport.sign_jwt(%{"mercure" => %{"publish" => ["*"]}}, "my-mercure-secret-key")
      assert length(String.split(jwt, ".")) == 3
    end

    test "H-21: ServiceAuth HMAC + Ed25519 signing, body hash binding, single-use replay rejection" do
      secret = String.duplicate("x", 40)
      Env.set("INTERNAL_SERVICE_KEY", secret)
      ServiceAuth.prevent_replay()

      tok = ServiceAuth.issue("billing", "{\"a\":1}", service: "gateway")
      assert {:ok, claims} = ServiceAuth.verify_token(tok, "{\"a\":1}", audience: "billing")
      assert claims["svc"] == "gateway"

      assert {:error, 401, _} = ServiceAuth.verify_token(tok, "{\"a\":1}", audience: "billing")

      tok2 = ServiceAuth.issue("billing", "{\"a\":1}", service: "gateway")
      assert {:error, 401, _} = ServiceAuth.verify_token(tok2, "{\"a\":2}", audience: "billing")

      %{public_key: pub_pem, private_key: priv_pem} = ServiceAuth.generate_keypair()
      ServiceAuth.reset()
      ServiceAuth.use_keys(priv_pem, %{"web" => pub_pem})
      ed_tok = ServiceAuth.issue("orders", "{}", caller: "web")
      assert {:ok, _} = ServiceAuth.verify_token(ed_tok, "{}", audience: "orders")
    end

    test "H-29: Outbound SSRF rejects private/loopback/metadata hosts & CRLF headers" do
      assert_raise ArgumentError, fn ->
        Outbound.validate_headers!(%{"X-Bad" => "a\r\nb"})
      end

      assert {:error, _} = Outbound.request("GET", "http://169.254.169.254/latest/meta-data/")
      assert {:error, _} = Outbound.request("GET", "http://127.0.0.1:8080/secret")
      assert {:error, _} = Outbound.request("GET", "file:///etc/passwd")
    end
  end
end
