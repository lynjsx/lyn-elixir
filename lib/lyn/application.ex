defmodule Lyn.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    Lyn.State.ensure_started()

    children = [
      Lyn.Cache.Locks,
      Lyn.Sweeper,
      Lyn.Live.Push,
      {DynamicSupervisor, strategy: :one_for_one, name: Lyn.Db.PortSupervisor}
    ]

    opts = [strategy: :one_for_one, name: Lyn.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
