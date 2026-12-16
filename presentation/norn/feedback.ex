defmodule Norn.Feedback do
  @moduledoc false
  @name "run_host_command"

  def interactive? do
    opts = :io.getopts()
    opts[:stdin] == true and opts[:stdout] == true
  end

  # Strip terminal controls, including C1 and bidi overrides, before display.
  def clean(text) do
    text
    |> String.replace_invalid()
    |> String.replace("\t", "  ")
    |> String.replace(~r/[\x00-\x09\x0B-\x1F\x7F-\x9F\x{202A}-\x{202E}\x{2066}-\x{2069}]/u, "")
  end

  def approval(name, args, key, target \\ nil) do
    {text, _} = prompt(name, args, key, target)
    text
  end

  def prompt(name, args, key, target) do
    {question, folder} = ticket(name, args, key, target)
    extra = if folder, do: "\n[s] Allow the folder scope above for this session", else: ""

    {question <>
       "\n[y] Yes once    [N] No    [a] Always allow this exact request for this session" <>
       extra <> "\nChoose [N] ", folder}
  end

  def review(name, args), do: review(name, args, &fields/1)

  defp fields(args),
    do: inspect(args, limit: :infinity, printable_limit: :infinity, charlists: :as_lists)

  defp review(name, args, format) do
    case describe(name, args) do
      {:fields, title} -> clean(title <> "\n" <> format.(args))
      text -> clean(text)
    end
  end

  # Keep the original approval event shape for SDK clients. Match the live
  # ticket before showing the more restrictive execution profile.
  def review(name, args, key, target), do: elem(ticket(name, args, key, target), 0)

  def ticket(name, args, key, target, format \\ &fields/1)

  def ticket(name, args, key, {endpoint, id}, format)
      when name in ~w(bash preview_page view_image export_file) do
    case Norn.Client.command(endpoint, id, "info", %{"history" => "none"}) do
      {:ok, %{approval: %{id: ^key, name: ^name, grant: grant}}} when is_map(grant) ->
        {folder(grant) <> "\n" <> clean(format.(args)), true}

      {:ok, %{approval: %{id: ^key, scope: scope, reason: reason}}}
      when name == "bash" and
             scope in [
               :disposable_copy,
               "disposable_copy",
               :isolated_query,
               "isolated_query",
               :output_directory,
               "output_directory"
             ] ->
        {clean(
           scope_label(to_string(scope)) <>
             "\n" <> explanation(to_string(reason)) <> script(args["command"])
         ), false}

      _ ->
        {review(name, args, format), false}
    end
  end

  def ticket(name, args, _, _, format), do: {review(name, args, format), false}

  def folder(grant) do
    scope = Map.new(grant, fn {k, v} -> {to_string(k), v} end)
    clean(folder_label(scope))
  end

  defp folder_label(%{"kind" => "preview", "directory" => dir}),
    do:
      "Offline preview · sends rendered images to the model\nFolder scope · pages, static assets and images under #{inspect(dir)}"

  defp folder_label(%{"kind" => "export", "source" => source, "directory" => dir}),
    do:
      "Export text files · create or refresh unchanged session exports\nFolder scope · #{inspect(source)} → #{inspect(dir)}"

  defp scope_label("disposable_copy"),
    do: "Sandbox · temporary project copy · no network · changes discarded"

  defp scope_label("isolated_query"),
    do: "Sandbox · version or help only · no project files or network"

  defp scope_label("output_directory"),
    do: "Create directory outside workspace · persists on disk · no shell"

  defp explanation("confirmation_required"), do: ""
  defp explanation("in_scope"), do: "Observation only · reviewer recommends allowing\n"
  defp explanation("unsafe"), do: "Observation only · reviewer flagged a risk\n"
  defp explanation("out_of_scope"), do: "Observation only · reviewer flagged a task mismatch\n"
  defp explanation("uncertain"), do: "Reviewer needs your decision\n"
  defp explanation("review_timeout"), do: "Reviewer timed out · nothing has run\n"
  defp explanation(reason), do: "Review paused · " <> label(reason) <> "\n"

  def decisions(info) do
    reviewer =
      case info[:reviewer] do
        nil -> "Reviewer off"
        r -> "Reviewer · #{r.mode} · #{r.provider} #{r.model}"
      end

    rows =
      for entry <- Enum.reverse(info[:decisions] || []) do
        note =
          cond do
            entry[:recommendation] ->
              " · #{entry.mode} · #{entry.recommendation} (#{label(entry.reason)})"

            entry[:reason] && to_string(entry.reason) != "confirmation_required" ->
              " · #{label(entry.reason)}"

            true ->
              ""
          end

        "#{entry.name} · #{entry.action} · #{label(entry.scope)} · #{label(entry.source)}#{note}"
      end

    clean(Enum.join([reviewer | if(rows == [], do: ["No decisions yet"], else: rows)], "\n"))
  end

  defp label(code), do: code |> to_string() |> String.replace("_", " ")

  defp describe(@name, _), do: {:fields, "HOST command · runs as you in your home directory"}

  defp describe("bash", %{"command" => command}) do
    "HOST Bash · runs as you and can access files outside the workspace\n" <> script(command)
  end

  defp describe(name, _) when name in ["preview_page", "view_image"],
    do: {:fields, "Offline preview · sends a rendered image to the model"}

  defp describe("export_file", _),
    do: {:fields, "Export text outside the workspace · persists on disk"}

  defp describe("start_job", %{"command" => command} = args) do
    "HOST Bash · background job with access outside the workspace\n" <>
      "Runs as you for up to #{args["timeout_ms"] || 300_000} ms, even after this turn.\n" <>
      script(command)
  end

  defp describe("run_command", %{"command" => command}) do
    "Container shell · can modify or delete workspace files\n" <> script(command)
  end

  defp describe("start_container_job", %{"command" => command} = args) do
    "Container background job · writable workspace, no network\n" <>
      "Runs for up to #{args["timeout_ms"] || 300_000} ms.\n" <> script(command)
  end

  defp describe("stop_job", %{"id" => id}), do: "Stop background job #{inspect(id)}"

  defp describe("create_environment", args) do
    "Copy workspace files, including uncommitted work, to a private temporary directory for #{inspect(args["name"])}"
  end

  defp describe("memory_write", _), do: {:fields, "Save a persistent memory"}
  defp describe("memory_forget", _), do: {:fields, "Remove a persistent memory"}

  defp describe(name, args) when name in ["replace_text", "apply_patch", "create_file"],
    do: "Review workspace change\n" <> change(name, args)

  defp describe(name, _), do: {:fields, name}

  # Keep newlines and shell quoting readable. Expose control characters
  # instead of letting them move the cursor or conceal part of a command.
  defp script(command) do
    command
    |> expose_controls()
    |> String.split("\n")
    |> Enum.map_join("\n", &("  " <> &1))
  end

  defp expose_controls(text) do
    String.replace(text, ~r/[\p{Cc}\p{Cf}]/u, fn
      "\n" -> "\n"
      <<cp::utf8>> -> "\\u{" <> Integer.to_string(cp, 16) <> "}"
    end)
  end

  def decision(name, key, input, folder \\ false)
  def decision(_, key, "allow " <> key, _), do: :allow

  def decision(_, _, input, folder) when is_binary(input) do
    case String.downcase(input) do
      yes when yes in ["y", "yes"] -> :allow
      always when always in ["a", "always", "always allow"] -> :always
      scope when folder and scope in ["s", "session"] -> :grant
      _ -> :deny
    end
  end

  def decision(_, _, _, _), do: :deny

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
          line <- String.split(expose_controls(text), "\n"),
          do: marker <> " " <> line

    name <> "  " <> inspect(path) <> "\n" <> Enum.join(changes, "\n")
  end
end
