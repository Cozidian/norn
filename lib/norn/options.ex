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
  @keys ~w(name provider model context_bytes max_steps max_tokens max_cost timeout)a

  def parse(args) do
    {opts, rest, bad} =
      OptionParser.parse(args,
        strict: [
          provider: :string,
          model: :string,
          workspace: :string,
          mode: :string,
          memory: :boolean,
          podman: :boolean,
          shell: :boolean,
          write: :boolean,
          session: :string,
          name: :string,
          share: :string,
          turn: :integer,
          profile: :string,
          documents: :boolean,
          code: :boolean,
          instructions: :boolean,
          skill: [:string, :keep],
          skills: :boolean,
          project_skills: :boolean,
          host_command: [:string, :keep],
          system: :string,
          mcp: :string,
          policy: :string,
          context_bytes: :integer,
          max_tokens: :integer,
          max_cost: :float,
          max_steps: :integer,
          timeout: :integer,
          image: :string,
          stream: :boolean,
          plain: :boolean,
          follow: :boolean,
          approve: :boolean,
          delegate: :boolean,
          resume: :string,
          ephemeral: :boolean
        ]
      )

    if bad != [] do
      {:error, :invalid_options}
    else
      flags =
        Map.new(Keyword.drop(opts, [:skill, :host_command]), fn {k, v} ->
          {to_string(k),
           if(k in [:workspace, :mcp, :image, :resume], do: Path.expand(v), else: v)}
        end)

      flags =
        Enum.reduce([:skill, :host_command], flags, fn key, acc ->
          values =
            for value <- Keyword.get_values(opts, key),
                do:
                  if(
                    String.contains?(value, "/") or
                      (key == :skill and String.ends_with?(value, ".md")),
                    do: Path.expand(value),
                    else: value
                  )

          if values == [], do: acc, else: Map.put(acc, to_string(key), values)
        end)

      flags =
        if flags["project_skills"], do: Map.put(flags, "project_root", File.cwd!()), else: flags

      {:ok, flags, rest}
    end
  end

  def config(flags) do
    file = Path.join(Norn.Journal.root(), "config.json")

    with {:ok, config} <- read_json(file, %{}),
         true <- is_map(config) do
      selected = flags["profile"] || config["profile"]

      profile =
        if selected, do: get_in(config, ["profiles", selected]) || @profiles[selected], else: %{}

      if is_map(profile) do
        {:ok, (config["defaults"] || %{}) |> Map.merge(profile) |> Map.merge(flags)}
      else
        {:error, :unknown_profile}
      end
    else
      _ -> {:error, :invalid_config}
    end
  rescue
    _ -> {:error, :invalid_config}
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

      if match?({:error, _}, result) && owned, do: Norn.close_environment(owned)
      result
    end
  end

  def build(flags, store) do
    flags = if flags["mode"] == "isolated", do: Map.put(flags, "podman", true), else: flags

    with :ok <- check(flags),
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
          policy: policy,
          store: store,
          system: system,
          stream: flags["stream"],
          managed_environment: flags[:managed_environment],
          image: image
        ] ++ selected

      case Norn.Access.configure(opts, flags["mode"], flags["memory"]) do
        {:ok, opts} ->
          {:ok, opts, owned}

        {:error, _} = error ->
          if owned, do: Norn.close_environment(owned)
          error
      end
    end
  end

  defp check(f) do
    cond do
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

      f["host_command"] && (f["podman"] || f["share"]) ->
        {:error, :host_requires_local_session}

      f["workspace"] && f["share"] ->
        {:error, :choose_workspace_or_share}

      f["shell"] && !f["podman"] ->
        {:error, :podman_required}

      f["documents"] && f["podman"] ->
        {:error, :local_documents_only}

      (f["podman"] || f["write"] || f["instructions"]) && !(f["workspace"] || f["share"]) ->
        {:error, :workspace_required}

      f["instructions"] && !f["workspace"] ->
        {:error, :explicit_workspace_required}

      true ->
        :ok
    end
  end

  defp environment(%{"share" => id} = flags) do
    with %{environment: env} when is_pid(env) <- Norn.info(id),
         %{backend: backend} <- Norn.Environment.info(env) do
      if (flags["podman"] && backend != :podman) || (flags["documents"] && backend == :podman),
        do: {:error, :backend_mismatch},
        else: {:ok, env, nil}
    else
      _ -> {:error, :no_environment}
    end
  end

  defp environment(%{"workspace" => path} = flags) do
    with {:ok, env} <-
           Norn.environment(path, backend: if(flags["podman"], do: :podman, else: :local)),
         do: {:ok, env, env}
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

    values = if flags["approve"], do: Map.put(defaults, "*", :ask), else: defaults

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
         Map.merge(values, entries)
         |> Map.new(fn {name, action} -> {name, Tools.Host.policy(name, action)} end)},
      else: {:error, :invalid_policy}
  rescue
    _ -> {:error, :invalid_policy}
  end
end
