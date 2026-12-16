defmodule Norn.Approval do
  @moduledoc """
  Session approval rules. A tool is validated and granted before its
  arguments are considered. An unknown operation goes to review.
  """
  alias Norn.{Access, Tools, Workspace}

  # Keep a fixed-size fingerprint, never another copy of a command, document
  # or secret. The session owns these keys separately from inherited config.
  def key(name, args, plan) do
    target =
      case plan do
        {:sandbox, :query, spec} -> spec
        {:output_directory, path, _} -> path
        {:preview, dir, _} -> dir
        {:export, src, dst} -> {src, dst}
        _ -> nil
      end

    {name,
     :crypto.hash(
       :sha256,
       :erlang.term_to_binary({scope(name, plan), args, target}, [:deterministic])
     )}
  end

  def scope(_, {:sandbox, :query, _}), do: :isolated_query
  def scope(_, {:sandbox, _, _}), do: :disposable_copy
  def scope(_, {:output_directory, _, _}), do: :output_directory
  def scope(_, {:preview, _, _}), do: :local_preview
  def scope(_, {:export, _, _}), do: :file_export

  def scope(_, {:probe, ops}) do
    git =
      Enum.any?(ops, fn
        {_, {:git_status, _}} -> true
        {_, {:filter, {:git_status, _}, _}} -> true
        _ -> false
      end)

    if git, do: :native_and_read_only_git, else: :native
  end

  def scope(name, _) when name in ~w(bash start_job run_host_command), do: :host
  def scope(name, _) when name in ~w(run_command start_container_job), do: :container
  def scope(_, _), do: :tool

  # A directory grant is available only for native, already bound operations.
  # Exact approvals keep their original semantics, including for Bash.
  def grant(config, name, plan) do
    if Access.action(config, name) == :auto do
      case plan do
        {:preview, dir, _} ->
          %{kind: "preview", directory: dir}

        {:export, src, dst} ->
          %{kind: "export", source: Path.dirname(src), directory: Path.dirname(dst)}

        _ ->
          nil
      end
    end
  end

  def grant_key(grant), do: {grant.kind, grant}

  def check(%{config: config, remembered: remembered} = session, name, args, plan) do
    case if(critical?(name, args), do: :critical, else: Access.action(config, name)) do
      :critical ->
        {:deny, :protected_system_path}

      :deny ->
        {:deny, :policy}

      :allow ->
        {:allow, :policy}

      rule ->
        cond do
          rule == :auto and routine?(session, name, args, plan) ->
            {:allow, :auto}

          rule == :auto and match?({:sandbox, :test, _}, plan) ->
            {:allow, :sandbox}

          granted?(remembered, grant(config, name, plan)) ->
            {:allow, :session}

          MapSet.member?(remembered, key(name, args, plan)) ->
            {:allow, :always}

          rule == :auto and reviewable?(session, name, plan) ->
            :review

          true ->
            :ask
        end
    end
  end

  defp granted?(_, nil), do: false

  defp granted?(remembered, %{kind: "preview", directory: target}) do
    Enum.any?(remembered, fn
      {"preview", %{directory: dir}} -> target == dir or String.starts_with?(target, dir <> "/")
      _ -> false
    end)
  end

  defp granted?(remembered, grant), do: MapSet.member?(remembered, grant_key(grant))

  # Implicit review is for model proposals only. Direct tool invocations
  # stay offline unless the caller explicitly selected a reviewer.
  defp reviewable?(%{config: %{review: nil}}, _, _), do: false

  defp reviewable?(%{config: %{review: %{selection: :auto}}, run: %{tool: tool}}, _, _)
       when not is_nil(tool), do: false

  defp reviewable?(_, "bash", {:sandbox, kind, _}) when kind in [:script, :query], do: true
  defp reviewable?(_, "bash", {:output_directory, _, _}), do: true
  defp reviewable?(_, _, _), do: false

  # A hard stop for recognized literal removals, including background jobs.
  # Unknown shell programs still need explicit host approval.
  defp critical?(name, %{"command" => text})
       when name in ~w(bash run_command start_job start_container_job) do
    Tools.Bash.valid?(text) and
      Enum.any?(Tools.ShellWords.parse(text) || [], fn {_, words} -> removal?(words) end)
  end

  defp critical?("run_host_command", %{"program" => bin, "arguments" => args}) when is_list(args),
    do: removal?([bin | args])

  defp critical?(_, _), do: false

  defp removal?([bin | args]) when is_binary(bin) do
    case Path.basename(bin) do
      wrapper when wrapper in ~w(sudo command env) -> removal?(args)
      command when command in ~w(rm rmdir unlink) -> Enum.any?(args, &system_path?/1)
      _ -> false
    end
  end

  defp removal?(_), do: false

  defp system_path?("/" <> _ = path) do
    case Path.split(Path.expand(path)) do
      ["/"] -> true
      ["/", dir | _] -> dir in ~w(bin boot dev etc lib lib64 proc root sbin sys usr)
      _ -> false
    end
  end

  defp system_path?(_), do: false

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
      length(edits) in 1..64 and
      Enum.all?(edits, &(String.trim(&1["old"]) != "" and String.trim(&1["new"]) != "")) and
      (small_edit?(edits, before) or
         (owned?(session.edits, path, before) and
            match?(
              {:ok, updated} when byte_size(updated) <= 262_144,
              Workspace.revise(before, edits)
            )))
  end

  defp routine?(%{config: config}, name, %{"path" => path}, _),
    do: Access.file_read?(config, name) and not Workspace.credential_path?(path)

  defp routine?(_, _, _, _), do: false

  # Only exact replacements with a captured preimage qualify. The workspace
  # still checks those bytes at commit and saves the normal undo receipt.
  defp small_edit?(edits, before) do
    2 * Enum.sum_by(edits, &byte_size(&1["old"])) <= byte_size(String.trim(before)) and
      Enum.sum_by(edits, &(byte_size(&1["old"]) + byte_size(&1["new"]))) <= 8192
  end

  # Follow the undo receipts backwards. Foreign writes, missing history and
  # an evicted creation receipt all end the larger-edit allowance.
  defp owned?([], _, _), do: false
  defp owned?([%{path: path, updated: bytes, created: true} | _], path, bytes), do: true

  defp owned?([%{path: path, updated: bytes, before: prev} | rest], path, bytes),
    do: owned?(rest, path, prev)

  defp owned?([%{path: path} | _], path, _), do: false
  defp owned?([_ | rest], path, bytes), do: owned?(rest, path, bytes)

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
