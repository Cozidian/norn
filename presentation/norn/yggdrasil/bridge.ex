defmodule Norn.Yggdrasil.Bridge do
  @moduledoc """
  Explicit browser operations over Norn.Client. Provider transport, raw
  tool invocation, arbitrary RPC and service lifecycle stay out of the API.
  """
  alias Norn.Client

  @enforce_keys [:endpoint, :access]
  defstruct [:endpoint, :access, :anchor, :demo_root, realms: %{}]

  def request(%{access: access}, _) when access not in [:control, :demo],
    do: {:error, :invalid_request}

  def request(bridge, %{"op" => op}) when op in ["graph", "directory"] do
    result =
      if op == "directory" and bridge.access == :control,
        do: Client.directory(bridge.endpoint, bridge.anchor),
        else: graph(bridge)

    with {:ok, rows} <- result do
      selected = if bridge.access != :demo, do: bridge.anchor

      {:ok,
       %{
         access: bridge.access,
         sessions: rows,
         realms: bridge.realms,
         selected: selected,
         private: bridge.endpoint == :local
       }}
    end
  end

  def request(bridge, %{"op" => op} = q) when not is_map_key(q, "id") and is_binary(op),
    do: Norn.Yggdrasil.Launch.request(bridge, q)

  def request(bridge, %{"op" => op, "id" => id} = q) when is_binary(id) and is_binary(op) do
    # Local SDK nodes may contain unrelated journal stores. Scope even direct
    # deep links and write requests to the same directory as discovery.
    with :ok <- member(bridge, id), do: perform(bridge, id, op, q)
  end

  def request(_, _), do: {:error, :invalid_request}

  def member(bridge, id) when is_binary(id) do
    with {:ok, rows} <- graph(bridge), true <- Enum.any?(rows, &(&1.id == id)) do
      :ok
    else
      false -> {:error, :not_found}
      error -> error
    end
  end

  defp graph(bridge), do: Client.graph(bridge.endpoint, bridge.anchor)

  defp perform(b, id, "timeline", q) do
    cursor = Map.get(q, "cursor", 0)

    if is_integer(cursor) and cursor >= 0,
      do: Client.live(b.endpoint, id, "timeline", %{"cursor" => cursor}),
      else: {:error, :invalid_cursor}
  end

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
         memory_enabled: s.memory,
         persistent: s.persistent,
         container_engine: s.container_engine,
         reviewing: s.reviewing,
         grants:
           Map.take(
             s.permissions,
             ~w(read_file list_files start_job start_container_job memory_write memory_forget)
           ),
         jobs: Enum.map(s.jobs, &Map.take(&1, [:id, :status, :exit_code])),
         skills: length(s.skill_index.entries),
         workspace: s.environment && s.environment.root,
         queue: s.queue,
         usage: Map.take(s.usage, [:totals, :coverage, :reports]),
         error: s.error
       }}
    end
  end

  defp perform(b, id, "dialogue", q),
    do: Client.live(b.endpoint, id, "transcript", Map.take(q, ["before", "scope"]))

  defp perform(b, id, op, q) when op in ["notes", "remember", "forget"] do
    with {:ok, s} <- info(b, id),
         true <- memory?(b, s) and note_allowed?(s, op, q) do
      Client.live(b.endpoint, id, op, Map.take(q, ~w(key scope text)))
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
       |> Map.take([:id, :name, :scope, :arguments, :reason, :grant])
       |> Map.put(:preview, preview)}
    else
      {:error, _} = error -> error
      _ -> {:error, :stale_request}
    end
  end

  defp perform(b, id, op, %{"request" => key})
       when op in ["allow", "deny", "always", "grant"] and is_binary(key),
       do: Client.live(b.endpoint, id, op, %{"request" => key})

  defp perform(b, id, op, %{"prompt" => prompt} = q)
       when op in ["submit", "enqueue", "steer"] and is_binary(prompt) do
    cond do
      b.access == :demo and (Map.get(q, "files", []) != [] or Map.get(q, "skills", []) != []) ->
        {:error, :invalid_attachments}

      not strings?(Map.get(q, "files", [])) or not strings?(Map.get(q, "skills", [])) ->
        {:error, :invalid_attachments}

      String.trim(prompt) == "" ->
        {:error, :empty_prompt}

      op == "steer" and not is_binary(q["run"]) ->
        {:error, :stale_run}

      true ->
        Client.live(b.endpoint, id, op, Map.take(q, ~w(prompt files skills run)))
    end
  end

  defp perform(b, id, "cancel", %{"run" => run}) when is_binary(run),
    do: Client.live(b.endpoint, id, "cancel", %{"run" => run})

  defp perform(b, id, "diff", %{"child" => child}) when is_binary(child) do
    with :ok <- member(b, child), do: Client.live(b.endpoint, id, "diff", %{"child" => child})
  end

  defp perform(_, _, "diff", %{"child" => _}), do: {:error, :invalid_request}

  defp perform(b, id, op, _)
       when op in [
              "pause_queue",
              "resume_queue",
              "clear_queue",
              "files",
              "context",
              "jobs",
              "edits",
              "diff",
              "children"
            ],
       do: Client.live(b.endpoint, id, op)

  defp perform(b, id, "dequeue", %{"item" => key}) when is_binary(key),
    do: Client.live(b.endpoint, id, "dequeue", %{"item" => key})

  defp perform(b, id, "branch", q),
    do: Client.live(b.endpoint, id, "branch", Map.take(q, ["name", "turn"]))

  defp perform(b, id, "fork", q) do
    cond do
      b.access == :demo ->
        path = Path.join(b.demo_root, "copy-#{System.unique_integer([:positive])}")
        Client.live(b.endpoint, id, "fork", %{"into" => path, "name" => q["name"]})

      is_nil(q["into"]) ->
        Client.live(b.endpoint, id, "fork", %{"temporary" => true, "name" => q["name"]})

      is_binary(q["into"]) and q["into"] != "" ->
        Client.live(b.endpoint, id, "fork", %{
          "into" => Path.expand(q["into"]),
          "name" => q["name"]
        })

      true ->
        {:error, :invalid_request}
    end
  end

  defp perform(b, id, "rename", %{"name" => name}) when is_binary(name),
    do: Client.live(b.endpoint, id, "rename", %{"name" => name})

  defp perform(b, id, "skills", _) do
    with {:ok, s} <- info(b, id), do: {:ok, s.skill_index}
  end

  defp perform(b, id, "tools", _) do
    with {:ok, s} <- info(b, id),
         do:
           {:ok,
            Map.take(s, [:permissions, :decisions, :reviewer, :remembered, :folder_grants, :auto])}
  end

  defp perform(b, id, op, %{"edit" => key}) when op in ["edit", "undo"] and is_binary(key),
    do: Client.live(b.endpoint, id, op, %{"edit" => key})

  defp perform(%{access: :control} = b, id, op, q),
    do: Norn.Yggdrasil.Actions.perform(b, id, op, q)

  defp perform(_, _, _, _), do: {:error, :invalid_request}

  defp info(b, id), do: Client.live(b.endpoint, id, "info", %{"history" => "none"})

  defp strings?(list), do: is_list(list) and Enum.all?(list, &is_binary/1)
  defp note_allowed?(_, "notes", _), do: true

  defp note_allowed?(s, "remember", %{"text" => text}) when is_binary(text),
    do: s.permissions["memory_write"] in [:allow, "allow", :ask, "ask"]

  defp note_allowed?(s, "forget", _),
    do: s.permissions["memory_forget"] in [:allow, "allow", :ask, "ask"]

  defp note_allowed?(_, _, _), do: false

  defp memory?(b, s),
    do:
      b.access == :control and s.memory == true and
        s.permissions["memory_search"] in [:allow, "allow", :ask, "ask"]

  defp active(nil), do: nil

  defp active(run) do
    state =
      Map.take(run.activity, [:partial, :clipped, :steps, :calls, :progress, :current, :recent])

    run |> Map.take([:id, :prompt, :tool, :elapsed_ms]) |> Map.put(:activity, state)
  end
end
