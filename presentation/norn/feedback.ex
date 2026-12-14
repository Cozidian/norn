defmodule Norn.Feedback do
  @moduledoc false
  @name "run_host_command"

  # Strip terminal controls, including C1 and bidi overrides, before display.
  def clean(text) do
    text
    |> String.replace_invalid()
    |> String.replace("\t", "  ")
    |> String.replace(~r/[\x00-\x09\x0B-\x1F\x7F-\x9F\x{202A}-\x{202E}\x{2066}-\x{2069}]/u, "")
  end

  def approval(@name, args, key) do
    "HOST command as your user in your home directory\n" <>
      inspect(args,
        limit: :infinity,
        printable_limit: :infinity,
        pretty: false,
        charlists: :as_lists
      ) <>
      "\nType allow #{key} to approve once, or press Enter to deny. "
  end

  def approval("bash", %{"command" => command}, key) do
    "HOST Bash · your user, starting in the workspace. Can access files outside it.\n" <>
      inspect(command, printable_limit: :infinity) <>
      "\nType allow #{key} to run once. Empty Enter denies. "
  end

  def approval("start_job", %{"command" => command} = args, key) do
    "HOST Bash · background job as your user, starting in the workspace.\n" <>
      "Can access files outside it. Continues after this turn for up to #{args["timeout_ms"] || 300_000} ms.\n" <>
      inspect(command, printable_limit: :infinity) <>
      "\nType allow #{key} to start once. Empty Enter denies. "
  end

  def approval("stop_job", %{"id" => id}, _), do: "Stop background job #{inspect(id)}? [y/N] "

  def approval("start_container_job", %{"command" => command} = args, key) do
    "Isolated background job · /bin/sh in a new Podman container.\n" <>
      "Writable workspace, no network. Deadline #{args["timeout_ms"] || 300_000} ms.\n" <>
      inspect(command, printable_limit: :infinity) <>
      "\nType allow #{key} to start once. Empty Enter denies. "
  end

  def approval("create_environment", args, _) do
    "Copy workspace files (including uncommitted files) to a private temporary directory for #{inspect(args["name"])}? [y/N] "
  end

  def approval(name, args, _) when name in ["memory_write", "memory_forget"] do
    "Persistent #{name}  #{inspect(args, printable_limit: :infinity)} [y/N] "
  end

  def approval(name, args, _) when name in ["replace_text", "apply_patch", "create_file"] do
    "Review workspace change\n" <>
      clean(change(name, args)) <> "\nApply change? [y/N] "
  end

  def approval(name, args, _key),
    do: "Allow #{name} #{inspect(args, printable_limit: :infinity, limit: :infinity)}? [y/N] "

  def decision(name, key, input) when name in [@name, "bash", "start_job", "start_container_job"],
    do: if(input == "allow " <> key, do: :allow, else: :deny)

  def decision(_, _, input), do: if(input in ["Y", "y"], do: :allow, else: :deny)

  def clip(text) do
    case String.split_at(text, 2048) do
      {line, ""} -> line
      {line, _} -> line <> "\n[preview clipped]"
    end
  end

  def started(name, %{"command" => command})
      when name in ["bash", "start_job", "start_container_job", "run_command"],
      do: name <> "  " <> inspect(command, printable_limit: :infinity)

  def started("run_host_command", args),
    do: "run_host_command  " <> inspect(args, limit: :infinity, printable_limit: :infinity)

  def started("read_skill_resource", args), do: "#{args["skill"]} / #{args["path"]}"

  def started("copy_skill_asset", args),
    do: "#{args["skill"]} / #{args["path"]} → #{args["destination"]}"

  def started(name, args) when name in ["apply_patch", "replace_text", "create_file"],
    do: clip(change(name, args))

  def started(name, args),
    do: if(is_binary(args["path"]), do: name <> "  " <> args["path"], else: name)

  def change(name, %{"path" => path} = args) do
    changes =
      for edit <- args["edits"] || [args],
          {key, marker} <- [{"old", "-"}, {"new", "+"}, {"content", "+"}],
          text = edit[key],
          is_binary(text),
          line <- String.split(text, "\n"),
          do: marker <> " " <> line

    name <> "  " <> inspect(path) <> "\n" <> Enum.join(changes, "\n")
  end
end
