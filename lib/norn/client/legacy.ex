defmodule Norn.Client.Legacy do
  @moduledoc false
  # A 0.15 service may be running important jobs. Use its existing operations
  # until the user can restart it, without creating a placeholder conversation.
  alias Norn.Client

  def directory(endpoint) do
    with {:ok, [first | _] = graph} <- Client.graph(endpoint),
         {:ok, rows} <- Client.live(endpoint, first.id, "sessions") do
      by_id = Map.new(rows, &{&1.id, &1})

      roots =
        rows
        |> Enum.reject(&is_nil(&1.workspace))
        |> Enum.uniq_by(& &1.workspace)
        |> Map.new(fn row -> {row.workspace, workspace_root(endpoint, row.id)} end)

      {:ok,
       for(%{id: id} <- graph, row = by_id[id], do: Map.put(row, :root, roots[row.workspace]))}
    end
  end

  defp workspace_root(endpoint, id) do
    case Client.live(endpoint, id, "info", %{"history" => "none"}) do
      {:ok, %{environment: %{root: path}}} -> path
      _ -> nil
    end
  end

  def saved(endpoint) do
    with {:ok, graph} <- Client.graph(endpoint) do
      case graph do
        [first | _] ->
          Client.live(endpoint, first.id, "saved")

        [] ->
          # The old service can list inactive entries but needs a live
          # session to browse their summaries. Do not recover any yet.
          with {:ok, rows} <- Client.command(endpoint, nil, "list") do
            {:ok,
             for(
               %{"id" => id, "state" => state} = row <- rows,
               state != "unreadable",
               do: %{
                 id: id,
                 status: state,
                 name: row["name"],
                 title: nil,
                 provider: nil,
                 model: nil,
                 turns: 0,
                 queued: 0
               }
             )}
          end
      end
    end
  end

  # An explicit resume is allowed to recover this exact target.
  def resume(endpoint, target) do
    with {:ok, _} <- Client.command(endpoint, target, "sessions"), do: {:ok, target}
  end

  def share(endpoint, flags) do
    with {:ok, engine} <- Norn.Options.engine(flags),
         backend =
           if(flags["mode"] == "isolated" || flags["docker"] || flags["podman"],
             do: to_string(engine),
             else: "local"
           ),
         {:ok, rows} <- directory(endpoint),
         path = Path.expand(flags["workspace"]),
         row when not is_nil(row) <- Enum.find(rows, &(&1.root == path and &1.backend == backend)) do
      options = flags |> Map.delete("workspace") |> Map.put("share", row.id)
      Client.command(endpoint, nil, "new", %{"options" => options})
    else
      nil -> {:error, :backend_mismatch}
      error -> error
    end
  end
end
