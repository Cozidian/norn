defmodule Norn.Tools.Inspection do
  @moduledoc false
  alias Norn.{Access, Tools, Workspace}

  # Capabilities are independent. A metadata root never implicitly grants
  # directory enumeration or access to file contents.
  @defaults %{
    "variables" =>
      ~w(LANG TERM XDG_CURRENT_DESKTOP XDG_SESSION_TYPE OMARCHY_GAME_VIBES_STUDIO OMARCHY_PATH),
    "roots" => ~w(~/Games/vibes ~/.local/share/omarchy /usr/share /usr/bin),
    "list_roots" => ~w(~/Games/vibes /usr/share /usr/bin),
    "program_roots" => ~w(/usr/share /usr/bin),
    "directory_roots" => ~w(~/Games/vibes)
  }
  @git_flags ~w(-s -sb -b --short --branch --porcelain --porcelain=v1 --porcelain=v2 -uno --untracked-files=no)

  def configure(nil), do: configure(@defaults)

  def configure(%{"variables" => variables, "roots" => _} = policy)
      when is_list(variables) and length(variables) <= 64 do
    scopes = ~w(roots list_roots program_roots directory_roots)

    if Map.keys(policy) -- Map.keys(@defaults) == [] and
         Enum.all?(
           variables,
           &(is_binary(&1) and String.valid?(&1) and
               Regex.match?(~r/\A[A-Z_][A-Z0-9_]{0,127}\z/, &1))
         ) and
         Enum.all?(scopes, &valid_roots?(Map.get(policy, &1, []))) do
      {:ok,
       Enum.reduce(scopes, policy, fn key, acc ->
         Map.put(acc, key, Enum.map(Map.get(policy, key, []), &Path.expand/1))
       end)}
    else
      {:error, :invalid_inspection}
    end
  end

  def configure(_), do: {:error, :invalid_inspection}

  defp valid_roots?(roots) do
    is_list(roots) and length(roots) <= 32 and
      Enum.all?(
        roots,
        &(is_binary(&1) and String.valid?(&1) and String.starts_with?(&1, ["/", "~/"]) and
            not String.contains?(&1, <<0>>) and Path.expand(&1) != "/")
      )
  end

  def plan(["printenv" | keys], %{host: true, config: config}) when length(keys) in 1..32 do
    if Enum.all?(keys, &(&1 in config.inspection["variables"])) do
      values = Enum.map(keys, &public_value/1)
      if Enum.all?(values, &(&1 != :invalid)), do: {:variables, Enum.zip(keys, values)}
    end
  end

  def plan(["echo" | fields], %{host: true, config: config}) when length(fields) in 1..32 do
    if Enum.any?(fields, &match?({:variable, _, nil}, &1)) do
      values = Enum.map(fields, &value(&1, config.inspection))

      if Enum.all?(values, &is_binary/1) and not String.starts_with?(hd(values), "-"),
        do: {:text, Enum.join(values, " ") <> "\n"}
    end
  end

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

    if length(paths) in 1..32 and
         Enum.all?(flags, &Regex.match?(~r/\A-[1laAdh]+\z/, &1)) and list?(config) do
      flags = Enum.join(flags)
      metadata = String.contains?(flags, "d")
      key = if metadata, do: "roots", else: "list_roots"
      entries = Enum.map(paths, &target(&1, info.root, config.inspection, key))

      if Enum.all?(entries) do
        if metadata, do: {:metadata, entries, flags}, else: {:directory, entries, flags}
      end
    end
  end

  def plan(["test", flag, path], %{host: true, config: config, info: info})
      when flag in ~w(-e -f -d) do
    with true <- list?(config),
         target when not is_nil(target) <- target(path, info.root, config.inspection, "roots") do
      {:exists, target, flag}
    else
      _ -> nil
    end
  end

  def plan(["git", "status" | flags], %{host: true, config: config}) do
    if length(flags) <= 4 and Enum.all?(flags, &(&1 in @git_flags)) and
         list?(config) and readable?(config), do: {:git_status, flags}
  end

  def plan(_, _), do: nil

  def program(%{host: true, config: config}, path) do
    if readable?(config),
      do: Tools.Program.plan(path, get_in(config, [:inspection, "program_roots"]))
  end

  def program(_, _), do: nil

  # Expand a granted prefix as data only in a file argument. The read
  # planner still checks the resulting absolute path against its own grants.
  def read_paths([name | args] = tokens, %{host: true, config: config})
      when name in ~w(cat head tail sed grep rg wc) do
    case Enum.all?(Enum.drop(args, -1), &is_binary/1) && List.last(args) do
      {:variable, key, suffix} when is_binary(suffix) ->
        case value({:variable, key, nil}, config.inspection) do
          "/" <> _ = base -> List.replace_at(tokens, -1, base <> "/" <> suffix)
          _ -> tokens
        end

      _ ->
        tokens
    end
  end

  def read_paths(tokens, _), do: tokens

  defp list?(config),
    do:
      match?({Tools.Read, _}, config.catalog["list_files"]) and
        Access.action(config, "list_files") == :allow

  defp readable?(config),
    do:
      match?({Tools.Read, _}, config.catalog["read_file"]) and
        Access.action(config, "read_file") == :auto

  defp value({:variable, key, nil}, policy) do
    if key in policy["variables"] do
      case public_value(key) do
        :invalid -> nil
        nil -> ""
        value -> value
      end
    end
  end

  defp value(text, _) when is_binary(text), do: text
  defp value(_, _), do: nil

  defp public_value(key) do
    text = System.get_env(key)

    if is_nil(text) or
         (byte_size(text) <= 1024 and String.valid?(text) and
            not String.match?(text, ~r/[\p{Cc}\p{Cf}]/u)), do: text, else: :invalid
  end

  defp target({:variable, key, suffix}, root, policy, grant) when is_binary(suffix) do
    case value({:variable, key, nil}, policy) do
      "" -> if ".." not in Path.split(suffix), do: {:unset, key}
      "/" <> _ = base -> target(base <> "/" <> suffix, root, policy, grant)
      _ -> nil
    end
  end

  defp target(path, root, policy, grant) when is_binary(path) do
    roots = [root | policy[grant]]

    if ".." not in Path.split(path) and not Workspace.credential_path?(path) and
         not String.starts_with?(path, ["~", "-"]) and path != "" do
      absolute = Path.expand(path, root)

      Enum.find_value(roots, fn base ->
        if absolute == base or String.starts_with?(absolute, base <> "/") do
          # Check even the external root for symlinks.
          if base == root,
            do: {root, Path.relative_to(absolute, root), path},
            else: {"/", Path.relative_to(absolute, "/"), path}
        end
      end)
    end
  end

  defp target(_, _, _, _), do: nil

  def metadata(entries, flags) do
    results = Enum.map(entries, &stat(&1, flags))
    summarize(results, 2)
  end

  def directory(entries, flags, env) do
    results =
      Enum.map(entries, fn
        {:unset, key} ->
          {:absent, "#{key} · unset\n"}

        {base, rel, display} = entry ->
          args = %{"path" => rel, "flags" => flags}

          result =
            if base == "/",
              do: Workspace.execute("/", "ls", args),
              else: Norn.Environment.execute(env, "ls", args)

          case result do
            {:ok, text} -> {:ok, text}
            {:error, :symlink} when is_binary(base) -> stat(entry, flags)
            {:error, reason} -> issue(display, reason)
          end
      end)

    summarize(results, 2)
  end

  def variables(pairs) do
    results =
      Enum.map(pairs, fn
        {key, nil} -> {:absent, "#{key} · unset\n"}
        {_, value} -> {:ok, value <> "\n"}
      end)

    summarize(results, 1)
  end

  def exists({:unset, name}, _), do: {:absent, 1, "#{name} · unset\n"}

  def exists({base, rel, display}, flag) do
    with {:ok, file} <- Workspace.resolve(base, rel),
         {:ok, stat} <- File.lstat(file) do
      if flag == "-e" or (flag == "-d" and stat.type == :directory) or
           (flag == "-f" and stat.type == :regular),
         do: {:ok, ""},
         else: {:absent, 1, "#{display} · no match\n"}
    else
      {:error, :enoent} -> {:absent, 1, "#{display} · not found\n"}
      error -> error
    end
  end

  defp summarize(results, code) do
    text = Enum.map_join(results, &elem(&1, 1))

    cond do
      Enum.any?(results, &match?({:error, _}, &1)) -> {:error, {:inspection, text}}
      Enum.any?(results, &match?({:absent, _}, &1)) -> {:absent, code, text}
      true -> {:ok, text}
    end
  end

  defp issue(path, :enoent), do: {:absent, "#{path} · not found\n"}
  defp issue(path, reason), do: {:error, "#{path} · #{Norn.Protocol.error(reason)}\n"}
  defp stat({:unset, key}, _), do: {:absent, "#{key} · unset\n"}

  defp stat({base, rel, display}, flags) do
    # ls -l describes the link itself. Resolve every parent first, then
    # lstat only the last component without opening or following the link.
    with {:ok, dir} <- Workspace.resolve(base, Path.dirname(rel)),
         {:ok, stat} <- File.lstat(Path.join(dir, Path.basename(rel))) do
      mode = Integer.to_string(Bitwise.band(stat.mode, 0o777), 8)

      details =
        if String.contains?(flags, "l"), do: "#{stat.type} #{mode} #{stat.size} ", else: ""

      {:ok, details <> display <> "\n"}
    else
      {:error, reason} -> issue(display, reason)
    end
  end
end
