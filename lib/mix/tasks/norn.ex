defmodule Mix.Tasks.Norn do
  use Mix.Task

  @shortdoc "Chat with a local tool-capable Ollama model"
  @moduledoc """
  Run mix norn --model NAME [--workspace DIR] [--write] [--podman] [--shell] [--resume FILE].
  Without a workspace the session has no tools. Shell access requires Podman.
  """
  alias Norn.Tools

  @impl true
  def run(args) do
    {opts, rest, bad} =
      OptionParser.parse(args,
        strict: [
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

    Mix.Task.run("app.start")

    env =
      if path = opts[:workspace] do
        backend = if opts[:podman], do: :podman, else: :local
        unwrap(Norn.environment(path, backend: backend))
      end

    config = [
      model: {Norn.Models.Ollama, model: opts[:model]},
      tools: tools(opts),
      environment: env
    ]

    id =
      if path = opts[:resume],
        do: unwrap(Norn.resume(path, config)),
        else: unwrap(Norn.session(config))

    IO.puts("Norn · #{opts[:model]} · #{id}")
    IO.puts("Commands  /new  /fork DIR  /sessions  /switch ID  /save FILE  /quit")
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
      env = Norn.info(sid).environment
      root = if env, do: Norn.Environment.info(env).root, else: "(no workspace)"
      IO.puts("#{if sid == id, do: "*", else: " "} #{sid}  #{root}")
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

  defp command("/new", id, config) do
    opts = Keyword.put(config, :environment, Norn.info(id).environment)
    switch(Norn.session(opts), id)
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

  defp watch(id, ref) do
    receive do
      {:norn, ^id, ^ref, {:finished, {:ok, answer}}} ->
        IO.puts(answer)

      {:norn, ^id, ^ref, {:finished, {:error, reason}}} ->
        IO.puts("Run failed #{inspect(reason)}")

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
  defp unwrap({:error, reason}), do: Mix.raise("Norn could not start #{inspect(reason)}")
end
