defmodule Norn.Doctor do
  @moduledoc false
  alias Norn.Client

  @programs [
    {"codex", "ChatGPT through Codex"},
    {"bash", "Host shell"},
    {"bwrap", "Linux sandbox for Git, tests and scripts"},
    {"prlimit", "Sandbox resource limits"},
    {"node", "Offline visual previews"},
    {"chromium", "Offline visual previews"},
    {"python3", "Background jobs and office documents"},
    {"pdftotext", "PDF text extraction"},
    {"podman", "Isolated workspaces"},
    {"docker", "Isolated workspaces"},
    {"secret-tool", "Secret Service key storage"},
    {"gcloud", "Google OAuth"}
  ]

  def run(args) do
    {args, json?} = format(args)

    with {:ok, endpoint, id} <- target(args),
         {:ok, report} <- Client.command(endpoint, id, "doctor") do
      IO.puts(if json?, do: JSON.encode!(report), else: render(report))
    else
      {:error, "not_found"} ->
        {:error, "Session is not live. Check norn sessions or use norn doctor --service."}

      {:error, "invalid_request"} ->
        {:error, :incompatible_service}

      error ->
        error
    end
  end

  defp format(args) do
    if List.last(args) == "--json", do: {Enum.drop(args, -1), true}, else: {args, false}
  end

  defp target([]), do: {:ok, :local, nil}
  defp target(["--service"]), do: {:ok, Client.service(), nil}
  defp target(["--session", id]), do: {:ok, Client.service(), id}
  defp target(_), do: {:error, "Use norn doctor [--service | --session ID] [--json]"}

  def render(d) do
    checks =
      for {name, purpose} <- @programs do
        result = if d["programs"][name], do: "found", else: "missing"
        "#{String.pad_trailing(name, 12)} #{String.pad_trailing(result, 7)}  #{purpose}"
      end

    storage =
      for name <- ~w(runtime history sessions) do
        "#{name} #{d["storage"][name]}"
      end

    [
      "Norn #{d["norn"]} · Elixir #{d["elixir"]} · OTP #{d["otp"]}",
      "Offline checks · logins, model access and container images unchecked",
      "Config · #{configuration(d["config"])}",
      if(d["container_engine"],
        do: "Default isolation · #{String.capitalize(d["container_engine"])}"
      ),
      "Storage · " <> Enum.join(storage, " · "),
      if(Enum.any?(Map.values(d["storage"]), &(&1 in ["invalid", "shared"])),
        do: "Check NORN_HOME. Use private directories accessible only to your user."
      ),
      "Optional programs on PATH",
      checks,
      session(d["session"], d["programs"])
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp configuration("unknown_profile"), do: "Check the selected profile in config.json."
  defp configuration("invalid"), do: "Check the JSON and defaults in config.json."
  defp configuration("unchecked"), do: "Skipped a linked, non-regular or large config.json."
  defp configuration(value), do: value

  defp session(nil, _), do: "Use /doctor in a conversation for its grants and skills."

  defp session(s, programs) do
    g = s["grants"]
    shell = if s["workspace"] in ["podman", "docker"], do: "run_command", else: "bash"
    jobs = if shell == "run_command", do: "start_container_job", else: "start_job"

    [
      "Session · #{s["mode"]} · #{s["workspace"] || "no workspace"} · #{if s["persistent"], do: "journaled", else: "ephemeral"}",
      if(s["container"], do: "Worker · #{s["container"]}"),
      "Approvals · #{if s["auto"], do: "Auto", else: "Ask"} · #{s["remembered"] || 0} remembered",
      "Skills · #{s["skills"]} indexed · automatic selection #{on(s["automatic_skills"])} · memory #{on(s["memory"])}",
      "Text · read #{grant(g, "read_file")} · create #{grant(g, "create_file")} · patch #{grant(g, "apply_patch")} · replace #{grant(g, "replace_text")}",
      "Commands · #{shell} #{grant(g, shell)} · jobs #{grant(g, jobs)}",
      "Documents · read #{grant(g, "read_document")} · create #{grant(g, "create_document")}",
      if(s["codex"] and not programs["codex"],
        do: "Make codex available on the runtime PATH and restart Norn."
      ),
      if(s["skills"] == 0,
        do: "No indexed skills. Check norn skills list and whether --no-skills was set."
      ),
      if(g[jobs] == "ask" and not programs["python3"],
        do: "Background jobs need Python 3 on the runtime PATH."
      ),
      if(g["read_document"] in ["allow", "ask"] and not programs["pdftotext"],
        do: "PDF text extraction needs pdftotext from Poppler."
      ),
      guidance(s["workspace"], g)
    ]
  end

  defp on(true), do: "on"
  defp on(_), do: "off"
  defp grant(grants, name), do: Map.get(grants, name, "off")

  defp guidance(nil, _), do: "Use /workspace DIR to open a project and choose permissions."

  defp guidance(_, g) do
    cond do
      Enum.any?(g, fn {_, value} -> value == "deny" end) ->
        "Use /tools to review denials. Changing modes keeps explicit denials."

      g["create_file"] == nil ->
        "For edits, review /permissions and select Agent or Isolated."

      true ->
        "Use /tools for all grants. Ask requires your approval."
    end
  end
end
