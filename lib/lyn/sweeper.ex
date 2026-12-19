defmodule Lyn.Sweeper do
  @moduledoc "Once a minute, removes from memory what has run out: cached values, sessions and used service tokens."
  use GenServer

  alias Lyn.State

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(_) do
    Process.send_after(self(), :sweep, 60_000)
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep()
    Process.send_after(self(), :sweep, 60_000)
    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  def sweep(now \\ System.system_time(:second)) do
    Lyn.Cache.MemoryStore.sweep()
    :ets.select_delete(State.sessions_table(), [{{:_, :_, :"$1"}, [{:<, :"$1", now}], [true]}])
    :ets.select_delete(State.replay_table(), [{{:_, :"$1"}, [{:is_integer, :"$1"}, {:<, :"$1", now}], [true]}])
    :ok
  end
end
