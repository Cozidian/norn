defmodule Norn.Terminal do
  @moduledoc false
  alias Norn.ProviderCLI

  def chat(flags) do
    store = if !flags["ephemeral"], do: Path.join(Norn.Journal.root(), "history")

    with {:ok, config, _} <- Norn.Options.build(Map.put_new(flags, "stream", true), store) do
      id =
        if path = flags["resume"],
          do: Norn.resume(path, Keyword.delete(config, :system)),
          else: Norn.session(config)

      with {:ok, id} <- id do
        selection = Norn.info(id).selection
        IO.puts("Norn · #{selection.provider} · #{selection.model} · #{id}")

        IO.puts(
          "Commands  /new  /branch  /fork DIR  /sessions  /switch ID  /usage  /skills  /cancel  /save FILE  /quit"
        )

        loop(id, Keyword.delete(config, :image))
      end
    end
  end

  # Exactly one outstanding read, including while tokens are arriving.
  defp read_line do
    owner = self()
    spawn_link(fn -> send(owner, {:line, IO.gets("")}) end)
  end

  defp loop(id, config) do
    IO.write("norn> ")
    read_line()
    listen(id, config, nil)
  end

  defp listen(id, config, run) do
    receive do
      {:line, line} when is_binary(line) ->
        text = String.trim(line)

        cond do
          is_nil(run) ->
            case command(text, id, config) do
              :quit ->
                :ok

              {:run, ref} ->
                read_line()
                listen(id, config, %{ref: ref, seen: "", approval: nil})

              next ->
                loop(next, config)
            end

          text == "/quit" ->
            Norn.cancel(id)
            :ok

          true ->
            cond do
              text == "/cancel" ->
                Norn.cancel(id)

              run.approval ->
                {name, key} = run.approval
                Norn.decide(id, key, Norn.Tools.Host.decision(name, key, text))

              true ->
                IO.puts("Running. Type /cancel to interrupt.")
            end

            read_line()
            listen(id, config, %{run | approval: nil})
        end

      {:line, _} ->
        :ok

      {:norn, ^id, nil, :closed} ->
        {:error, :session_closed}

      {:norn, ^id, ref, event} when ref == run.ref ->
        case progress(event, run) do
          :done ->
            Norn.detach(id)
            IO.write("norn> ")
            listen(id, config, nil)

          updated ->
            listen(id, config, updated)
        end
    end
  end

  defp progress({:finished, {:ok, answer}}, run) do
    if String.ends_with?(run.seen, answer), do: IO.puts(""), else: IO.puts(answer)
    :done
  end

  defp progress({:finished, {:error, reason}}, _) do
    IO.puts("Run failed · " <> ProviderCLI.error(reason))
    :done
  end

  defp progress({:approval, key, name, args}, run) do
    IO.write(Norn.Tools.Host.approval(name, args, key))
    %{run | approval: {name, key}}
  end

  defp progress({:skills_selected, skills}, run) do
    for s <- skills,
        do: IO.puts("  · skill " <> s.name <> if(s.guide, do: " / " <> s.guide, else: ""))

    run
  end

  defp progress({:delta, chunk}, run) do
    IO.write(chunk)
    %{run | seen: run.seen <> chunk}
  end

  defp progress({:agent_progress, text}, run) do
    if String.ends_with?(run.seen, text), do: IO.puts(""), else: IO.puts(text)
    run
  end

  defp progress({:tool_started, name, _}, run) do
    IO.puts("  · #{name}")
    run
  end

  defp progress({:tool_finished, name, {:error, reason}}, run) do
    IO.puts("  · #{name} failed #{inspect(reason)}")
    run
  end

  defp progress(_, run), do: run

  defp command("/quit", _, _), do: :quit
  defp command("", id, _), do: id

  defp command("/skills", id, _) do
    IO.puts(Enum.join(Norn.info(id).skills, "\n"))
    id
  end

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

  defp command("/branch", id, _), do: switch(Norn.branch(id), id)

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
    {:run, ref}
  end

  defp new_session(id, config, provider, model) do
    switch(Norn.session(session_options(id, config, provider, model)), id)
  end

  def session_options(id, config, provider, model) do
    opts =
      Keyword.merge(config,
        environment: Norn.info(id).environment,
        provider: provider,
        model: model
      )

    if opts[:environment] != config[:environment] do
      opts
      |> Keyword.update!(:tools, fn tools ->
        Enum.reject(
          tools,
          &(match?({Norn.Tools.Host, _}, &1) or &1 == Norn.Tools.Bash or match?({Norn.MCP, _}, &1))
        )
      end)
      |> Keyword.update!(:skills, &Norn.Skills.without_project/1)
    else
      opts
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
end
