defmodule Lyn.Service.Split do
  @moduledoc """
  The services of `lynx serve --split`: each in a process of its own on this computer, started with the web server, started
  again when one crashes, and stopped with it.

  A service reads from a pipe that this process holds. The system closes it when the web server ends in whatever way, also
  by `kill -9`, and the service ends then: see `stop_with_parent/0`. So none can be left behind.
  """

  use GenServer

  alias Lyn.Config.Env
  alias Lyn.Service.Mesh

  @child "LYN_SPLIT_CHILD"
  @restarts 5
  @within_ms 60_000

  @doc "Where each service goes: `%{\"billing\" => [8081, 8082]}`."
  def plan(services, base_port, replicas) do
    {plan, _next} =
      services
      |> Enum.sort()
      |> Enum.reduce({%{}, base_port + 1}, fn name, {plan, port} ->
        {Map.put(plan, name, Enum.to_list(port..(port + replicas - 1))), port + replicas}
      end)

    plan
  end

  @doc """
  Starts the services and waits until they listen: `:ok`, or `{:error, message}` when one can't start. This process becomes
  the web server for them: calls go there from now on.
  """
  def start(target, plan) do
    urls = Map.new(plan, fn {name, ports} -> {name, Enum.map(ports, &"http://127.0.0.1:#{&1}")} end)
    Env.set("LYN_SPLIT_SERVICES", JSON.encode!(urls))
    Mesh.configure(nil, urls)
    {:ok, pid} = GenServer.start_link(__MODULE__, {target, plan, env(urls)}, name: __MODULE__)
    GenServer.call(pid, :ready, :infinity)
  end

  @doc "In a service: ends this program when the one that started it is gone."
  def stop_with_parent do
    if System.get_env(@child) == "1" do
      spawn(fn -> wait_for_end() end)
    end

    :ok
  end

  defp wait_for_end do
    case IO.read(:stdio, :line) do
      line when is_binary(line) -> wait_for_end()
      _ -> System.halt(0)
    end
  end

  # Secrets go by the environment: anyone on this computer can read the arguments of a program
  defp env(urls) do
    key =
      if Enum.all?(["INTERNAL_SERVICE_KEY", "LYN_SERVICE_SIGNING_KEY"], &((Env.raw(&1) || "") == "")) and not Env.is_production?() do
        key = :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower)
        Env.set("INTERNAL_SERVICE_KEY", key)
        [{"INTERNAL_SERVICE_KEY", key}]
      else
        []
      end

    [{"LYN_SPLIT_SERVICES", JSON.encode!(urls)}, {@child, "1"} | key]
  end

  # --- The processes ---------------------------------------------------------------------------------------------------

  @impl true
  def init({target, plan, env}) do
    todo = for {name, ports} <- plan, port <- ports, do: {name, port}
    state = %{target: target, env: env, running: %{}, waiting: MapSet.new(todo), starts: %{}, asked: nil, failed: nil}
    {:ok, Enum.reduce(todo, state, &open/2)}
  end

  @impl true
  def handle_call(:ready, from, state), do: {:noreply, tell(%{state | asked: from})}

  @impl true
  def handle_info({port, {:data, {_, line}}}, state) when is_map_key(state.running, port) do
    {name, at} = service = state.running[port]
    IO.puts("[#{name}:#{at}] #{line}")
    listens? = String.contains?(line, "listening on http")
    {:noreply, if(listens?, do: tell(%{state | waiting: MapSet.delete(state.waiting, service)}), else: state)}
  end

  def handle_info({port, {:exit_status, status}}, state) when is_map_key(state.running, port) do
    {{name, at} = service, running} = Map.pop!(state.running, port)
    state = %{state | running: running}
    now = System.monotonic_time(:millisecond)
    recent = Enum.filter(Map.get(state.starts, service, []), &(now - &1 < @within_ms))

    cond do
      # It never worked: a mistake in the app, or a port that is in use
      MapSet.member?(state.waiting, service) and state.asked != :told ->
        {:noreply, tell(%{state | failed: "The service #{name} didn't start on port #{at} (exit code #{status})"})}

      length(recent) > @restarts ->
        IO.puts(:stderr, "[#{name}:#{at}] ended #{length(recent)} times within a minute, and isn't started again")
        {:noreply, state}

      true ->
        IO.puts(:stderr, "[#{name}:#{at}] ended (exit code #{status}). Starting it again")
        Process.send_after(self(), {:again, service}, 500 * length(recent))
        {:noreply, state}
    end
  end

  def handle_info({:again, service}, state), do: {:noreply, open(service, state)}
  def handle_info(_, state), do: {:noreply, state}

  defp open({name, port_number} = service, state) do
    {program, first} = command()
    args = first ++ ["serve", state.target, "--service=#{name}", "--host=127.0.0.1", "--port=#{port_number}", "--no-hot"]
    env = for {k, v} <- [{"LYN_SERVICE", name} | state.env], do: {String.to_charlist(k), String.to_charlist(v)}

    port =
      Port.open({:spawn_executable, program}, [:binary, :exit_status, :stderr_to_stdout, {:line, 4_096}, args: args, env: env])

    starts = Map.update(state.starts, service, [System.monotonic_time(:millisecond)], &[System.monotonic_time(:millisecond) | &1])
    %{state | running: Map.put(state.running, port, service), starts: starts}
  end

  # As bin/lynx does it, without its look at whether Lyn itself needs compiling. (+Bi: Ctrl-C goes to the whole group, and
  # the web server is the one to decide)
  defp command do
    elixir = System.find_executable("elixir") || raise(RuntimeError, "`elixir` isn't in the PATH. `--split` needs it")
    # (the folder of the app, not of a module: under `mix test --cover` modules are compiled in memory)
    ebin = :lyn |> :code.lib_dir() |> to_string() |> Path.join("ebin")
    run = "Application.ensure_all_started(:lyn); Lyn.Cli.Application.main(System.argv())"
    {elixir, ["--erl", "+Bi", "-pa", ebin, "-e", run, "--"]}
  end

  defp tell(%{asked: asked} = state) when asked in [nil, :told], do: state

  defp tell(state) do
    cond do
      state.failed ->
        GenServer.reply(state.asked, {:error, state.failed})
        %{state | asked: :told}

      MapSet.size(state.waiting) == 0 ->
        GenServer.reply(state.asked, :ok)
        %{state | asked: :told}

      true ->
        state
    end
  end
end
