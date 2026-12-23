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

  test "a redirect isn't followed to another address" do
    target = serve(fn _ -> Response.text("secret") end)
    port = serve(fn _ -> Response.redirect("http://127.0.0.1:#{target}/", external: true) end)
    mine = "http://127.0.0.1:#{port}"
    assert {:ok, %{status: 302}} = Outbound.request(:get, mine, allow_hosts: [mine])
  end
end
