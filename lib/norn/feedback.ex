defmodule Norn.Feedback do
  @moduledoc false
  def clip(text) do
    case String.split_at(text, 2048) do
      {line, ""} -> line
      {line, _} -> line <> "\n[preview clipped]"
    end
  end

  def started(name, %{"command" => command}) when name in ["bash", "run_command"],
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
