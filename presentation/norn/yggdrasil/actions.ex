defmodule Norn.Yggdrasil.Actions do
  @moduledoc "Session actions available only to a private live client, never the demo."
  alias Norn.Client

  def perform(b, id, "doctor", _), do: Client.live(b.endpoint, id, "doctor")

  def perform(%{endpoint: {:socket, _} = endpoint}, id, "archive", _),
    do: Client.live(endpoint, id, "archive")

  def perform(b, id, op, %{"provider" => p, "model" => m} = q)
      when op in ["new_session", "handoff"] and is_binary(p) and is_binary(m) do
    Client.live(b.endpoint, id, op, Map.take(q, ~w(provider model turn)))
  end

  def perform(b, id, "approvals", %{"mode" => mode}) when mode in ~w(auto ask reset),
    do: Client.live(b.endpoint, id, "approvals", %{"mode" => mode})

  def perform(b, id, "permissions", %{"mode" => mode} = q)
      when mode in ~w(chat read agent isolated) do
    engine = q["container_engine"]
    path = q["workspace"]

    cond do
      not is_nil(engine) and engine not in ["docker", "podman"] ->
        {:error, :invalid_request}

      not is_nil(path) and (not is_binary(path) or String.trim(path) == "") ->
        {:error, :workspace_required}

      true ->
        opts = Map.take(q, ~w(mode container_engine))

        opts =
          if path && mode != "chat", do: Map.put(opts, "workspace", Path.expand(path)), else: opts

        Client.live(b.endpoint, id, "permissions", opts)
    end
  end

  def perform(b, id, "memory", %{"enabled" => enabled}) when is_boolean(enabled),
    do: Client.live(b.endpoint, id, "memory", %{"enabled" => enabled})

  def perform(b, id, "start_job", %{"command" => command}) when is_binary(command),
    do: Client.live(b.endpoint, id, "start_job", %{"command" => command})

  def perform(b, id, op, %{"job" => job}) when op in ["job", "stop_job"] and is_binary(job),
    do: Client.live(b.endpoint, id, op, %{"job" => job})

  # View a child's own diff, then bring one explicitly selected file back
  # to its registered parent. The core checks conflicts and both grants.
  def perform(b, id, "merge", %{"path" => path} = q) when is_binary(path) do
    case Map.fetch(q, "child") do
      :error ->
        Client.live(b.endpoint, id, "merge", %{"paths" => [path]})

      {:ok, child} when is_binary(child) ->
        with :ok <- Norn.Yggdrasil.Bridge.member(b, child),
             do: Client.live(b.endpoint, id, "merge", %{"child" => child, "paths" => [path]})

      _ ->
        {:error, :invalid_request}
    end
  end

  def perform(b, id, "checkpoint", %{"path" => path}) when is_binary(path) and path != "" do
    Client.live(b.endpoint, id, "checkpoint", %{"path" => Path.expand(path)})
  end

  def perform(_, _, _, _), do: {:error, :invalid_request}
end
