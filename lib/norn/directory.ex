defmodule Norn.Directory do
  @moduledoc """
  Lightweight session summaries owned by the sessions in the Registry.
  Clients can subscribe to invalidations within one journal store. No
  full transcript, process handle or approval ticket goes into another session.
  """
  alias Norn.Registry, as: Index
  alias Norn.Watchers

  def track(s) do
    value = {scope(s.config.store), summary(s)}
    {:ok, _} = Registry.register(Index, {:overview, s.id}, value)
    changed(elem(value, 0))
    s
  end

  def update(s) do
    {scope, current} = entry(s.id)
    next = summary(s)

    if Map.delete(current, :updated_at) != Map.delete(next, :updated_at) do
      Registry.update_value(Index, {:overview, s.id}, fn _ -> {scope, next} end)
      changed(scope)
    end

    s
  end

  def close(s) do
    Registry.unregister(Index, {:overview, s.id})
    changed(scope(s.config.store))
  end

  defp scope(nil), do: nil
  defp scope(store), do: Path.expand(store)

  defp entry(id) do
    case Registry.lookup(Index, {:overview, id}) do
      [{_, value}] -> value
      [] -> nil
    end
  end

  def store(id) do
    case entry(id) do
      {nil, _} -> {:error, :ephemeral_history}
      {store, _} -> {:ok, store}
      nil -> {:error, :not_found}
    end
  end

  def list(id) do
    case entry(id) do
      {scope, _} -> {:ok, list_store(scope, id)}
      nil -> {:error, :not_found}
    end
  end

  # A client can browse before it has a session of its own. Keep these
  # private titles and filesystem paths out of the public graph projection.
  def list_store(store, current \\ nil) do
    store
    |> scope()
    |> live()
    |> Enum.sort_by(if(current, do: &order(&1, current), else: & &1.sequence))
    |> Enum.map(&Map.delete(&1, :sequence))
  end

  defp live(scope) do
    rows =
      Registry.select(Index, [
        {{{:overview, :_}, :"$1", {scope, :"$2"}}, [], [{{:"$1", :"$2"}}]}
      ])

    for {pid, row} <- rows, Process.alive?(pid), do: row
  end

  # Explicit allowlist. In particular, :title is inferred from the first prompt.
  @graph_fields ~w(id name parent relation workspace backend provider model mode turns queued jobs status delegating merged updated_at)a
  def graph_fields, do: @graph_fields

  def graph(store) do
    store
    |> scope()
    |> live()
    |> Enum.sort_by(& &1.sequence)
    |> Enum.map(&Map.take(&1, @graph_fields))
  end

  def graph_for(id) do
    case entry(id) do
      {store, _} -> {:ok, graph(store)}
      nil -> {:error, :not_found}
    end
  end

  defp order(row, id) do
    {row.id != id, row.status != "approval", row.status != "running", -row.updated_at, row.id}
  end

  def watch(id) do
    case entry(id) do
      {scope, _} ->
        {:ok, _} = Registry.register(Watchers, scope, id)
        {:ok, {scope, id}}

      nil ->
        {:error, :not_found}
    end
  end

  def unwatch(nil), do: :ok
  def unwatch({scope, id}), do: Registry.unregister_match(Watchers, scope, id)

  defp changed(scope) do
    Registry.dispatch(Watchers, scope, fn observers ->
      for {pid, id} <- observers, do: send(pid, {:norn, id, nil, :sessions_changed})
    end)
  end

  def title(messages, prompt \\ nil) do
    first = Enum.find_value(messages, &if(&1.role == :user, do: &1.content))

    case first || prompt do
      nil ->
        nil

      text ->
        text
        |> String.slice(0, 96)
        |> String.replace(~r/[\s\p{Cc}\p{Cf}]+/u, " ")
        |> String.trim()
    end
  end

  defp summary(s) do
    selected = Norn.Providers.describe(s.config.model)
    jobs = Enum.count(s.jobs, &is_pid(&1.pid))
    prompt = if s.run && !s.run.tool, do: s.run.prompt

    workspace =
      case Registry.lookup(Index, {:workspace, s.config.environment}) do
        [{_, info}] -> info
        [] -> nil
      end

    status =
      cond do
        s.approval -> "approval"
        s.run -> "running"
        s.queue.paused -> "paused"
        jobs > 0 -> "background"
        match?({:error, _}, s.last) -> "failed"
        true -> "idle"
      end

    %{
      id: s.id,
      sequence: s.sequence,
      parent: s.config.parent,
      relation: s.config.relation,
      workspace: workspace && workspace.id,
      root: workspace && workspace.root,
      backend: workspace && Atom.to_string(workspace.backend),
      merged: s.merged,
      delegating: match?(%{activity: %{current: "delegate"}}, s.run),
      name: s.config.name,
      title: title(s.history, prompt),
      origin: s.config.origin,
      provider: selected.provider,
      model: selected.model,
      mode: s.config.mode,
      auto: s.config.auto,
      memory: s.config.memory,
      turns: Norn.Context.turns(s.history),
      queued: length(s.queue.items),
      jobs: jobs,
      status: status,
      updated_at: System.system_time(:millisecond)
    }
  end
end
