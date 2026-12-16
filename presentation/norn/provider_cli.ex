defmodule Norn.ProviderCLI do
  @moduledoc false
  alias Norn.{Auth, Providers, Agents.Codex}

  @help """
  mix norn providers
  mix norn models PROVIDER
  mix norn login codex [--use-existing | --device]
  mix norn login openrouter [--key]
  mix norn login openai|anthropic|google
  mix norn login google --oauth CLIENT_JSON
  mix norn logout PROVIDER [--oauth]
  mix norn quota openrouter|codex
  mix norn --provider PROVIDER --model ID [--workspace DIR] [--write]
           [--podman | --docker] [--shell] [--resume FILE]
  """

  def run(["providers"]) do
    for provider <- Providers.list() do
      IO.puts(String.pad_trailing(provider, 13) <> status(provider))
    end

    :ok
  end

  def run(["models", name]) do
    with {:ok, ids} <- Providers.models(name) do
      Enum.each(ids, &IO.puts/1)
    end
  end

  def run(["quota", name]) do
    with {:ok, limits} <- Providers.quota(name), do: IO.puts(JSON.encode!(limits))
  end

  def run(["login", "codex", "--use-existing"]) do
    with :ok <- Codex.use_existing() do
      IO.puts("Using the current Codex CLI profile, including its settings and tools.")
    end
  end

  def run(["login", "codex"]), do: codex_login(false)
  def run(["login", "codex", "--device"]), do: codex_login(true)

  def run(["login", "google", "--oauth", file]) do
    with :ok <- Norn.GoogleAuth.login(file, IO.stream()) do
      IO.puts("Set NORN_GOOGLE_PROJECT to the billing project ID to use Google OAuth.")
    end
  end

  def run(["login", "openrouter"]) do
    with :ok <- keyring("openrouter") do
      {url, verifier} = Auth.openrouter_url()
      IO.puts("Open this link and authorize Norn\n" <> url)

      with {:ok, code} <- secret("One-time code"),
           {:ok, key} <- Auth.exchange(code, verifier) do
        save("openrouter", key)
      end
    end
  end

  def run(["login", "openrouter", "--key"]), do: key_login("openrouter")

  def run(["login", provider]) when provider in ["google", "anthropic", "openai"],
    do: key_login(provider)

  def run(["logout", "codex"]) do
    profile = Codex.profile()

    with :ok <- Codex.logout() do
      if profile == :cli,
        do: IO.puts("Disconnected Norn. Your Codex CLI login is unchanged."),
        else: IO.puts("Signed out of Norn's dedicated Codex profile.")
    end
  end

  def run(["logout", "google", "--oauth"]), do: Norn.GoogleAuth.logout(IO.stream())

  def run(["logout", provider])
      when provider in ["openai", "google", "anthropic", "openrouter"] do
    with :ok <- Auth.forget(provider) do
      IO.puts(
        "Removed Norn's keyring entry. Environment variables and provider keys are unchanged."
      )
    end
  end

  def run(args) when args in [[], ["--help"], ["help"]], do: IO.puts(@help)
  def run(_), do: {:error, @help}

  defp codex_login(device?) do
    with :ok <- Codex.login(device?, &IO.puts/1),
         do: IO.puts("Signed in to Norn's dedicated Codex profile.")
  end

  defp status("ollama"), do: "local · no key required"

  defp status("codex") do
    case Codex.status(timeout: 10_000) do
      {:ok, :chatgpt} -> "ChatGPT · signed in · #{Codex.profile()} profile"
      {:error, reason} -> "ChatGPT · #{error(reason)}"
    end
  end

  defp status("google" = name) do
    if System.get_env("NORN_GOOGLE_PROJECT"),
      do: "Google OAuth · gcloud selected",
      else: key_status(name)
  end

  defp status(name) do
    if Auth.variables(name) == [], do: "custom provider", else: key_status(name)
  end

  defp key_status(name) do
    case Auth.fetch(name) do
      {:ok, _} -> "key configured"
      {:error, _} -> "set " <> hd(Auth.variables(name)) <> " or run mix norn login " <> name
    end
  end

  defp key_login(provider) do
    with :ok <- keyring(provider),
         {:ok, key} <- secret("API key for " <> provider),
         do: save(provider, key)
  end

  defp keyring(provider) do
    cond do
      !System.find_executable("secret-tool") -> {:error, :secret_tool_required}
      Enum.any?(Auth.variables(provider), &System.get_env/1) -> {:error, :environment_key_set}
      true -> :ok
    end
  end

  defp save(provider, key) do
    with :ok <- Auth.store(provider, key), do: IO.puts("Saved #{provider} key in Secret Service.")
  end

  defp secret(label) do
    IO.write(label <> "> ")

    case password_line() do
      value when is_list(value) or is_binary(value) ->
        case String.trim(to_string(value)) do
          "" -> {:error, :empty_input}
          text -> {:ok, text}
        end

      _ ->
        {:error, :input_unavailable}
    end
  end

  # OTP's non-shell I/O server can report :enotsup even for a real TTY.
  # Address the BEAM's stdin directly. A port's own stdin is a pipe.
  defp password_line do
    case :io.get_password() do
      {:error, :enotsup} ->
        if :io.getopts()[:stdin] == false, do: IO.gets(""), else: masked_input()

      result ->
        result
    end
  end

  defp masked_input do
    input = "/proc/#{System.pid()}/fd/0"

    with stty when is_binary(stty) <- System.find_executable("stty"),
         {saved, 0} <- System.cmd(stty, ["-F", input, "-g"], stderr_to_stdout: true),
         {_, 0} <- System.cmd(stty, ["-F", input, "-echo"], stderr_to_stdout: true) do
      try do
        IO.gets("")
      after
        System.cmd(stty, ["-F", input, String.trim(saved)])
        IO.puts("")
      end
    else
      _ -> :input_unavailable
    end
  end

  def context(%{context: report, limits: limits, usage: usage, selection: model}) do
    window =
      if report do
        recap = if report.recap, do: "included", else: "none"

        "#{report.bytes} / #{report.limit || "unlimited"} bytes · last model input\n" <>
          "#{report.omitted} older messages omitted · #{report.clipped} tool results clipped · excerpts #{recap}"
      else
        "No model input yet · #{limits.context || "unlimited"} bytes available"
      end

    loop =
      if to_string(model.kind) == "agent",
        do: "Provider manages steps",
        else: "#{limits.steps} steps"

    hard = if limits.timeout, do: "#{limits.timeout} ms per turn", else: "no turn deadline"

    deadline =
      if limits[:idle_timeout], do: "#{limits.idle_timeout} ms idle · #{hard}", else: hard

    tokens = budget(usage, :total_tokens, limits.tokens)
    cost = budget(usage, :cost_usd, limits.cost)

    """
    Context · #{model.provider} / #{model.model}
    #{window}
    Norn measures message JSON. Images, replay blocks and tool schemas are separate.
    #{loop} · #{deadline}
    Session tokens   #{tokens}
    Session USD      #{cost}
    """
    |> String.trim_trailing()
  end

  defp budget(usage, key, cap) do
    count = Map.get(usage.coverage, key, 0)
    amount = Map.get(usage.totals, key, if(usage.reports == 0, do: 0, else: "unknown"))
    "#{amount} / #{cap || "uncapped"} · #{count} of #{usage.reports} reports"
  end

  def usage(%{reports: 0}), do: "No usage reports yet."

  def usage(usage) do
    fields =
      for field <- [:input_tokens, :output_tokens, :total_tokens, :cost_usd] do
        value = Map.get(usage.totals, field, "unknown")
        count = Map.get(usage.coverage, field, 0)
        "#{field}  #{value}  (#{count}/#{usage.reports} reports)"
      end

    Enum.join(fields ++ ["Limits  " <> JSON.encode!(usage.limits)], "\n")
  end

  def error({:missing_key, key}), do: "Set #{key} or use mix norn login PROVIDER."
  def error("missing_key " <> key), do: error({:missing_key, key})
  def error("connection_failed " <> provider), do: error({:connection_failed, provider})

  def error("http " <> rest) do
    case Integer.parse(rest) do
      {status, " " <> provider} -> error({:http, provider, status, nil})
      _ -> "The provider request failed."
    end
  end

  def error(:invalid_catalog),
    do: "The provider returned an invalid model list. Try another provider or retry."

  def error(:unsupported_operation), do: "The provider does not offer this operation."
  def error(:pagination_limit), do: "The provider returned too many pages of models."

  def error(:environment_key_set),
    do: "An environment key already takes precedence. Unset it first."

  def error(:codex_login_required),
    do: "Run mix norn login codex or mix norn login codex --use-existing."

  def error(:cli_chatgpt_required),
    do: "The current Codex CLI profile needs a ChatGPT sign-in. Check codex login status."

  def error(:invalid_scope),
    do:
      "Codex rejected the requested permissions (invalid_scope). If your CLI already uses ChatGPT, run mix norn login codex --use-existing. For a separate profile, try mix norn login codex --device."

  def error(:login_failed),
    do:
      "Codex sign-in failed. Try mix norn login codex --device or mix norn login codex --use-existing."

  def error(:codex_not_installed), do: "Install the Codex CLI."

  def error(:codex_model_unavailable),
    do: "Codex cannot use this model. Choose another with /model or run norn models codex."

  def error(:codex_usage_limit), do: "Codex usage limit reached. Check norn quota codex."

  def error(:codex_turn_failed),
    do:
      "Codex returned no final answer. Check the model with norn models codex and your sign-in with norn providers."

  def error(:missing_model), do: "Select a model with norn tui or supply --model ID."
  def error(:runtime_unavailable), do: "Runtime unavailable. Run norn start."
  def error(:consumer_lag), do: "Event reader fell behind. Reconnect for a fresh snapshot."

  def error(:invalid_socket_path), do: "Use a shorter NORN_HOME path for the service socket."

  def error(:incompatible_service),
    do: "Restart the older Norn service with norn stop and norn start after current runs finish."

  def error(:parent_read_only), do: "Choose a writable parent to merge changes."
  def error(:busy), do: "The session is working. Queue a follow-up or wait for this turn."
  def error(:stale_run), do: "This turn has already ended. Check the active prompt."
  def error(:idle), do: "There is no active turn."
  def error(:invalid_session_name), do: "Use a session name of 1 to 80 characters on one line."

  def error(:ephemeral_history),
    do: "This session is ephemeral. Start norn resume to browse local history."

  def error(:job_limit), do: "Four jobs are active. Stop one with /jobs before starting another."
  def error(:jobs_running), do: "Stop running jobs with /jobs before changing permissions."
  def error(:job_finished), do: "This job has already ended."
  def error(:unknown_job), do: "No such job in this session. Check /jobs."
  def error(:unknown_edit), do: "This edit is no longer available. Check /changes."

  def error(:message_too_large),
    do: "Message exceeds 8 MiB. Use norn transcript ID for paged history."

  def error({:conflict, path}), do: error("conflict " <> inspect(path))
  def error("conflict " <> path), do: "File changed · kept the current version of " <> path
  def error(:job_unavailable), do: "Background jobs require Bash and Python 3 on a POSIX host."
  def error(:tool_only), do: "This action runs without a model. There is no model turn to steer."
  def error(:unknown_item), do: "That message has already left the queue."
  def error(:queue_full), do: "The queue holds 16 messages. Use /queue to review them."
  def error(:queue_too_large), do: "Shorten the message or remove another item with /queue."
  def error(:steering_in_flight), do: "Waiting for the provider to acknowledge a correction."
  def error(:steer_text_only), do: "Steering accepts text only. Use enqueue for files or skills."
  def error(:superseded_by_steering), do: "Skipped after your correction."
  def error(:stale_request), do: "Another client or a new turn has closed this request."
  def error("cancelled"), do: "Cancelled"
  def error(:invalid_mode), do: "Choose chat, read, agent or isolated."
  def error(:incompatible_mode), do: "The selected tools conflict with this permission mode."

  def error(:chat_has_no_tools),
    do: "Chat has no workspace tools or memory. Use /permissions to change modes."

  def error(:ephemeral_memory), do: "Persistent memory is disabled for ephemeral sessions."

  def error(:service_requires_journal),
    do: "Service sessions always save history. Use norn tui --ephemeral for a standalone chat."

  def error(:invalid_note), do: "Use nonempty UTF-8 text of at most 2048 bytes."

  def error(:invalid_note_key),
    do: "Use a short key with letters, digits, underscores or hyphens."

  def error(:invalid_scope_name), do: "Choose global or project."
  def error(:not_a_child), do: "Choose a direct child with /environments."

  def error(:podman_start_failed),
    do: "Could not start Podman. Build the local worker image as described in RUNTIME.md."

  def error(:docker_start_failed),
    do:
      "Could not start Docker. Check docker info and build localhost/norn-worker:dev with docker build -f Containerfile -t localhost/norn-worker:dev ."

  def error(:docker_not_installed), do: "Docker is missing. Install Docker or select Podman."

  def error(:local_docker_required),
    do: "Choose a local Docker context with a Linux Unix socket or select Podman."

  def error(:podman_not_installed), do: "Podman is missing. Install Podman or select Docker."
  def error(:invalid_container_engine), do: "Choose docker or podman as the container engine."
  def error(:conflicting_engines), do: "Select only one container engine."

  def error(:podman_required),
    do: "Choose a Docker or Podman workspace to use the container shell."

  def error(:backend_mismatch), do: "The shared workspace uses a different engine."

  def error(:workspace_required), do: "Start with --workspace DIR to grant workspace access."
  def error(:invalid_attachments), do: "Attach at most 12 text files per turn."
  def error({:attachment, path, :denied}), do: "Could not attach #{inspect(path)} (read denied)."

  def error({:attachment, path, reason}),
    do: "Could not attach #{inspect(path)} (#{error(reason)})."

  def error(:not_text), do: "UTF-8 text required"
  def error(:too_large), do: "file exceeds 256 KiB"
  def error(:denied), do: "Permission denied."
  def error(:preview_unavailable), do: "Context requires unrestricted read access to this file."
  def error(:no_change), do: "The proposed edit leaves the file unchanged."
  def error(:text_not_found), do: "The expected text was absent. Read the file again."
  def error(:ambiguous_match), do: "Several passages match. Include more surrounding text."
  def error(:unknown_skill), do: "Unknown skill. Use /skills to see available names."
  def error(:unknown_tool), do: "Tool unavailable. Check /tools and /permissions."

  def error(:invalid_tool),
    do: "Check the tool's name, description, argument schema and call callback."

  def error(:invalid_provider),
    do: "The configured provider needs a chat, streaming or agent callback."

  def error(:invalid_prompt), do: "The prompt must be valid UTF-8 text."
  def error(:invalid_system_prompt), do: "Instructions must be valid UTF-8 text."

  def error(:invalid_tool_result),
    do: "The tool did not return valid UTF-8 text. Check its effects before retrying."

  def error(:invalid_response),
    do: "The provider returned an invalid response. Review completed actions before retrying."

  def error(:invalid_provider_response), do: error(:invalid_response)

  def error(:invalid_tool_calls),
    do: "The provider returned malformed tool calls. Review previous actions before retrying."

  def error(:empty_transcript), do: "Finish a conversation turn before copying dialogue."
  def error(:invalid_turn), do: "Choose a completed turn from /history."
  def error(:context_limit), do: "context_limit · Shorten the prompt or remove files."

  def error(:step_limit),
    do: "Step limit reached. Check /context and review completed actions before continuing."

  def error(:timeout), do: "Timed out. Check completed actions before retrying."

  def error(:codex_timeout),
    do: "Codex took too long to respond during setup. Check your sign-in and connection."

  def error(:idle_timeout),
    do:
      "No progress before the idle timeout. Check /changes and ask to continue from the current files."

  for {field, label} <- [tokens: "token", cost: "cost"] do
    def error({:budget_exhausted, unquote(field)}),
      do: unquote("Session #{label} budget reached. Check /context.")

    def error({:unreported_usage, unquote(field)}),
      do:
        unquote(
          "Provider did not report #{label} usage. Norn cannot verify the configured budget. Check /context."
        )

    def error(unquote("budget_exhausted #{field}")),
      do: error({:budget_exhausted, unquote(field)})

    def error(unquote("unreported_usage #{field}")),
      do: error({:unreported_usage, unquote(field)})
  end

  def error({:connection_failed, provider}),
    do: "Could not reach #{provider}. Check your connection or local service."

  def error(:secret_tool_required),
    do: "Install secret-tool and a Secret Service keyring, or set an environment key."

  def error(:keyring_unavailable),
    do: "Could not store the key. Check Secret Service or revoke the new key."

  def error(:unknown_provider),
    do: "Unknown provider. Choose from " <> Enum.join(Providers.list(), ", ")

  def error({:http, provider, status, _}) when status in [401, 403],
    do: "#{provider} returned HTTP #{status}. Check your login and model access."

  def error({:http, provider, 429, _}),
    do: "#{provider} returned HTTP 429. Check your quota or wait before retrying."

  def error({:http, provider, status, _}), do: "#{provider} returned HTTP #{status}."
  # Known wire errors share the same advice as the embedded runtime.
  for code <- ~w(parent_read_only busy stale_run idle unknown_item queue_full queue_too_large
                 steering_in_flight steer_text_only superseded_by_steering stale_request
                 workspace_required invalid_attachments context_limit step_limit timeout idle_timeout codex_timeout codex_login_required
                 job_limit jobs_running job_finished unknown_job unknown_edit job_unavailable tool_only message_too_large
                 invalid_container_engine conflicting_engines docker_not_installed podman_not_installed local_docker_required
                 docker_start_failed podman_start_failed podman_required backend_mismatch
                 invalid_session_name ephemeral_history service_requires_journal denied preview_unavailable no_change
                 text_not_found ambiguous_match unknown_skill unknown_tool empty_transcript invalid_turn
                 invalid_catalog unsupported_operation pagination_limit codex_not_installed
                 invalid_tool invalid_provider invalid_prompt invalid_system_prompt invalid_tool_result
                 invalid_response invalid_provider_response invalid_tool_calls
                 codex_model_unavailable codex_usage_limit codex_turn_failed)a do
    def error(unquote(Atom.to_string(code))), do: error(unquote(code))
  end

  def error(reason) when is_binary(reason), do: reason
  def error(reason), do: inspect(reason, limit: 8)
end
