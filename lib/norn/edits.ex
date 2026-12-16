defmodule Norn.Edits do
  @moduledoc """
  Session-local evidence for the built-in create and text replacement tools.
  The original bytes stay in memory. Only identifiers and paths are sent as
  events or recorded in the journal. Viewing a diff is an explicit client call.
  """
  alias Norn.{Access, Environment, Tools, Workspace}
  @limit 16
  @bytes 4 * 1024 * 1024

  defp readable?(config) do
    is_pid(config.environment) and match?({Tools.Read, _}, config.catalog["read_file"]) and
      Access.action(config, "read_file") in [:allow, :auto]
  end

  defp enabled?(config, name) do
    readable?(config) and config.mode not in ["read", "chat"] and
      match?({Tools.Write, _}, config.catalog[name]) and Access.action(config, name) != :deny
  end

  # Only take a preimage with a pre-existing file read grant for this path.
  # A write-only extension must never gain read access from the review feature.
  def prepare(config, name, args) do
    if match?({Tools.Write, _}, config.catalog[name]) and enabled?(config, name) do
      cond do
        name == "create_file" ->
          {:ok, nil}

        Access.action(config, "read_file") == :auto and Workspace.credential_path?(args["path"]) ->
          :untracked

        true ->
          Environment.execute(config.environment, "read_file", Map.take(args, ["path"]))
      end
    else
      :untracked
    end
  end

  # Template copies use the same exclusive create and undo receipts as
  # typed file writes. Load the declared resource only after approval.
  def execute(
        :untracked,
        %{catalog: %{"copy_skill_asset" => {{Tools.SkillResource, handle}, _}}} = config,
        "copy_skill_asset",
        args
      ) do
    with {:ok, file} <- Tools.SkillResource.asset(args, handle) do
      execute(prepare(config, "create_file", file), config, "create_file", file)
    end
  end

  def execute(:untracked, config, name, args),
    do: Norn.Tool.invoke(config.catalog, config.environment, name, args)

  def execute({:error, _} = error, _, _, _), do: error

  def execute({:ok, before}, config, name, args),
    do: Environment.commit(config.environment, name, args, before, config.edit_owner)

  def proposal(%{plan: {:ok, before}, name: name, arguments: args}) do
    with {:ok, updated} <- proposed(name, args, before) do
      cond do
        byte_size(updated) > 256 * 1024 -> {:error, :too_large}
        before == updated -> {:error, :no_change}
        true -> {:ok, %{path: args["path"], preview: Norn.TextDiff.preview(before, updated)}}
      end
    end
  end

  def proposal(%{plan: {:error, _} = error}), do: error
  def proposal(_), do: {:error, :preview_unavailable}

  # Invoked under the workspace owner's serialization. Recheck the exact
  # bytes reviewed before waiting for approval. The original operation still
  # executes through the configured backend, including the Podman worker.
  def commit(name, args, before, {owner, token, run}, execute) do
    path = args["path"]

    with {:ok, updated} <- proposed(name, args, before),
         :ok <- unchanged(execute, path, before),
         {:ok, _} = result <- execute.(name, args) do
      if updated != before do
        entry = %{
          id: Norn.Journal.id(),
          run: run,
          path: path,
          tool: name,
          created: is_nil(before),
          before: before,
          updated: updated
        }

        # Send directly from the workspace. A cancelled provider task cannot
        # swallow the receipt for a write that already reached disk.
        send(owner, {:edited, token, entry})
      end

      result
    end
  end

  defp proposed("create_file", args, nil), do: {:ok, args["content"]}

  defp proposed("replace_text", %{"old" => ""}, _), do: {:error, :invalid_operation}
  defp proposed("replace_text", args, before), do: Workspace.revise(before, [args])
  defp proposed("apply_patch", args, before), do: Workspace.revise(before, args["edits"])

  # create_file already uses an exclusive create on both backends.
  defp unchanged(_, _, nil), do: :ok

  defp unchanged(execute, path, previous) do
    case execute.("read_file", %{"path" => path}) do
      {:ok, ^previous} -> :ok
      {:error, :worker_disconnected} = error -> error
      _ -> {:error, {:conflict, path}}
    end
  end

  def remember(edits, entry) do
    [entry | edits]
    |> Enum.take(@limit)
    |> Enum.reduce_while({[], 0}, fn edit, {acc, n} ->
      size = n + byte_size(edit.before || "") + byte_size(edit.updated)
      if size <= @bytes, do: {:cont, {[edit | acc], size}}, else: {:halt, {acc, n}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  def summary(entry), do: Map.take(entry, [:id, :run, :tool, :path, :created])

  def list(config, edits) do
    if readable?(config),
      do: {:ok, Enum.map(edits, &summary/1)},
      else: {:ok, []}
  end

  def detail(config, edits, id) do
    with {:ok, entry} <- find(config, edits, id) do
      {:ok,
       Map.merge(summary(entry), %{
         preview: Norn.TextDiff.preview(entry.before, entry.updated),
         writable: enabled?(config, entry.tool)
       })}
    end
  end

  def undo(config, edits, id) do
    with {:ok, entry} <- find(config, edits, id),
         true <- enabled?(config, entry.tool),
         :ok <- Environment.revert(config.environment, entry) do
      {:ok, summary(entry), Enum.reject(edits, &(&1.id == id))}
    else
      false -> {:error, :denied}
      error -> error
    end
  end

  defp find(config, edits, id) do
    case readable?(config) && Enum.find(edits, &(&1.id == id)) do
      false -> {:error, :denied}
      nil -> {:error, :unknown_edit}
      entry -> {:ok, entry}
    end
  end
end
