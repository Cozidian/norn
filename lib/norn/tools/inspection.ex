defmodule Norn.Tools.Inspection do
  @moduledoc false
  alias Norn.{Access, Tools, Workspace}

  # Explicit, non-secret desktop settings. Expansion is only available as
  # data for printf or metadata lookup, never as a program, flag or redirect.
  @defaults %{
    "variables" =>
      ~w(LANG TERM XDG_CURRENT_DESKTOP XDG_SESSION_TYPE OMARCHY_GAME_VIBES_STUDIO OMARCHY_PATH),
    "roots" => ~w(~/Games/vibes ~/.local/share/omarchy /usr/share)
  }
  @git_flags ~w(-s -sb -b --short --branch --porcelain --porcelain=v1 --porcelain=v2 -uno --untracked-files=no)

  def configure(nil), do: configure(@defaults)

  def configure(%{"variables" => variables, "roots" => roots} = policy)
      when map_size(policy) == 2 and is_list(variables) and length(variables) <= 64 and
             is_list(roots) and length(roots) <= 32 do
    if Enum.all?(
         variables,
         &(is_binary(&1) and String.valid?(&1) and
             Regex.match?(~r/\A[A-Z_][A-Z0-9_]{0,127}\z/, &1))
       ) and
         Enum.all?(
           roots,
           &(is_binary(&1) and String.valid?(&1) and String.starts_with?(&1, ["/", "~/"]) and
               not String.contains?(&1, <<0>>) and Path.expand(&1) != "/")
         ) do
      {:ok, %{"variables" => variables, "roots" => Enum.map(roots, &Path.expand/1)}}
    else
      {:error, :invalid_inspection}
    end
  end

  def configure(_), do: {:error, :invalid_inspection}

  def plan(["printf", format | fields], %{host: true, config: config})
      when is_binary(format) and length(fields) in 1..32 do
    parts = String.split(format, "%s")
    values = Enum.map(fields, &value(&1, config.inspection))

    if length(parts) == length(fields) + 1 and Enum.all?(values, &is_binary/1) and
         not String.starts_with?(format, "-") and
         Enum.all?(parts, &(not Regex.match?(~r/%|\\(?![nt])/, &1))) do
      text =
        Enum.zip_with(parts, values ++ [""], fn part, data ->
          literal = part |> String.replace("\\n", "\n") |> String.replace("\\t", "\t")
          literal <> data
        end)

      {:text, Enum.join(text)}
    end
  end

  def plan(["ls" | args], %{host: true, config: config, info: info}) do
    {flags, paths} = Enum.split_while(args, &(is_binary(&1) and String.starts_with?(&1, "-")))

    if length(paths) in 1..32 and String.contains?(Enum.join(flags), "d") and
         Enum.all?(flags, &Regex.match?(~r/\A-[1laAdh]+\z/, &1)) and list?(config) do
      entries = Enum.map(paths, &target(&1, info.root, config.inspection))
      if Enum.all?(entries), do: {:metadata, entries, Enum.join(flags)}
    end
  end

  def plan(["git", "status" | flags], %{host: true, config: config}) do
    if length(flags) <= 4 and Enum.all?(flags, &(&1 in @git_flags)) and
         list?(config) and readable?(config), do: {:git_status, flags}
  end

  def plan(_, _), do: nil

  defp list?(config),
    do:
      match?({Tools.Read, _}, config.catalog["list_files"]) and
        Access.action(config, "list_files") == :allow

  defp readable?(config),
    do:
      match?({Tools.Read, _}, config.catalog["read_file"]) and
        Access.action(config, "read_file") == :auto

  defp value({:variable, key, nil}, policy) do
    text = if key in policy["variables"], do: System.get_env(key, "")

    if is_binary(text) and byte_size(text) <= 1024 and String.valid?(text) and
         not String.match?(text, ~r/[\p{Cc}\p{Cf}]/u),
       do: text
  end

  defp value(text, _) when is_binary(text), do: text
  defp value(_, _), do: nil

  defp target({:variable, key, suffix}, root, policy) when is_binary(suffix) do
    case value({:variable, key, nil}, policy) do
      "" -> if ".." not in Path.split(suffix), do: {:unset, key}
      "/" <> _ = base -> target(base <> "/" <> suffix, root, policy)
      _ -> nil
    end
  end

  defp target(path, root, policy) when is_binary(path) do
    roots = [root | policy["roots"]]

    if ".." not in Path.split(path) and not Workspace.credential_path?(path) and
         not String.starts_with?(path, ["~", "-"]) and path != "" do
      absolute = Path.expand(path, root)

      Enum.find_value(roots, fn base ->
        if absolute == base or String.starts_with?(absolute, base <> "/") do
          # Check even the external root for symlinks. No directory traversal
          # or file content is returned for paths outside the workspace.
          if base == root,
            do: {root, Path.relative_to(absolute, root), path},
            else: {"/", Path.relative_to(absolute, "/"), path}
        end
      end)
    end
  end

  defp target(_, _, _), do: nil

  def metadata(entries, flags) do
    results = Enum.map(entries, &stat(&1, flags))
    text = Enum.map_join(results, &elem(&1, 1))

    if Enum.all?(results, &(elem(&1, 0) == :ok)),
      do: {:ok, text},
      else: {:error, {:inspection, text}}
  end

  defp stat({:unset, key}, _), do: {:error, "#{key} is unset\n"}

  defp stat({base, rel, display}, flags) do
    with {:ok, file} <- Workspace.resolve(base, rel),
         {:ok, stat} <- File.lstat(file) do
      mode = Integer.to_string(Bitwise.band(stat.mode, 0o777), 8)

      details =
        if String.contains?(flags, "l"), do: "#{stat.type} #{mode} #{stat.size} ", else: ""

      {:ok, details <> display <> "\n"}
    else
      {:error, reason} -> {:error, "#{display} · #{reason}\n"}
    end
  end
end
