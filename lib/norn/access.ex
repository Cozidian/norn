defmodule Norn.Access do
  @moduledoc "Build session grants from the selected mode. Never soften an explicit denial."
  alias Norn.Tools
  @modes ~w(chat read agent isolated)
  @always_ask ~w(bash run_host_command start_job start_container_job stop_job memory_write memory_forget create_environment)
  @writes ~w(create_file apply_patch replace_text create_document copy_skill_asset)

  def permissions(config) do
    Map.new(config.catalog, fn {name, _} -> {name, action(config, name)} end)
  end

  # Update only the memory capabilities under the session lock. Never
  # rebuild other grants from a stale snapshot after another client changes mode.
  def memory(%{store: nil}, _), do: {:error, :ephemeral_memory}
  def memory(%{mode: "chat"}, _), do: {:error, :chat_has_no_tools}

  def memory(config, enabled) do
    base = Map.reject(config.catalog, fn {_, {mod, _}} -> mod == Tools.Memory end)
    {:ok, extra} = Norn.Tool.catalog(if(enabled, do: [Tools.Memory], else: []))

    if Enum.all?(Map.keys(extra), &(not Map.has_key?(base, &1))) do
      {:ok, %{config | catalog: Map.merge(base, extra), memory: enabled}}
    else
      {:error, :duplicate_tool}
    end
  end

  def writable?(config) do
    config.mode not in ["chat", "read"] and is_pid(config.environment) and
      Enum.all?(["create_file", "apply_patch"], fn name ->
        match?({Tools.Write, _}, config.catalog[name]) and action(config, name) != :deny
      end)
  end

  def job?(config, "start_job") do
    match?({Tools.Bash, _}, config.catalog["bash"]) and
      match?({Tools.Jobs, _}, config.catalog["start_job"]) and action(config, "start_job") == :ask
  end

  def job?(config, "start_container_job") do
    match?({Tools.Shell, _}, config.catalog["run_command"]) and
      match?({{Tools.Jobs, :podman}, _}, config.catalog["start_container_job"]) and
      action(config, "start_container_job") == :ask
  end

  # Derive follow-up sessions from effective grants, never a cached client
  # configuration. In particular a fork has already lost host and MCP grants.
  def settings(config, history) do
    [
      model: config.model,
      owner: config.owner,
      environment: config.environment,
      tools: config.catalog |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.uniq(),
      mode: config.mode,
      memory: config.memory,
      policy: config.policy,
      skills: config.skills,
      stream: config.stream,
      store: config.store,
      managed_environment: config.managed_environment,
      system: Enum.find_value(history, fn m -> if m.role == :system, do: m.content end),
      max_steps: config.max_steps,
      timeout: config.limits.timeout,
      context_bytes: config.limits.context,
      max_tokens: config.limits.tokens,
      max_cost: config.limits.cost
    ]
  end

  def defaults(opts) do
    # An explicit SDK tool list can narrow a mode. Never recreate a host
    # grant stripped from a fork when starting a new chat in that fork.
    if opts[:mode] == nil and opts[:memory] != true do
      {:ok, opts}
    else
      with {:ok, configured} <- configure(opts, opts[:mode], opts[:memory]) do
        if Keyword.has_key?(opts, :tools) do
          {:ok,
           Keyword.update!(configured, :tools, fn tools ->
             Enum.filter(tools, &(&1 in opts[:tools] or &1 == Tools.Memory))
           end)}
        else
          {:ok, configured}
        end
      end
    end
  end

  def interactive?(%{catalog: _, policy: policy} = config) do
    :ask in Map.values(policy) or :ask in Map.values(permissions(config))
  end

  def interactive?(opts) when is_list(opts) do
    with {:ok, opts} <- defaults(opts),
         {:ok, catalog} <- Norn.Tool.catalog(opts[:tools] || []) do
      interactive?(%{catalog: catalog, mode: opts[:mode], policy: opts[:policy] || %{}})
    else
      _ -> true
    end
  end

  def action(config, name) do
    policy = config.policy
    selected = Map.get(policy, name, Map.get(policy, "*", :allow))

    cond do
      selected == :deny ->
        :deny

      config.mode == "read" and name in ["memory_write", "memory_forget"] ->
        :deny

      name == "start_job" and action(config, "bash") == :deny ->
        :deny

      name == "start_container_job" and action(config, "run_command") == :deny ->
        :deny

      name == "copy_skill_asset" ->
        checks = [selected, action(config, "create_file"), action(config, "read_skill_resource")]

        cond do
          :deny in checks -> :deny
          :ask in checks -> :ask
          true -> :allow
        end

      name in @always_ask ->
        :ask

      config.mode == "agent" and name in @writes ->
        :ask

      true ->
        selected
    end
  end

  def configure(opts, mode, memory) do
    env = opts[:environment]
    backend = if env, do: Norn.Environment.info(env).backend

    cond do
      mode != nil and mode not in @modes ->
        {:error, :invalid_mode}

      mode in ["read", "agent", "isolated"] and is_nil(env) ->
        {:error, :workspace_required}

      mode == "isolated" and backend != :podman ->
        {:error, :podman_required}

      mode == "agent" and backend == :podman ->
        {:error, :use_isolated_mode}

      true ->
        base = Keyword.get(opts, :tools, []) |> Enum.reject(&(&1 in [Tools.Memory, Tools.Family]))

        tools =
          case mode do
            nil ->
              base

            "chat" ->
              []

            "read" ->
              [Tools.Read, Tools.Code] ++ Enum.filter(base, &(&1 == Tools.Documents))

            "agent" ->
              [Tools.Read, Tools.Code, Tools.Write, Tools.Bash, Tools.Jobs, Tools.Family] ++
                Enum.reject(base, &(&1 == Tools.Shell))

            "isolated" ->
              [
                Tools.Read,
                Tools.Code,
                Tools.Write,
                Tools.Shell,
                {Tools.Jobs, :podman},
                Tools.Family
              ]
          end

        memory = memory == true and mode != "chat"
        tools = if memory, do: [Tools.Memory | tools], else: tools
        {:ok, Keyword.merge(opts, tools: Enum.uniq(tools), mode: mode, memory: memory)}
    end
  end

  def fork_catalog(catalog, backend) do
    catalog =
      Map.drop(catalog, ["run_host_command", "bash"])
      |> Map.reject(fn {_, {tool, _}} -> match?({Norn.MCP, _}, tool) or tool == Tools.Jobs end)

    if backend == :podman do
      Map.reject(catalog, fn {_, {tool, _}} ->
        tool in [Tools.Documents, Tools.CreateDocument]
      end)
    else
      Map.delete(catalog, "run_command")
      |> Map.reject(fn {_, {tool, _}} -> tool == {Tools.Jobs, :podman} end)
    end
  end
end
