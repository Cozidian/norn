defmodule Norn.Approval do
  @moduledoc """
  Session approval rules. A tool is validated and granted before its
  arguments are considered. An unknown operation goes to review.
  """
  alias Norn.{Access, Tools, Workspace}

  # Keep a fixed-size fingerprint, never another copy of a command, document
  # or secret. The session owns these keys separately from inherited config.
  def key(name, args) do
    {name, :crypto.hash(:sha256, :erlang.term_to_binary(args, [:deterministic]))}
  end

  def check(%{config: config, remembered: remembered} = session, name, args, plan) do
    case Access.action(config, name) do
      :deny ->
        {:deny, :policy}

      :allow ->
        {:allow, :policy}

      rule ->
        cond do
          rule == :auto and routine?(session, name, args, plan) -> {:allow, :auto}
          MapSet.member?(remembered, key(name, args)) -> {:allow, :always}
          true -> :ask
        end
    end
  end

  # Only the bound workspace operations run on this path. The original
  # command is never passed to an interpreter after automatic approval.
  defp routine?(_, name, _, {:probe, _}) when name in ["bash", "run_command"], do: true

  defp routine?(%{config: config}, "create_file", %{"path" => path}, _) do
    match?({Tools.Write, _}, config.catalog["create_file"]) and ordinary?(path)
  end

  defp routine?(%{config: config}, "create_document", %{"path" => path}, _) do
    match?({Tools.CreateDocument, _}, config.catalog["create_document"]) and ordinary?(path)
  end

  # This temporary tool appears only in the turn's catalog. It creates
  # exclusively through the workspace's create_file operation.
  defp routine?(%{config: config}, "copy_skill_asset", %{"destination" => path}, _) do
    not Map.has_key?(config.catalog, "copy_skill_asset") and
      match?({Tools.Write, _}, config.catalog["create_file"]) and ordinary?(path)
  end

  defp routine?(session, name, %{"path" => path} = args, {:ok, before})
       when name in ["apply_patch", "replace_text"] and is_binary(before) do
    edits = args["edits"] || [args]

    match?({Tools.Write, _}, session.config.catalog[name]) and ordinary?(path) and
      small_edit?(edits) and
      (2 * Enum.sum_by(edits, &byte_size(&1["old"])) <= byte_size(String.trim(before)) or
         Enum.any?(session.edits, &(&1.created and &1.path == path and &1.updated == before)))
  end

  defp routine?(%{config: config}, name, %{"path" => path}, _),
    do: Access.file_read?(config, name) and not Workspace.credential_path?(path)

  defp routine?(_, _, _, _), do: false

  # Only exact replacements with a captured preimage qualify. The workspace
  # still checks those bytes at commit and saves the normal undo receipt.
  defp small_edit?(edits) do
    length(edits) in 1..64 and
      Enum.all?(edits, &(String.trim(&1["old"]) != "" and String.trim(&1["new"]) != "")) and
      Enum.sum_by(edits, &(byte_size(&1["old"]) + byte_size(&1["new"]))) <= 8192
  end

  # Hidden metadata, credentials, startup files and project instructions
  # warrant review even on an exclusive create. Path confinement itself
  # belongs to the workspace and also applies after a human says yes.
  @protected ~w(agents.md claude.md gemini.md skill.md makefile dockerfile containerfile
                package.json mix.exs mise.toml)
  @doc false
  def ordinary?(path) do
    parts = Path.split(path)

    path != "" and Path.type(path) == :relative and not Workspace.credential_path?(path) and
      not Regex.match?(~r/[\p{Cc}\p{Cf}]/u, path) and
      Enum.all?(parts, fn part ->
        name = String.downcase(part)

        name == "." or
          (not String.starts_with?(name, ".") and name not in @protected and
             Path.extname(name) not in ~w(.sh .bash .zsh .ps1))
      end)
  end
end
