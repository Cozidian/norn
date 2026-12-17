defmodule Norn.Options do
  @moduledoc "Build a session from explicitly selected configuration and capabilities."
  alias Norn.Tools

  @profiles %{
    "developer" => %{
      "system" => "Inspect the relevant code and verify changes. State what was tested.",
      "code" => true
    },
    "writer" => %{
      "system" =>
        "Write for the intended audience. Identify unsupported claims and check the final artifact.",
      "documents" => true
    },
    "analyst" => %{
      "system" =>
        "Identify the data sources and assumptions. Check calculations and flag missing values.",
      "documents" => true
    }
  }
  @keys ~w(name provider model context_bytes max_steps max_tokens max_cost timeout idle_timeout)a

  def config(flags) do
    file = Path.join(Norn.Journal.root(), "config.json")

    with {:ok, config} <- read_json(file, %{}),
         true <- is_map(config) do
      selected = flags["profile"] || config["profile"]

      profile =
        if selected, do: get_in(config, ["profiles", selected]) || @profiles[selected], else: %{}

      if is_map(profile) do
        opts = (config["defaults"] || %{}) |> Map.merge(profile) |> Map.merge(flags)
        with {:ok, _} <- engine(opts), do: {:ok, client_paths(opts)}
      else
        {:error, :unknown_profile}
      end
    else
      _ -> {:error, :invalid_config}
    end
  rescue
    _ -> {:error, :invalid_config}
  end

  # The service may have started in a completely different directory.
  # Resolve defaults and profiles on the launching client, as for CLI flags.
  # File attachments remain relative to the chosen workspace.
  defp client_paths(opts) do
    opts =
      if opts["project_skills"], do: Map.put_new(opts, "project_root", File.cwd!()), else: opts

    Map.new(opts, fn
      {key, path} when key in ~w(workspace project_root mcp image resume) and is_binary(path) ->
        {key, Path.expand(path)}

      {"skill_dirs", paths} when is_list(paths) ->
        {"skill_dirs", Enum.map(paths, &Path.expand/1)}

      {"skill", skills} when not is_nil(skills) ->
        {"skill", Enum.map(List.wrap(skills), &skill_path/1)}

      option ->
        option
    end)
  end

  defp skill_path(value) do
    if String.contains?(value, "/") or String.ends_with?(value, ".md"),
      do: Path.expand(value),
      else: value
  end

  defp read_json(file, default) do
    case File.read(file) do
      {:ok, bytes} -> JSON.decode(bytes)
      {:error, :enoent} when not is_nil(default) -> {:ok, default}
      _ -> {:error, :invalid_config}
    end
  end

  def open(flags, store, id \\ nil) do
    with {:ok, opts, owned} <- build(flags, store) do
      result =
        cond do
          id -> Norn.recover(id, Keyword.delete(opts, :system))
          flags["resume"] -> Norn.resume(flags["resume"], Keyword.delete(opts, :system))
          true -> Norn.session(opts)
        end

      if match?({:error, _}, result) && owned, do: Norn.Environment.close_if_unused(owned)
      result
    end
  end

  # A preference selects an engine only when isolation is requested.
  # --podman and --docker also request a container for a custom tool set.
  def engine(%{"podman" => true, "docker" => true}), do: {:error, :conflicting_engines}
  def engine(%{"podman" => true}), do: {:ok, :podman}
  def engine(%{"docker" => true}), do: {:ok, :docker}

  def engine(flags),
    do: Norn.Environment.Container.engine(Map.get(flags, "container_engine", "podman"))

  def default_engine do
    with {:ok, flags} <- config(%{}), do: engine(flags)
  end

  def build(flags, store) do
    isolated = flags["mode"] == "isolated" || flags["podman"] || flags["docker"]

    with {:ok, engine} <- engine(flags),
         flags = Map.put(flags, :container, if(isolated, do: engine)),
         :ok <- check(flags),
         {:ok, skills} <- Norn.Skills.configure(flags),
         {:ok, system} <- instructions(flags, skills),
         {:ok, host} <- Tools.Host.configure(flags["host_command"]),
         {:ok, image} <- Norn.Image.load(flags["image"]),
         {:ok, mcp} <- external(flags["mcp"]),
         {:ok, policy} <- policy(flags, mcp),
         {:ok, env, owned} <- environment(flags) do
      tools =
        for {enable, mod} <- [
              {env, Tools.Read},
              {env && flags["code"] != false, Tools.Code},
              {flags["write"], Tools.Write},
              {flags["shell"], Tools.Shell},
              {flags["documents"] && env, Tools.Documents},
              {flags["documents"] && flags["write"], Tools.CreateDocument}
            ],
            enable,
            do: mod

      selected = for k <- @keys, value = flags[to_string(k)], do: {k, value}

      children =
        if flags["delegate"], do: [{Tools.Delegate, Keyword.delete(selected, :name)}], else: []

      opts =
        [
          tools: tools ++ mcp ++ children ++ host,
          skills: skills,
          environment: env,
          container_engine: engine,
          policy: policy,
          auto: Map.get(flags, "auto", true) and flags["approve"] != true,
          reviewer: Map.get(flags, "reviewer", :auto),
          inspection: flags["inspection"],
          review_timeout: Map.get(flags, "review_timeout", 15_000),
          store: store,
          system: system,
          stream: flags["stream"],
          managed_environment: flags[:managed_environment],
          image: image
        ] ++ selected

      opts =
        case Map.fetch(flags, "review_mode") do
          {:ok, mode} -> Keyword.put(opts, :review_mode, mode)
          :error -> opts
        end

      case Norn.Access.configure(opts, flags["mode"], flags["memory"]) do
        {:ok, opts} ->
          {:ok, opts, owned}

        {:error, _} = error ->
          if owned, do: Norn.Environment.close_if_unused(owned)
          error
      end
    end
  end

  defp check(f) do
    cond do
      not is_boolean(Map.get(f, "auto", true)) or not is_boolean(Map.get(f, "approve", false)) ->
        {:error, :invalid_auto}

      f["auto"] == true and f["approve"] == true ->
        {:error, :conflicting_approval_modes}

      f["ephemeral"] && f["memory"] ->
        {:error, :ephemeral_memory}

      f["mode"] == "chat" &&
          (f["workspace"] || f["share"] || f["memory"] || f["host_command"] || f["mcp"]) ->
        {:error, :chat_has_no_tools}

      f["mode"] in ["read", "chat"] &&
          (f["write"] || f["shell"] || f["host_command"] || f["mcp"] || f["delegate"]) ->
        {:error, :incompatible_mode}

      f["mode"] == "isolated" && (f["mcp"] || f["delegate"]) ->
        {:error, :incompatible_mode}

      f["host_command"] && (f[:container] || f["share"]) ->
        {:error, :host_requires_local_session}

      f["workspace"] && f["share"] ->
        {:error, :choose_workspace_or_share}

      f["shell"] && !f[:container] ->
        {:error, :podman_required}

      f["documents"] && f[:container] ->
        {:error, :local_documents_only}

      (f[:container] || f["write"] || f["instructions"]) && !(f["workspace"] || f["share"]) ->
        {:error, :workspace_required}

      f["instructions"] && !f["workspace"] ->
        {:error, :explicit_workspace_required}

      true ->
        :ok
    end
  end

  defp environment(%{"share" => id} = flags) do
    with %{environment: env} when is_pid(env) <- Norn.info(id, history: :none),
         %{backend: backend} <- Norn.Environment.info(env) do
      if (flags[:container] && backend != flags[:container]) ||
           (flags["documents"] && backend != :local),
         do: {:error, :backend_mismatch},
         else: {:ok, env, nil}
    else
      _ -> {:error, :no_environment}
    end
  end

  defp environment(%{"workspace" => path} = flags) do
    backend = flags[:container] || :local

    with {:ok, env, created} <-
           Norn.Environment.acquire(path, backend,
             create: flags["create_workspace"] == true,
             reuse: flags[:reuse_workspace] == true
           ) do
      {:ok, env, if(created, do: env)}
    end
  end

  defp environment(_), do: {:ok, nil, nil}

  defp instructions(flags, skills) do
    project = if flags["instructions"], do: Path.join(flags["workspace"], "AGENTS.md")

    with {:ok, project} <- text(project) do
      result =
        [flags["system"], project | skills.plain] |> Enum.reject(&is_nil/1) |> Enum.join("\n\n")

      {:ok, if(result != "", do: result)}
    end
  end

  defp text(nil), do: {:ok, nil}

  defp text(path) do
    with {:ok, %{type: :regular, size: n}} when n <= 65536 <- File.lstat(path),
         {:ok, text} <- File.read(path),
         true <- String.valid?(text) do
      {:ok, text}
    else
      _ -> {:error, :unreadable_instructions}
    end
  end

  defp external(nil), do: {:ok, []}

  defp external(file) do
    with {:ok, argv} <- read_json(file, nil),
         {:ok, tool} <- Norn.MCP.connect(argv),
         do: {:ok, [tool]}
  end

  defp policy(flags, mcp) do
    defaults = for mod <- mcp, spec <- Norn.Tool.discover(mod), into: %{}, do: {spec.name, :ask}

    defaults =
      if flags["host_command"], do: Map.put(defaults, "run_host_command", :ask), else: defaults

    pairs =
      case flags["policy"] do
        nil -> %{}
        p when is_map(p) -> p
        text -> JSON.decode!(text)
      end

    choices = %{"allow" => :allow, "deny" => :deny, "ask" => :ask}
    entries = for {name, v} <- pairs, into: %{}, do: {name, Map.fetch!(choices, v)}

    entries =
      if entries["*"] == :deny,
        do: Map.merge(Map.new(defaults, fn {k, _} -> {k, :deny} end), entries),
        else: entries

    if is_map(pairs),
      do:
        {:ok,
         Map.merge(defaults, entries)
         |> Map.new(fn {name, action} -> {name, Tools.Host.policy(name, action)} end)},
      else: {:error, :invalid_policy}
  rescue
    _ -> {:error, :invalid_policy}
  end
end
