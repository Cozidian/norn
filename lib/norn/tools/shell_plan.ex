defmodule Norn.Tools.ShellPlan do
  @moduledoc false
  alias Norn.{Access, Approval, Environment, Tools, Workspace}

  # Plan the entire input before the first effect. Bind each operation to a
  # native implementation or a specific sandbox profile before authorization.
  def plan(config, name, %{"command" => command})
      when name in ["bash", "run_command"] and is_pid(config.environment) do
    with {adapter, _} when adapter in [Tools.Bash, Tools.Shell] <- config.catalog[name],
         :auto <- Access.action(config, name),
         true <- Tools.Bash.valid?(command),
         steps when is_list(steps) and length(steps) in 1..32 <- Tools.ShellWords.parse(command),
         info = Environment.info(config.environment),
         true <- adapter != Tools.Bash or info.backend == :local do
      context = %{config: config, info: info, host: adapter == Tools.Bash}
      ops = Enum.map(steps, fn {op, words} -> {op, translate(words, context)} end)

      cond do
        Enum.all?(ops, &elem(&1, 1)) ->
          {:probe, ops}

        context.host ->
          Tools.Artifacts.copy(steps, config) || Tools.OutputDirectory.plan(steps, context) ||
            Tools.Sandbox.plan(steps, config)

        true ->
          nil
      end
    else
      _ -> nil
    end
  end

  def plan(_, _, _), do: nil

  defp translate([:document, dest, text], ctx), do: create(ctx, dest, {:text, text})

  defp translate(tokens, ctx) do
    # Bind only known path prefixes. The resulting absolute paths must
    # still satisfy the selected operation's path grant.
    tokens =
      Enum.map(tokens, fn
        {:home, suffix} when ctx.host -> System.user_home!() <> "/" <> suffix
        {:pwd, suffix} -> if(ctx.host, do: ctx.info.root, else: "/workspace") <> "/" <> suffix
        token -> token
      end)

    case Enum.split_while(tokens, &(&1 != :pipe)) do
      {words, []} ->
        simple(words, ctx)

      {words, [:pipe | rest]} ->
        with source
             when is_tuple(source) and
                    elem(source, 0) in [
                      :read,
                      :glob,
                      :locate,
                      :metadata,
                      :directory,
                      :variables,
                      :git_status,
                      :text
                    ] <- simple(words, ctx),
             filter when not is_nil(filter) <- filter(rest) do
          {:filter, source, filter}
        else
          _ -> nil
        end
    end
  end

  defp simple(tokens, ctx) do
    Tools.Inspection.plan(tokens, ctx) || literal(Tools.Inspection.read_paths(tokens, ctx), ctx)
  end

  defp filter([name]) when name in ["head", "tail"], do: {name, 10}
  defp filter([name, "-" <> n]) when name in ["head", "tail"], do: filter([name, "-n", n])

  defp filter([name, "-n", n]) when name in ["head", "tail"] and is_binary(n) do
    if Regex.match?(~r/\A\d{1,5}\z/, n), do: {name, String.to_integer(n)}
  end

  defp filter(["wc", flag]) when flag in ["-l", "-w", "-c"], do: {:count, flag, nil}
  defp filter(_), do: nil

  defp literal(tokens, ctx) do
    case Enum.split_while(tokens, &is_binary/1) do
      {words, []} ->
        command(words, ctx)

      {words, [op, dest]} when op in [:write, :append] and is_binary(dest) ->
        case command(words, ctx) do
          {:text, _} = source -> create(ctx, dest, source)
          {:read, source, :cat} -> create(ctx, dest, source)
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp command(["pwd"], _), do: :pwd
  defp command(["true"], _), do: {:text, ""}
  defp command([":"], _), do: {:text, ""}
  defp command(["touch", path], ctx), do: create(ctx, path, {:text, ""})

  defp command(["touch" | paths], ctx) when length(paths) in 2..16 do
    actions = Enum.map(paths, &create(ctx, &1, {:text, ""}))
    if Enum.all?(actions), do: {:batch, actions}
  end

  defp command(["mkdir", path], ctx), do: mkdir(ctx, path, false)
  defp command(["mkdir", "-p", path], ctx), do: mkdir(ctx, path, true)
  defp command(["cp", src, dest], ctx), do: create(ctx, dest, source(ctx, src))
  defp command(["echo", "-n" | args], _), do: {:text, Enum.join(args, " ")}

  defp command(["echo" | args], _) do
    unless String.starts_with?(List.first(args, ""), "-"),
      do: {:text, Enum.join(args, " ") <> "\n"}
  end

  defp command(["printf", format | values], _) when format in ["%s", "%s\\n"] do
    suffix = if format == "%s", do: "", else: "\n"
    {:text, Enum.map_join(if(values == [], do: [""], else: values), &(&1 <> suffix))}
  end

  defp command(["printf", format], _) do
    if not String.starts_with?(format, "-") and not String.contains?(format, "%") and
         not Regex.match?(~r/\\(?![nt])/, format) do
      {:text, format |> String.replace("\\n", "\n") |> String.replace("\\t", "\t")}
    end
  end

  defp command(["command", "-v" | names], %{host: true}) when length(names) in 1..32 do
    if Enum.all?(names, &Regex.match?(~r/\A[a-zA-Z0-9_][a-zA-Z0-9_.+\-]*\z/, &1)),
      do: {:locate, names}
  end

  defp command(["which" | names], ctx), do: command(["command", "-v" | names], ctx)

  defp command(["ls" | args], ctx) do
    {flags, paths} = Enum.split_while(args, &String.starts_with?(&1, "-"))
    paths = if paths == [], do: ["."], else: paths
    files = Enum.map(paths, &relative(ctx, &1))

    if match?({Tools.Read, _}, ctx.config.catalog["list_files"]) and
         Access.action(ctx.config, "list_files") == :allow and length(files) <= 32 and
         Enum.all?(files, &(is_binary(&1) and not Workspace.credential_path?(&1))) and
         Enum.all?(flags, &Regex.match?(~r/\A-[1laAdh]+\z/, &1)) do
      {:directory, Enum.map(files, &{:workspace, &1, &1}), Enum.join(flags)}
    end
  end

  defp command(["cat", path], ctx), do: read(ctx, path, :cat)

  defp command(["cat" | paths], ctx) when length(paths) in 2..16 do
    actions = Enum.map(paths, &read(ctx, &1, :cat))
    if Enum.all?(actions), do: {:batch, actions}
  end

  defp command(words, ctx) when words in [["rg", "--files"], ["find", ".", "-type", "f"]] do
    if granted?(ctx, "glob"), do: {:glob, hd(words)}
  end

  defp command([name, "-n", pattern, path], ctx) when name in ["grep", "rg"] do
    if granted?(ctx, "search") and Regex.match?(~r/\A[\p{L}\p{N}_ ][\p{L}\p{N}_ -]*\z/u, pattern),
      do: read(ctx, path, {:grep, pattern})
  end

  defp command([name, path], ctx) when name in ["head", "tail"],
    do: read(ctx, path, {name, 10})

  defp command([name, "-n", n, path], ctx) when name in ["head", "tail"] do
    if Regex.match?(~r/\A\d{1,5}\z/, n), do: read(ctx, path, {name, String.to_integer(n)})
  end

  defp command([name, "-" <> n, path], ctx) when name in ["head", "tail"],
    do: command([name, "-n", n, path], ctx)

  defp command(["wc", flag, path], ctx) when flag in ["-l", "-c", "-w"],
    do: read(ctx, path, {:count, flag, path})

  defp command(["sed", "-n", range, path], ctx) do
    case Regex.run(~r/\A([1-9]\d{0,5}),([1-9]\d{0,5})p\z/, range) do
      [_, first, last] ->
        read(ctx, path, {:lines, String.to_integer(first), String.to_integer(last)})

      _ ->
        nil
    end
  end

  defp command(_, _), do: nil

  defp granted?(ctx, name),
    do:
      match?({Tools.Code, _}, ctx.config.catalog[name]) and
        Access.action(ctx.config, name) == :allow

  defp read(ctx, path, format) do
    if src = source(ctx, path) || Tools.Inspection.program(ctx, path), do: {:read, src, format}
  end

  defp source(ctx, path) do
    with {Tools.Read, _} <- ctx.config.catalog["read_file"],
         action when action in [:allow, :auto] <- Access.action(ctx.config, "read_file"),
         false <- Workspace.credential_path?(path) do
      case relative(ctx, path) do
        nil -> skill_asset(ctx, path)
        local -> {:file, local}
      end
    else
      _ -> nil
    end
  end

  # Only resources already exposed by the current turn's skill tool.
  defp skill_asset(%{host: true, config: config}, path) do
    with {{Tools.SkillResource, {items, _}}, _} <- config.catalog["read_skill_resource"],
         :allow <- Access.action(config, "read_skill_resource") do
      Enum.find_value(items, fn item ->
        if relative = Norn.Skills.declared_path(item, path), do: {:skill, item, relative}
      end)
    else
      _ -> nil
    end
  end

  defp skill_asset(_, _), do: nil

  defp relative(ctx, path) do
    root = if ctx.host, do: ctx.info.root, else: "/workspace"
    path = if Path.type(path) == :absolute, do: Path.relative_to(path, root), else: path

    if path != "" and Path.type(path) == :relative and ".." not in Path.split(path) and
         not String.starts_with?(path, ["-", "~"]),
       do: path
  end

  defp destination(ctx, path) do
    with {Tools.Write, _} <- ctx.config.catalog["create_file"],
         rule when rule in [:allow, :auto] <- Access.action(ctx.config, "create_file"),
         rel when is_binary(rel) <- relative(ctx, path),
         true <- Approval.ordinary?(rel),
         {:ok, file} <- Workspace.resolve(ctx.info.root, rel) do
      {rel, File.lstat(file)}
    else
      _ -> nil
    end
  end

  defp create(ctx, path, src) when not is_nil(src) do
    with {rel, {:error, :enoent}} <- destination(ctx, path),
         true <- copy_allowed?(ctx, src) do
      {:create, rel, src}
    else
      _ -> nil
    end
  end

  defp create(_, _, _), do: nil

  defp copy_allowed?(ctx, {:skill, skill, path}),
    do: path in skill.assets and Access.action(ctx.config, "copy_skill_asset") in [:allow, :auto]

  defp copy_allowed?(_, {:program, _}), do: false
  defp copy_allowed?(_, _), do: true

  defp mkdir(ctx, path, parents) do
    case destination(ctx, path) do
      {rel, {:error, :enoent}} -> {:mkdir, rel, parents}
      {rel, {:ok, %{type: :directory}}} when parents -> {:mkdir, rel, true}
      _ -> nil
    end
  end
end
