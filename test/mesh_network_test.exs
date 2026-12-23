defmodule Lyn.MeshNetworkTest do
  @moduledoc "Services on this machine and in a private network, over real sockets, and what stays refused."
  use ExUnit.Case, async: false

  alias Lyn.{Project, State}
  alias Lyn.Config.Env
  alias Lyn.Http.{App, Outbound, Response, Server}
  alias Lyn.Service.{Mesh, ServiceAuth}
  alias Lyn.Testing.{AppTester, TestResponse}

  setup do
    State.reset_all()
    on_exit(fn -> State.reset_all() end)
  end

  defp serve(fun) do
    {:ok, server} = Server.start(fun, port: 0)
    on_exit(fn -> Server.stop(server) end)
    server.port
  end

  test "a call goes to a service at the address that split:plan prints" do
    dir = Path.join(System.tmp_dir!(), "lyn_mesh_#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "ui"))
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "lyn.json"), ~s({"sources": {"ui": "MeshTest.Ui"}}))
    File.write!(Path.join(dir, "ui/pay.lynx"), "@service \"billing\"\ndef charge(id :: integer) do\n  %{\"here\" => id}\nend\n\ndef Pay() do\n  <b onClick={fn -> charge(1) end}>x</b>\nend\n")
    Env.set("INTERNAL_SERVICE_KEY", String.duplicate("k", 40))

    port =
      serve(fn req ->
        {:ok, claims} = ServiceAuth.verify_request(req, audience: "billing")
        Response.json(%{"ok" => true, "result" => %{"service" => claims["aud"], "args" => JSON.decode!(req.body)["args"]}})
      end)

    for host <- ["127.0.0.1", "localhost"] do
      Mesh.configure(nil, %{"billing" => ["http://#{host}:#{port}"]})
      client = dir |> Project.from_dir() |> App.new() |> AppTester.new()
      response = AppTester.rpc(client, "MeshTest.Ui.charge", [7])
      assert TestResponse.json(response) == %{"ok" => true, "result" => %{"service" => "billing", "args" => [7]}}
    end
  end

  test "only the address that was configured is let through" do
    port = serve(fn _ -> Response.text("inside") end)
    mine = "http://127.0.0.1:#{port}"
    assert {:ok, %{status: 200, body: "inside"}} = Outbound.request(:get, mine <> "/x", allow_hosts: [mine])

    assert {:error, {:private_ip, _}} = Outbound.request(:get, mine <> "/x")
    assert {:error, {:private_ip, _}} = Outbound.request(:get, "http://127.0.0.1:1/x", allow_hosts: [mine])
    assert {:error, {:private_host, _}} = Outbound.request(:get, "http://localhost:#{port}/x", allow_hosts: [mine])
    assert {:error, {:private_ip, _}} = Outbound.request(:get, "http://10.0.0.5/x", allow_hosts: [mine, "http://10.0.0.5:8080"])
    assert {:error, {:disallowed_scheme, "file"}} = Outbound.request(:get, "file:///etc/passwd", allow_hosts: ["file://"])
  end

  test "the address that clouds keep credentials at stays refused, also when it is configured" do
    for url <- ["http://169.254.169.254/latest", "http://metadata.google.internal/x", "http://[fe80::1]/x"] do
      assert {:error, _} = Outbound.validate_url(url, allow_hosts: [url])
    end
  end

  test "other ways to write a private address are private too" do
    for host <- ~w(localhost. app.localhost 127.1 2130706433 0x7f000001 [::ffff:127.0.0.1] [::ffff:10.0.0.1] [::1] 100.64.0.1 0.0.0.0) do
      assert {:error, {kind, _}} = Outbound.validate_url("http://#{host}/"), "#{host} was let through"
      assert kind in [:private_ip, :private_host]
    end

    for host <- ~w(example.com 8.8.8.8 172.32.0.1 100.128.0.1 localhost.example.com), do: assert(Outbound.validate_url("https://#{host}/") == :ok)
  end

  test "addresses that are nobody's, or hold another address, are refused; those beside them aren't" do
    for host <- ~w(198.18.0.1 198.19.255.255 192.0.0.1 192.0.2.1 198.51.100.7 203.0.113.9 224.0.0.1 240.0.0.1 255.255.255.255 169.254.1.1
                   [64:ff9b::7f00:1] [2002:7f00:1::] [2001:db8::1] [2001::1] [3fff::1] [fc00::1] [fe80::1] [ff02::1] [::] [::7f00:1]) do
      assert {host, {:error, true}} == {host, with({:error, _} <- Outbound.validate_url("http://#{host}/"), do: {:error, true})}
    end

    for host <- ~w(198.17.0.1 198.20.0.1 192.0.1.1 192.0.3.1 223.255.255.254 169.253.0.1 172.15.0.1 172.32.0.1 100.63.0.1 [2606:4700::1111] [2001:4860::8888] [2a00::1]) do
      assert {host, :ok} == {host, Outbound.validate_url("http://#{host}/")}
    end
  end

  test "a name that leads to this machine or a private network is refused, looked up once" do
    port = serve(fn _ -> Response.text("inside") end)
    me = self()
    ask = fn addresses, opts -> Outbound.request(:get, "http://shop.example:#{port}/x", [resolver: fn host -> send(me, {:asked, host}); addresses end, timeout: 2.0] ++ opts) end

    for private <- [{127, 0, 0, 1}, {10, 0, 0, 5}, {169, 254, 169, 254}, {0, 0, 0, 0, 0, 0, 0, 1}, {0, 0, 0, 0, 0, 0xFFFF, 0x7F00, 1}], addresses <- [[private], [{93, 184, 215, 14}, private]] do
      assert ask.(addresses, []) == {:error, {:private_ip, "shop.example"}}
      assert_received {:asked, "shop.example"}
      refute_received {:asked, _}
    end

    assert {:error, {:failed_connect, _}} = ask.([], [])
    assert {:error, :timeout} = Outbound.request(:get, "http://slow.example/", resolver: fn _ -> Process.sleep(5000) end, timeout: 0.05)
    # The computer's own names
    assert {:error, _} = Outbound.request(:get, "http://#{:inet.gethostname() |> elem(1)}:#{port}/", timeout: 5.0)
  end

  test "the request goes to the address that was looked at, with the name in its Host header" do
    port = serve(fn req -> Response.text(req.headers["host"] <> req.uri) end)
    ask = fn url, addresses, opts -> Outbound.request(:get, url, [resolver: fn _ -> addresses end, allow_private: true, timeout: 2.0] ++ opts) end

    assert {:ok, %{body: body}} = ask.("http://shop.example:#{port}/a?b=1#c", [{127, 0, 0, 1}], [])
    assert body == "shop.example:#{port}/a?b=1"
    assert {:ok, %{body: "other.example/"}} = ask.("http://shop.example:#{port}/", [{127, 0, 0, 1}], headers: [{"Host", "other.example"}])
    assert {:ok, %{body: "shop.example:" <> _}} = ask.("http://shop.example:#{port}/", [{127, 0, 0, 1}], max_bytes: 100)
    # The next one, where nobody listens at the first
    assert {:ok, %{status: 200}} = ask.("http://shop.example:#{port}/", [{0, 0, 0, 0, 0, 0, 0, 1}, {127, 0, 0, 1}], [])
    # (addresses in the URL itself aren't looked up)
    assert {:ok, %{body: "127.0.0.1:" <> _}} = ask.("http://127.0.0.1:#{port}/", [{10, 0, 0, 1}], [])
  end

  test "a redirect isn't followed to another address" do
    target = serve(fn _ -> Response.text("secret") end)
    port = serve(fn _ -> Response.redirect("http://127.0.0.1:#{target}/", external: true) end)
    mine = "http://127.0.0.1:#{port}"
    assert {:ok, %{status: 302}} = Outbound.request(:get, mine, allow_hosts: [mine])
  end
end
