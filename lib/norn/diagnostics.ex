defmodule Norn.Diagnostics do
  @moduledoc """
  Passive runtime diagnostics for clients. The report uses a fixed set of
  fields. No provider callbacks, credential stores, shell commands or
  workspace operations are needed. A session ID must already be live.
  """
  @programs ~w(codex bash python3 pdftotext podman docker secret-tool gcloud bwrap prlimit node chromium)
  @tools ~w(read_file create_file replace_text apply_patch bash run_command start_job
            start_container_job read_document create_document memory_search preview_page view_image export_file)

  def report(id \\ nil) do
    with {:ok, session} <- capabilities(id) do
      root = Norn.Journal.root()
      {status, engine} = config(Path.join(root, "config.json"))

      {:ok,
       %{
         "norn" => to_string(Application.spec(:norn, :vsn)),
         "elixir" => System.version(),
         "otp" => System.otp_release(),
         "config" => status,
         "container_engine" => engine,
         "storage" => %{
           "runtime" => directory(root),
           "history" => directory(Path.join(root, "history")),
           "sessions" => directory(Path.join(root, "sessions"))
         },
         "programs" => Map.new(@programs, &{&1, is_binary(System.find_executable(&1))}),
         "session" => session
       }}
    end
  end

  defp config(file) do
    case File.lstat(file) do
      {:error, :enoent} ->
        {"defaults", "podman"}

      {:ok, %{type: :regular, size: size}} when size <= 1_048_576 ->
        case Norn.Options.config(%{}) do
          {:ok, opts} ->
            {:ok, engine} = Norn.Options.engine(opts)
            {"loaded", to_string(engine)}

          {:error, :unknown_profile} ->
            {"unknown_profile", nil}

          _ ->
            {"invalid", nil}
        end

      {:ok, _} ->
        {"unchecked", nil}

      _ ->
        {"unreadable", nil}
    end
  end

  defp directory(path) do
    case File.lstat(path) do
      {:error, :enoent} ->
        "absent"

      {:ok, %{type: :directory, mode: mode}} ->
        if Bitwise.band(mode, 0o077) == 0, do: "private", else: "shared"

      _ ->
        "invalid"
    end
  end

  defp capabilities(nil), do: {:ok, nil}

  defp capabilities(id) do
    with %{} = s <- Norn.info(id, history: :none) do
      environment = if s.environment, do: Norn.Environment.info(s.environment)
      workspace = if environment, do: to_string(environment.backend)

      grants =
        for {name, choice} <- Map.take(s.permissions, @tools),
            into: %{},
            do: {name, to_string(choice)}

      {:ok,
       %{
         "workspace" => workspace,
         "container" => environment && environment[:container],
         "mode" => s.mode || "custom",
         "auto" => s.auto,
         "remembered" => Enum.sum(Map.values(s.remembered)),
         "skills" => length(s.skill_index.entries),
         "automatic_skills" => s.skill_index.automatic,
         "memory" => s.memory == true,
         "persistent" => s.persistent,
         "codex" => s.selection.provider == "codex",
         "grants" => grants
       }}
    end
  end
end
