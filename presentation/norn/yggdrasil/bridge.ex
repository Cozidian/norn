defmodule Norn.Yggdrasil.Bridge do
  @moduledoc """
  A small, explicit browser interface to Norn.Client. No generic RPC,
  user-selected destinations, service creation or permission changes.
  """
  alias Norn.Client

  @enforce_keys [:endpoint, :access]
  defstruct [:endpoint, :access, :anchor, :demo_root, realms: %{}]

  def request(bridge, %{"op" => "graph"}) do
    with {:ok, rows} <- graph(bridge) do
      selected = if bridge.access != :demo, do: bridge.anchor
      {:ok, %{access: bridge.access, sessions: rows, realms: bridge.realms, selected: selected}}
    end
  end

  def request(bridge, %{"op" => op, "id" => id} = q) when is_binary(id) and is_binary(op) do
    # Local SDK nodes may contain unrelated journal stores. Scope even direct
    # deep links and write requests to the same directory as discovery.
    with {:ok, rows} <- graph(bridge),
         true <- Enum.any?(rows, &(&1.id == id)) do
      perform(bridge, id, op, q)
    else
      false -> {:error, :not_found}
      error -> error
    end
  end

  def request(_, _), do: {:error, :invalid_request}

  defp graph(bridge), do: Client.graph(bridge.endpoint, bridge.anchor)

  defp perform(b, id, "timeline", q) do
    cursor = Map.get(q, "cursor", 0)

    if is_integer(cursor) and cursor >= 0,
      do: Client.live(b.endpoint, id, "timeline", %{"cursor" => cursor}),
      else: {:error, :invalid_cursor}
  end

  defp perform(%{access: access}, _, _, _) when access not in [:control, :demo],
    do: {:error, :read_only}

  defp perform(b, id, "details", _) do
    with {:ok, s} <- Client.live(b.endpoint, id, "info", %{"history" => "recent"}) do
      {:ok,
       %{
         last:
           case List.last(s.history) do
             %{content: text} -> String.slice(text, 0, 300)
             _ -> nil
           end,
         active: active(s.active),
         approval: s.approval && Map.take(s.approval, [:id, :name]),
         auto: s.auto,
         memory: memory?(b, s),
         workspace: s.environment && s.environment.root,
         queue: %{
           paused: s.queue.paused,
           items: Enum.map(s.queue.items, &Map.take(&1, [:id, :kind, :prompt]))
         },
         usage: Map.take(s.usage, [:totals, :coverage, :reports]),
         error: s.error
       }}
    end
  end

  defp perform(b, id, "dialogue", q),
    do: Client.live(b.endpoint, id, "transcript", Map.take(q, ["before"]))

  defp perform(b, id, "notes", _) do
    with {:ok, s} <- info(b, id),
         true <- memory?(b, s) do
      Client.live(b.endpoint, id, "notes")
    else
      false -> {:error, :memory_disabled}
      error -> error
    end
  end

  defp perform(b, id, "review", %{"request" => key}) when is_binary(key) do
    with {:ok, s} <- info(b, id),
         %{id: ^key} = approval <- s.approval do
      preview =
        case Client.live(b.endpoint, id, "proposal", %{"request" => key}) do
          {:ok, proposal} -> proposal.preview
          _ -> nil
        end

      {:ok,
       approval
       |> Map.take([:id, :name, :scope, :arguments, :reason])
       |> Map.put(:preview, preview)}
    else
      {:error, _} = error -> error
      _ -> {:error, :stale_request}
    end
  end

  defp perform(b, id, op, %{"request" => key}) when op in ["allow", "deny"] and is_binary(key),
    do: Client.live(b.endpoint, id, op, %{"request" => key})

  defp perform(b, id, op, %{"prompt" => prompt} = q)
       when op in ["submit", "enqueue", "steer"] and is_binary(prompt) do
    cond do
      String.trim(prompt) == "" -> {:error, :empty_prompt}
      op == "steer" and not is_binary(q["run"]) -> {:error, :stale_run}
      op == "steer" -> Client.live(b.endpoint, id, op, %{"run" => q["run"], "prompt" => prompt})
      true -> Client.live(b.endpoint, id, op, %{"prompt" => prompt})
    end
  end

  defp perform(b, id, "cancel", %{"run" => run}) when is_binary(run),
    do: Client.live(b.endpoint, id, "cancel", %{"run" => run})

  defp perform(b, id, op, _) when op in ["pause_queue", "resume_queue"],
    do: Client.live(b.endpoint, id, op)

  defp perform(b, id, "dequeue", %{"item" => key}) when is_binary(key),
    do: Client.live(b.endpoint, id, "dequeue", %{"item" => key})

  defp perform(b, id, "branch", q),
    do: Client.live(b.endpoint, id, "branch", Map.take(q, ["name", "turn"]))

  defp perform(b, id, "fork", q) do
    opts =
      if b.access == :demo do
        path = Path.join(b.demo_root, "copy-#{System.unique_integer([:positive])}")
        %{"into" => path}
      else
        %{"temporary" => true}
      end

    Client.live(b.endpoint, id, "fork", Map.put(opts, "name", q["name"]))
  end

  defp perform(_, _, _, _), do: {:error, :invalid_request}

  defp info(b, id), do: Client.live(b.endpoint, id, "info", %{"history" => "none"})

  defp memory?(b, s),
    do:
      b.access == :control and s.memory == true and
        s.permissions["memory_search"] in [:allow, "allow"]

  defp active(nil), do: nil

  defp active(run) do
    state = Map.take(run.activity, [:partial, :clipped, :steps, :calls, :progress, :current])
    run |> Map.take([:id, :prompt, :tool, :elapsed_ms]) |> Map.put(:activity, state)
  end
end
