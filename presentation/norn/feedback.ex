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
    review(name, args, key, target) <>
      "\n[y] Yes once    [N] No    [a] Always allow this exact request for this session\nChoose [N] "
  end

  def review(name, args), do: clean(describe(name, args))

  # Keep the original approval event shape for SDK clients. Match the live
  # ticket before showing the more restrictive execution profile.
  def review("bash", %{"command" => cmd} = args, key, {endpoint, id}) do
    case Norn.Client.command(endpoint, id, "info", %{"history" => "none"}) do
      {:ok, %{approval: %{id: ^key, scope: scope, reason: reason}}}
      when scope in [
             :disposable_copy,
             "disposable_copy",
             :isolated_query,
             "isolated_query",
             :output_directory,
             "output_directory"
           ] ->
        clean(
          scope_label(to_string(scope)) <> "\n" <> explanation(to_string(reason)) <> script(cmd)
        )

      _ ->
        review("bash", args)
    end
  end

  def review(name, args, _, _), do: review(name, args)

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

  defp describe(@name, args) do
    "HOST command · runs as you in your home directory\n" <>
      inspect(args, limit: :infinity, printable_limit: :infinity, charlists: :as_lists)
  end

  defp describe("bash", %{"command" => command}) do
    "HOST Bash · runs as you and can access files outside the workspace\n" <> script(command)
  end

  defp describe("start_job", %{"command" => command} = args) do
    "HOST Bash · background job with access outside the workspace\n" <>
      "Runs as you for up to #{args["timeout_ms"] || 300_000} ms, even after this turn.\n" <>
      script(command)
  end

  defp describe("run_command", %{"command" => command}) do
    "Podman shell · can modify or delete workspace files\n" <> script(command)
  end

  defp describe("start_container_job", %{"command" => command} = args) do
    "Podman background job · writable workspace, no network\n" <>
      "Runs for up to #{args["timeout_ms"] || 300_000} ms.\n" <> script(command)
  end

  defp describe("stop_job", %{"id" => id}), do: "Stop background job #{inspect(id)}"

  defp describe("create_environment", args) do
    "Copy workspace files, including uncommitted work, to a private temporary directory for #{inspect(args["name"])}"
  end

  defp describe(name, args) when name in ["memory_write", "memory_forget"],
    do: "Persistent #{name}  #{inspect(args, printable_limit: :infinity)}"

  defp describe(name, args) when name in ["replace_text", "apply_patch", "create_file"],
    do: "Review workspace change\n" <> change(name, args)

  defp describe(name, args),
    do: "#{name}  #{inspect(args, printable_limit: :infinity, limit: :infinity)}"

  # Keep newlines and shell quoting readable. Expose control characters
  # instead of letting them move the cursor or conceal part of a command.
  defp script(command) do
    command
    |> String.replace(~r/[\p{Cc}\p{Cf}]/u, fn
      "\n" -> "\n"
      <<cp::utf8>> -> "\\u{" <> Integer.to_string(cp, 16) <> "}"
    end)
    |> String.split("\n")
    |> Enum.map_join("\n", &("  " <> &1))
  end

  def decision(_, key, "allow " <> key), do: :allow

  def decision(_, _, input) when is_binary(input) do
    case String.downcase(input) do
      yes when yes in ["y", "yes"] -> :allow
      always when always in ["a", "always", "always allow"] -> :always
      _ -> :deny
    end
  end

  def decision(_, _, _), do: :deny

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
