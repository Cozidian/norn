defmodule Mix.Tasks.Norn do
  use Mix.Task

  @shortdoc "Run Norn sessions or manage model providers"
  @moduledoc """
  Run mix norn --provider NAME --model ID [--workspace DIR] [--write] [--podman] [--shell] [--resume FILE].
  Run mix norn help for provider commands. Omitting --provider selects Ollama.
  Without a workspace the session has no tools. Shell access requires Podman.
  """
  alias Norn.{ProviderCLI, Tools}

  @impl true
  def run(args) do
    Mix.Task.run("app.start")

    case args do
      ["--" <> option | _] when option != "help" ->
        chat(args)

      _ ->
        case ProviderCLI.run(args) do
          {:error, reason} -> Mix.raise(ProviderCLI.error(reason))
          :ok -> :ok
        end
    end
  end

  defp chat(args) do
    {opts, rest, bad} =
      OptionParser.parse(args,
        strict: [
          provider: :string,
          model: :string,
          workspace: :string,
          write: :boolean,
          podman: :boolean,
          shell: :boolean,
          resume: :string
        ]
      )

    if rest != [] or bad != [] or !opts[:model], do: Mix.raise(@moduledoc)
    if opts[:shell] && !opts[:podman], do: Mix.raise("--shell requires --podman")

    if !opts[:workspace] && (opts[:write] || opts[:podman]),
      do: Mix.raise("Provide --workspace DIR to use files or Podman")

    provider = Keyword.get(opts, :provider, "ollama")
    unwrap(Norn.Providers.resolve(provider, opts[:model]))

    env =
      if path = opts[:workspace] do
        backend = if opts[:podman], do: :podman, else: :local
        unwrap(Norn.environment(path, backend: backend))
      end

    config = [
      provider: provider,
      model: opts[:model],
      tools: tools(opts),
      environment: env
    ]

    id =
      if path = opts[:resume],
        do: unwrap(Norn.resume(path, config)),
        else: unwrap(Norn.session(config))

    IO.puts("Norn · #{provider} · #{opts[:model]} · #{id}")

    IO.puts(
      "Commands  /new [PROVIDER MODEL]  /fork DIR  /sessions  /switch ID  /usage  /save FILE  /quit"
    )

    loop(id, config)
  end

  defp tools(opts) do
    for {key, tool} <- [workspace: Tools.Read, write: Tools.Write, shell: Tools.Shell],
        opts[key],
        do: tool
  end

  defp loop(id, config) do
    case IO.gets("norn> ") do
      line when is_binary(line) ->
        case command(String.trim(line), id, config) do
          :quit -> :ok
          next -> loop(next, config)
        end

      _ ->
        :ok
    end
  end

  defp command("/quit", _, _), do: :quit
  defp command("", id, _), do: id

  defp command("/sessions", id, _) do
    for sid <- Norn.sessions() do
      %{environment: env, selection: selection} = Norn.info(sid)
      root = if env, do: Norn.Environment.info(env).root, else: "(no workspace)"

      IO.puts(
        "#{if sid == id, do: "*", else: " "} #{sid}  #{selection.provider}/#{selection.model}  #{root}"
      )
    end

    id
  end

  defp command("/save " <> path, id, _) do
    case Norn.checkpoint(id, path) do
      :ok -> IO.puts("Saved #{path}")
      {:error, reason} -> IO.puts(inspect(reason))
    end

    id
  end

  defp command("/usage", id, _) do
    IO.puts(ProviderCLI.usage(Norn.info(id).usage))
    id
  end

  defp command("/new", id, config) do
    %{provider: p, model: m} = Norn.info(id).selection
    new_session(id, config, p, m)
  end

  defp command("/new " <> args, id, config) do
    case String.split(args) do
      [provider, model] ->
        new_session(id, config, provider, model)

      _ ->
        IO.puts("Use /new PROVIDER MODEL")
        id
    end
  end

  defp command("/fork " <> path, id, _), do: switch(Norn.fork(id, into: path), id)

  defp command("/switch " <> sid, id, _) do
    switch(if(sid in Norn.sessions(), do: {:ok, sid}, else: {:error, :not_found}), id)
  end

  defp command("/" <> _, id, _) do
    IO.puts("Unknown command")
    id
  end

  defp command(prompt, id, _) do
    {:ok, _} = Norn.attach(id)
    {:ok, ref} = Norn.submit(id, prompt)
    watch(id, ref)
    Norn.detach(id)
    id
  end

  defp new_session(id, config, provider, model) do
    opts =
      Keyword.merge(config,
        environment: Norn.info(id).environment,
        provider: provider,
        model: model
      )

    switch(Norn.session(opts), id)
  end

  defp watch(id, ref) do
    receive do
      {:norn, ^id, ^ref, {:finished, {:ok, answer}}} ->
        IO.puts(answer)

      {:norn, ^id, ^ref, {:finished, {:error, reason}}} ->
        IO.puts("Run failed · " <> ProviderCLI.error(reason))

      {:norn, ^id, ^ref, {:agent_progress, text}} ->
        IO.puts(text)
        watch(id, ref)

      {:norn, ^id, ^ref, {:tool_started, name, _}} ->
        IO.puts("  · #{name}")
        watch(id, ref)

      {:norn, ^id, ^ref, {:tool_finished, name, {:error, reason}}} ->
        IO.puts("  · #{name} failed #{inspect(reason)}")
        watch(id, ref)

      {:norn, ^id, ^ref, _} ->
        watch(id, ref)
    end
  end

  defp switch({:ok, sid}, _) do
    IO.puts("Session #{sid}")
    sid
  end

  defp switch({:error, reason}, id) do
    IO.puts(inspect(reason))
    id
  end

  defp unwrap({:ok, value}), do: value
  defp unwrap({:error, reason}), do: Mix.raise(ProviderCLI.error(reason))
end
