defmodule Norn.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :unique, name: Norn.Registry},
      {Registry, keys: :duplicate, name: Norn.Watchers},
      {DynamicSupervisor, name: Norn.Environments, strategy: :one_for_one},
      {Task.Supervisor, name: Norn.Runs},
      {Task.Supervisor, name: Norn.Clients},
      {DynamicSupervisor, name: Norn.Jobs, strategy: :one_for_one},
      {DynamicSupervisor, name: Norn.Sessions, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :rest_for_one, name: Norn.Supervisor)
  end
end
