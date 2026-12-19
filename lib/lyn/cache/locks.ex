defmodule Lyn.Cache.Locks do
  @moduledoc """
  One process of this node at a time for each key; the others wait in line. Who dies, or waits too long, loses the place.
  """
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Runs `fun` while no other process has `key`, or without that after waiting `ms` milliseconds."
  def run(key, ms, fun) do
    ref = make_ref()

    locked =
      try do
        GenServer.call(__MODULE__, {:lock, key, ref}, ms)
      catch
        :exit, _ -> :late
      end

    try do
      fun.()
    after
      GenServer.cast(__MODULE__, {:unlock, key, ref})
      # An answer that came after the wait
      if locked == :late, do: receive(do: ({^ref, :locked} -> :ok), after: (0 -> :ok))
    end
  end

  @impl true
  def init(_), do: {:ok, %{}}

  # key => the queue of {ref, pid, monitor, from}; the first has the lock
  @impl true
  def handle_call({:lock, key, ref}, {pid, _} = from, state) do
    entry = {ref, Process.monitor(pid), from}

    case Map.get(state, key, []) do
      [] -> {:reply, :locked, Map.put(state, key, [entry])}
      line -> {:noreply, Map.put(state, key, line ++ [entry])}
    end
  end

  @impl true
  def handle_cast({:unlock, key, ref}, state), do: {:noreply, leave(state, key, &(elem(&1, 0) == ref))}

  @impl true
  def handle_info({:DOWN, monitor, :process, _, _}, state) do
    {:noreply, Enum.reduce(Map.keys(state), state, fn key, acc -> leave(acc, key, &(elem(&1, 1) == monitor)) end)}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp leave(state, key, gone?) do
    line = Map.get(state, key, [])
    {gone, rest} = Enum.split_with(line, gone?)
    Enum.each(gone, fn {_, monitor, _} -> Process.demonitor(monitor, [:flush]) end)
    with [{_, _, from} | _] <- rest, true <- hd(rest) != hd(line), do: GenServer.reply(from, :locked)
    if rest == [], do: Map.delete(state, key), else: Map.put(state, key, rest)
  end
end
