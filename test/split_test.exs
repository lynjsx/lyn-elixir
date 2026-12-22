defmodule Lyn.SplitTest do
  @moduledoc "`lynx serve --split`: real processes, which none may outlive."
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  alias Lyn.Cli.Application, as: Cli
  alias Lyn.Service.Split
  alias Lyn.State
  alias Lyn.Test.OsProcess

  @pay """
  @service "billing"
  def charge(n :: integer) do
    "\#{Lyn.Service.Mesh.self_name()} \#{System.pid()} \#{n}"
  end

  def Pay() do
    receipt = state("")
    <button onClick={fn -> receipt = charge(2) end}>{receipt}</button>
  end
  """

  setup do
    State.reset_all()
    base = Path.join(System.tmp_dir!(), "lyn_split_#{System.unique_integer([:positive])}") |> Path.expand()
    capture_io(fn -> Cli.run(["new", base, "--minimal"]) end)
    File.write!(Path.join(base, "ui/pages/pay.lynx"), @pay)

    on_exit(fn ->
      State.reset_all()
      File.rm_rf!(base)
    end)

    {:ok, base: base}
  end

  # A port with free ones after it. The system takes the ports of other programs, and of `port: 0`, from 32768 up: one from
  # there may be free here and somebody's a second later, when the service starts
  defp base_port do
    port = Enum.random(20_000..32_000)
    if Enum.all?(0..2, &free?(port + &1)), do: port, else: base_port()
  end

  defp free?(port) do
    with {:ok, socket} <- :gen_tcp.listen(port, ip: {127, 0, 0, 1}), do: :gen_tcp.close(socket) == :ok, else: (_ -> false)
  end

  defp serve(base, port, replicas) do
    run = "Application.ensure_all_started(:lyn); Lyn.Cli.Application.main(System.argv())"
    ebin = :lyn |> :code.lib_dir() |> to_string() |> Path.join("ebin")
    args = ["--erl", "+Bd", "-pa", ebin, "-e", run, "--", "serve", base, "--split", "--port=#{port}", "--replicas=#{replicas}"]
    OsProcess.start(System.find_executable("elixir"), args, env: [{"INTERNAL_SERVICE_KEY", nil}, {"LYN_ENV", nil}, {"APP_ENV", nil}])
  end

  defp charge(port) do
    headers = [{~c"X-Lyn-Rpc", ~c"1"}]
    body = JSON.encode!(%{"fn" => "App.Ui.Pages.charge", "args" => [2]})

    case :httpc.request(:post, {~c"http://127.0.0.1:#{port}/_lyn/rpc", headers, ~c"application/json", body}, [timeout: 10_000], body_format: :binary) do
      {:ok, {{_, status, _}, _, body}} -> {status, JSON.decode!(body)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp service_pid(port) do
    case charge(port) do
      {200, %{"result" => "billing " <> rest}} -> rest |> String.split() |> hd()
      _ -> nil
    end
  end

  test "the ports of a plan" do
    assert Split.plan(["mail", "billing"], 8080, 2) == %{"billing" => [8081, 8082], "mail" => [8083, 8084]}
  end

  @tag timeout: 180_000
  test "starts every service, takes turns, and starts one again that crashed", %{base: base} do
    port = base_port()
    os = serve(base, port, 2)
    OsProcess.output(os, "dev server listening on http://127.0.0.1:#{port}\n")
    pids = for(_ <- 1..4, do: service_pid(port)) |> Enum.uniq()
    assert length(pids) == 2
    refute nil in pids
    refute "#{os.pid}" in pids

    # Without a signature, the service itself does nothing
    assert {401, %{"error" => "Missing service authorization token"}} = charge(port + 1)

    # The secret isn't where others on this computer can read it
    {arguments, 0} = System.cmd("ps", ["-o", "command=", "-p", hd(pids)])
    assert arguments =~ "--service=billing"
    refute arguments =~ "INTERNAL_SERVICE_KEY"

    OsProcess.signal(%{pid: hd(pids)}, "KILL")
    assert OsProcess.wait_until(fn -> length(Enum.uniq(for _ <- 1..4, do: service_pid(port))) == 2 and not OsProcess.alive?(hd(pids)) end, 300)

    now = for(_ <- 1..4, do: service_pid(port)) |> Enum.uniq()
    OsProcess.signal(os, "TERM")
    assert {:exit, 0, _} = OsProcess.output(os, :exit)
    assert OsProcess.wait_until(fn -> not Enum.any?(now, &OsProcess.alive?/1) end)
  end

  for signal <- ["INT", "KILL"] do
    @tag timeout: 120_000
    test "none is left behind after SIG#{signal}", %{base: base} do
      port = base_port()
      os = serve(base, port, 1)
      OsProcess.output(os, "dev server listening on http://127.0.0.1:#{port}\n")
      pid = service_pid(port)
      assert OsProcess.alive?(pid)
      OsProcess.signal(os, unquote(signal))
      assert {:exit, _, _} = OsProcess.output(os, :exit)
      assert OsProcess.wait_until(fn -> not OsProcess.alive?(pid) end)
    end
  end

  @tag timeout: 120_000
  test "a service that can't start stops all of it, with the reason", %{base: base} do
    port = base_port()
    {:ok, taken} = :gen_tcp.listen(port + 1, ip: {127, 0, 0, 1})
    assert {:exit, 1, output} = serve(base, port, 1) |> OsProcess.output(:exit)
    assert output =~ "[billing:#{port + 1}] Port #{port + 1} is in use"
    assert output =~ "The service billing didn't start on port #{port + 1}"
    :gen_tcp.close(taken)
  end
end
