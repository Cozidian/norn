defmodule Norn.Turn do
  @moduledoc false

  # Never resolve a skill path from a prompt. Only the session's existing
  # catalog is eligible, including after a workspace fork.
  def prepare(config, opts) do
    names = Keyword.get(opts, :skills, [])
    paths = Keyword.get(opts, :files, [])
    skills = config.skills

    cond do
      not is_list(names) or not Enum.all?(names, &Map.has_key?(skills.entries, &1)) ->
        {:error, :unknown_skill}

      not is_list(paths) or length(paths) > 12 or
          not Enum.all?(paths, &(is_binary(&1) and String.valid?(&1))) ->
        {:error, :invalid_attachments}

      paths != [] and not match?({Norn.Tools.Read, _}, config.catalog["read_file"]) ->
        {:error, :workspace_required}

      true ->
        selected = %{skills | pinned: Enum.uniq(skills.pinned ++ names)}
        {:ok, Map.merge(config, %{skills: selected, files: Enum.uniq(paths)})}
    end
  end

  def reference(prompt, []), do: prompt
  def reference(prompt, paths), do: prompt <> "\n\nAttached paths: " <> JSON.encode!(paths)

  def attach(%{files: []}, prompt, _), do: prompt

  def attach(config, prompt, emit) do
    # Use the same permission gate and environment as the model's read tool.
    # Do not log attachment bodies as tool output or promote them to instructions.
    files =
      for path <- config.files do
        args = %{"path" => path}

        with :allow <- emit.({:authorize, "read_file", args}),
             {:ok, content} <-
               Norn.Tool.invoke(config.catalog, config.environment, "read_file", args) do
          %{path: path, content: content}
        else
          :deny -> throw({:halt_run, {:attachment, path, :denied}})
          {:error, reason} -> throw({:halt_run, {:attachment, path, reason}})
        end
      end

    emit.({:files_selected, config.files})
    prompt <> "\n\nAttached workspace files (JSON data):\n" <> JSON.encode!(files)
  end
end
