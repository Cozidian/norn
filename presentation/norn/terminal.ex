defmodule Norn.Terminal do
  @moduledoc false
  alias Norn.ProviderCLI

  def chat(flags) do
    store = if !flags["ephemeral"], do: Norn.Journal.history()

    with {:ok, config, _} <- Norn.Options.build(Map.put_new(flags, "stream", true), store) do
      id =
        if path = flags["resume"],
          do: Norn.resume(path, Keyword.delete(config, :system)),
          else: Norn.session(config)

      with {:ok, id} <- id do
        selection = Norn.info(id).selection
        IO.puts("Norn · #{selection.provider} · #{selection.model} · #{id}")
        if is_nil(store), do: IO.puts("History off")

        IO.puts(
          "Commands  /new  /branch  /fork DIR  /sessions  /switch ID  /usage  /context  /skills  /auto  /cancel  /save FILE  /quit"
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
                listen(id, config, %{id: id, ref: ref, seen: "", approval: nil})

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
                {name, key, folder} = run.approval
                Norn.decide(id, key, Norn.Feedback.decision(name, key, text, folder))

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
    if Norn.Feedback.interactive?() do
      {question, folder} = Norn.Feedback.prompt(name, args, key, {:local, run.id})
      IO.write(question)
      %{run | approval: {name, key, folder}}
    else
      Norn.decide(run.id, key, :deny)
      IO.puts("Skipped #{name} · approval needs an interactive terminal.")
      run
    end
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

  defp command("/decisions", id, _) do
    IO.puts(Norn.Feedback.decisions(Norn.info(id, history: :none)))
    id
  end

  defp command("/auto", id, _) do
    info = Norn.info(id, history: :none)
    label = if info.auto, do: "Auto · review risky actions", else: "Ask · review every tool"
    IO.puts("#{label} · #{Enum.sum(Map.values(info.remembered))} remembered · /auto on|off|reset")
    id
  end

  defp command("/auto " <> value, id, config) when value in ["on", "off", "reset"] do
    :ok = Norn.approvals(id, %{"on" => :auto, "off" => :ask, "reset" => :reset}[value])
    command("/auto", id, config)
  end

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
    IO.puts(ProviderCLI.usage(Norn.info(id, history: :none).usage))
    id
  end

  defp command("/context", id, _) do
    IO.puts(ProviderCLI.context(Norn.info(id, history: :none)))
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

  defp new_session(id, _config, provider, model) do
    switch(
      Norn.Runtime.command(id, "new_session", %{"provider" => provider, "model" => model}),
      id
    )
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
