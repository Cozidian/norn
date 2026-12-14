defmodule Norn.TUI.State do
  @moduledoc false
  alias Norn.{ProviderCLI, Providers, Terminal}
  alias Norn.TUI.{Input, Menu}

  defstruct config: nil,
            resume: nil,
            id: nil,
            sessions: [],
            configs: %{},
            owned: [],
            selection: nil,
            root: nil,
            access: "",
            usage: nil,
            skills: nil,
            draft: {"", ""},
            context: [],
            menu: nil,
            job: nil,
            log: [],
            scroll: 0,
            notice: nil,
            run: nil,
            approval: nil,
            partial: "",
            history: [],
            recall: nil

  def init(config, resume) do
    state = %__MODULE__{
      config: config,
      resume: resume,
      skills: config[:skills],
      root: root(config[:environment]),
      access: access(config)
    }

    case {config[:provider], config[:model]} do
      {nil, nil} -> show(state, Menu.providers())
      {provider, model} -> models(state, provider || "ollama", model)
    end
  end

  defp root(nil), do: nil
  defp root(env), do: Norn.Environment.info(env).root

  defp access(opts) do
    tools = opts[:tools]

    cond do
      !opts[:environment] -> "No workspace"
      Norn.Tools.Shell in tools -> "Container · shell"
      Norn.Tools.Write in tools and opts[:policy]["*"] == :ask -> "Writes · ask"
      Norn.Tools.Write in tools -> "Read + write"
      true -> "Read only"
    end
  end

  defp show(s, menu), do: %{s | menu: menu, notice: nil, scroll: 0}

  defp load(s, menu, fun) do
    job = Task.Supervisor.async_nolink(Norn.Clients, fun)
    %{show(s, menu) | job: job}
  end

  defp models(s, provider, wanted \\ nil) do
    if provider in Providers.list() do
      menu = Menu.new({:models, provider, wanted}, "#{provider} · Choose a model", [])
      load(s, menu, fn -> Providers.models(provider, timeout: 15_000) end)
    else
      show(s, %{Menu.providers() | error: "Unknown provider #{provider}"})
    end
  end

  def event(%{job: %Task{ref: ref}} = s, {ref, result}) do
    Process.demonitor(ref, [:flush])
    loaded(%{s | job: nil}, result)
  end

  def event(%{job: %Task{ref: ref}} = s, {:DOWN, ref, _, _, _}) do
    loaded(%{s | job: nil}, {:error, "Could not load choices. Retry or select another provider."})
  end

  def event(%{id: id} = s, {:norn, id, nil, :closed}) do
    %{s | run: nil, approval: nil, notice: "Session closed. Open a new terminal or /sessions."}
  end

  def event(%{id: id, run: ref} = s, {:norn, id, ref, event}) when not is_nil(ref),
    do: progress(s, event)

  def event(s, _), do: s

  defp loaded(s, {:error, reason}) do
    show(s, %{s.menu | error: ProviderCLI.error(reason)})
  end

  defp loaded(s, %{} = menu), do: show(s, Menu.filter(menu, s.menu.query))
  defp loaded(s, {:ok, []}), do: loaded(s, {:error, "No models available for this provider."})

  defp loaded(%{menu: %{kind: {:models, provider, wanted}}} = s, {:ok, ids}) do
    if wanted && wanted in ids do
      open(s, provider, wanted)
    else
      rows = for id <- ids, do: {id, if(current?(s, provider, id), do: "current", else: "")}
      error = if wanted, do: "#{wanted} is not listed by #{provider}. Choose an available model."
      menu = Menu.filter(%{s.menu | all: rows, error: error}, s.menu.query)
      show(s, menu)
    end
  end

  defp current?(s, provider, model),
    do: match?(%{provider: ^provider, model: ^model}, s.selection)

  defp open(s, provider, model) do
    opts =
      if s.id do
        Terminal.session_options(s.id, s.config, provider, model)
      else
        Keyword.merge(s.config, provider: provider, model: model)
      end

    result =
      if s.resume,
        do: Norn.resume(s.resume, Keyword.delete(opts, :system)),
        else: Norn.session(opts)

    switch(s, result)
  end

  defp switch(s, {:error, reason}), do: fail(%{s | menu: nil}, reason)

  defp switch(s, {:ok, id}) do
    info = Norn.info(id)
    config = Map.get(s.configs, id, Keyword.delete(s.config, :image))
    opts = Terminal.session_options(id, config, info.selection.provider, info.selection.model)

    messages =
      for %{role: role, content: text} <- info.history,
          role in [:user, :assistant],
          text != "",
          do: {role, text}

    history = for {:user, text} <- Enum.reverse(messages), do: {text, []}

    %{
      s
      | id: id,
        selection: info.selection,
        sessions: Enum.uniq([id | s.sessions]),
        resume: nil,
        config: config,
        configs: Map.put(s.configs, id, config),
        skills: opts[:skills],
        usage: info.usage,
        access: access(opts),
        root: root(info.environment),
        menu: nil,
        log: Enum.reverse(messages),
        history: history,
        recall: nil,
        scroll: 0,
        notice: nil,
        context: if(s.root == root(info.environment), do: s.context, else: [])
    }
  end

  def key(s, :quit) do
    if s.run, do: Norn.cancel(s.id)
    if s.job, do: Task.shutdown(s.job, :brutal_kill)
    Enum.each(s.sessions, &Norn.close/1)
    for env <- s.owned, Process.alive?(env), do: Norn.close_environment(env)
    :quit
  end

  def key(s, :page_up), do: %{s | scroll: s.scroll + 6}
  def key(s, :page_down), do: %{s | scroll: max(0, s.scroll - 6)}

  def key(%{run: ref} = s, key) when not is_nil(ref) and key in [:escape, :interrupt] do
    Norn.cancel(s.id)
    %{s | notice: "Cancelling…"}
  end

  def key(%{approval: {name, request, _}} = s, :enter) do
    decision = Norn.Tools.Host.decision(name, request, String.trim(text(s)))
    s = %{s | approval: nil, draft: {"", ""}, scroll: 0}

    case Norn.decide(s.id, request, decision) do
      :ok -> log(s, :event, "#{name} · #{decision}")
      {:error, reason} -> fail(s, reason)
    end
  end

  def key(%{approval: a} = s, key) when not is_nil(a), do: %{s | draft: Input.edit(s.draft, key)}

  def key(%{run: ref, draft: {"/cancel", ""}} = s, :enter) when not is_nil(ref),
    do: key(s, :escape)

  def key(%{run: ref, draft: {"/quit", ""}} = s, :enter) when not is_nil(ref), do: key(s, :quit)

  def key(%{run: ref} = s, key) when not is_nil(ref) do
    draft = Input.edit(s.draft, key)

    if String.starts_with?("/cancel", elem(draft, 0)) or
         String.starts_with?("/quit", elem(draft, 0)), do: %{s | draft: draft}, else: s
  end

  def key(%{menu: m} = s, key) when not is_nil(m), do: menu_key(s, m, key)
  def key(s, :models), do: command(s, "model")
  def key(s, :commands), do: show(s, Menu.commands())
  def key(%{draft: {"", ""}} = s, "/"), do: key(s, :commands)
  def key(%{draft: {"", ""}} = s, :interrupt), do: key(s, :quit)
  def key(s, :interrupt), do: %{s | draft: {"", ""}, recall: nil, notice: nil}
  def key(s, :escape), do: %{s | scroll: 0, notice: nil}
  def key(%{draft: {"", ""}} = s, :backspace), do: %{s | context: Enum.drop(s.context, -1)}

  def key(s, key) when key in ["$", "@"] do
    {before, _} = s.draft

    if before == "" or String.ends_with?(before, [" ", "\n"]) do
      command(s, if(key == "$", do: "skills", else: "files"))
    else
      insert(s, key)
    end
  end

  def key(s, :up), do: recall(s, 1)
  def key(s, :down), do: recall(s, -1)

  def key(s, :enter) do
    case String.trim(text(s)) do
      "" -> s
      "/" <> cmd -> command(%{s | draft: {"", ""}}, cmd)
      _ when is_nil(s.id) -> show(s, Menu.providers())
      prompt -> submit(s, prompt)
    end
  end

  def key(s, key), do: insert(s, key)

  defp insert(s, key),
    do: %{s | draft: Input.edit(s.draft, key), notice: nil, recall: nil, scroll: 0}

  defp text(%{draft: {left, right}}), do: left <> right

  defp recall(s, direction) do
    {index, draft, context} = s.recall || {-1, s.draft, s.context}
    next = index + direction

    cond do
      next < 0 ->
        %{s | draft: draft, context: context, recall: nil}

      next >= length(s.history) ->
        s

      true ->
        {prompt, selected} = Enum.at(s.history, next)
        %{s | draft: {prompt, ""}, context: selected, recall: {next, draft, context}, notice: nil}
    end
  end

  defp menu_key(s, menu, key) when key in [:escape, :interrupt] do
    if s.job, do: Task.shutdown(s.job, :brutal_kill)
    s = %{s | job: nil, menu: nil}
    if match?({:models, _, _}, menu.kind) and is_nil(s.id), do: show(s, Menu.providers()), else: s
  end

  defp menu_key(s, %{kind: {:models, _, _}}, :left) do
    if s.job, do: Task.shutdown(s.job, :brutal_kill)
    show(%{s | job: nil}, Menu.providers())
  end

  defp menu_key(s, m, key) when key in [:up, :down],
    do: %{s | menu: Menu.move(m, if(key == :up, do: -1, else: 1))}

  defp menu_key(s, m, key) when key in [:enter, :tab] do
    case Enum.at(m.rows, m.at) do
      {label, _} -> choose(%{s | menu: nil}, m.kind, label)
      nil -> s
    end
  end

  defp menu_key(s, %{kind: :commands, query: cmd}, " ")
       when cmd in ["new", "switch", "fork", "save"] do
    %{s | menu: nil, draft: {"/#{cmd} ", ""}}
  end

  defp menu_key(s, %{kind: :commands, query: cmd}, " ")
       when cmd in ["model", "provider", "files", "file", "skill", "skills"],
       do: command(%{s | menu: nil}, cmd)

  defp menu_key(s, %{query: "", kind: kind} = m, key)
       when {kind, key} in [{:skills, "$"}, {:files, "@"}, {:workspace, "@"}, {:commands, "/"}],
       do: insert(menu_key(s, m, :escape), key)

  defp menu_key(s, %{query: ""} = m, :backspace), do: menu_key(s, m, :escape)

  defp menu_key(s, m, key) do
    {query, _} = Input.edit({m.query, ""}, key)
    %{s | menu: Menu.filter(m, String.replace(query, "\n", " "))}
  end

  defp choose(s, :providers, provider), do: models(s, provider)

  defp choose(s, {:models, provider, _}, model) do
    if current?(s, provider, model), do: s, else: open(s, provider, model)
  end

  defp choose(s, :commands, label), do: command(s, label)
  defp choose(s, :sessions, id), do: switch(s, {:ok, id})

  defp choose(s, :workspace, dir) do
    prior = Enum.find(s.owned, &(Process.alive?(&1) and root(&1) == dir))

    case if(prior, do: {:ok, prior}, else: Norn.environment(dir)) do
      {:ok, env} ->
        opts =
          s.config
          |> Keyword.put(:environment, env)
          |> Keyword.update!(:tools, &[Norn.Tools.Read | &1])

        next = %{
          s
          | config: opts,
            root: root(env),
            access: access(opts),
            owned: Enum.uniq([env | s.owned])
        }

        if s.id do
          case Norn.session(
                 Keyword.merge(opts, provider: s.selection.provider, model: s.selection.model)
               ) do
            {:ok, id} ->
              command(switch(next, {:ok, id}), "files")

            {:error, reason} ->
              unless prior, do: Norn.close_environment(env)
              fail(s, reason)
          end
        else
          command(next, "files")
        end

      {:error, reason} ->
        fail(s, reason)
    end
  end

  defp choose(s, kind, label) do
    item = {kind, label}
    selected = if item in s.context, do: List.delete(s.context, item), else: s.context ++ [item]

    cond do
      length(Keyword.get_values(selected, :files)) > 12 ->
        fail(s, :invalid_attachments)

      kind == :skills and label in s.skills.pinned ->
        %{s | notice: "#{label} is already pinned for every turn."}

      true ->
        %{s | context: selected, recall: nil}
    end
  end

  defp command(s, "provider"), do: show(s, Menu.providers())
  defp command(%{selection: nil} = s, "model"), do: command(s, "provider")
  defp command(s, "model"), do: models(s, s.selection.provider)
  defp command(s, cmd) when cmd in ["skill", "skills"], do: show(s, Menu.skills(s.skills))

  defp command(s, cmd) when cmd in ["file", "files"] do
    if s.root do
      root = s.root
      load(s, Menu.new(:files, "Workspace files", []), fn -> Menu.files(root) end)
    else
      show(
        s,
        Menu.new(:workspace, "No workspace · grant read access in a new session?", [
          {File.cwd!(), "Read only"}
        ])
      )
    end
  end

  defp command(s, "clear"), do: %{s | context: []}
  defp command(s, "quit"), do: key(s, :quit)

  defp command(s, "help") do
    log(s, :event, """
    /  commands    Ctrl-P  models    Ctrl-K  commands while editing
    $  skills      @  files         Repeat $$ or @@ for a literal symbol
    ↑↓  recall     Alt-Enter  newline    Ctrl-U  clear input
    PgUp/PgDn  scroll    Esc  close picker or stop run    Ctrl-D  exit
    Select a skill or file again to remove it. /clear removes all selections.
    A model change starts a fresh conversation. /sessions returns to earlier ones.
    """)
  end

  defp command(s, "new " <> args) do
    case String.split(args) do
      [provider, model] -> models(s, provider, model)
      _ -> %{s | notice: "Use /new PROVIDER MODEL or /model"}
    end
  end

  defp command(%{id: nil} = s, _), do: show(s, Menu.providers())
  defp command(s, "sessions"), do: show(s, Menu.sessions(s.sessions, s.id))
  defp command(s, "usage"), do: log(s, :event, ProviderCLI.usage(s.usage))
  defp command(s, "new"), do: open(s, s.selection.provider, s.selection.model)
  defp command(s, "branch"), do: switch(s, Norn.branch(s.id))
  defp command(s, cmd) when cmd in ["fork", "save"], do: %{s | draft: {"/#{cmd} ", ""}}

  defp command(s, "fork " <> path) do
    case Norn.fork(s.id, into: path) do
      {:ok, id} -> switch(%{s | owned: [Norn.info(id).environment | s.owned]}, {:ok, id})
      err -> switch(s, err)
    end
  end

  defp command(s, "switch " <> id) do
    if id in s.sessions, do: switch(s, {:ok, id}), else: fail(s, :not_found)
  end

  defp command(s, "save " <> path) do
    case Norn.checkpoint(s.id, path) do
      :ok -> log(s, :event, "Saved #{path}")
      {:error, reason} -> fail(s, reason)
    end
  end

  defp command(s, _), do: %{s | notice: "Unknown command. Press / for commands."}

  defp submit(s, prompt) do
    names = Keyword.get_values(s.context, :skills)
    files = Keyword.get_values(s.context, :files)

    with {:ok, _} <- Norn.attach(s.id),
         {:ok, ref} <- Norn.submit(s.id, prompt, skills: names, files: files) do
      log(
        %{
          s
          | run: ref,
            draft: {"", ""},
            partial: "",
            context: [],
            notice: nil,
            scroll: 0,
            recall: nil,
            history: [{prompt, s.context} | s.history]
        },
        :user,
        prompt
      )
    else
      {:error, reason} ->
        Norn.detach(s.id)
        fail(s, reason)
    end
  end

  defp progress(s, {:approval, key, name, args}) do
    question = Norn.Tools.Host.approval(name, args, key)
    %{s | approval: {name, key, question}, scroll: 0, draft: {"", ""}}
  end

  defp progress(s, {:delta, text}), do: %{s | partial: s.partial <> text}
  defp progress(s, {:agent_progress, text}), do: log(%{s | partial: ""}, :event, text)

  defp progress(s, {:skills_selected, items}),
    do: log(s, :event, Enum.map_join(items, "   ", &("$" <> &1.name)))

  defp progress(s, {:files_selected, paths}),
    do: log(s, :event, Enum.map_join(paths, "   ", &("@" <> &1)))

  defp progress(s, {:tool_started, name, args}) do
    path = if is_binary(args["path"]), do: "  " <> args["path"], else: ""
    log(s, :event, name <> path)
  end

  defp progress(s, {:tool_finished, name, {:error, reason}}),
    do: log(s, :error, "#{name} · #{ProviderCLI.error(reason)}")

  defp progress(s, {:finished, result}) do
    Norn.detach(s.id)

    s = %{
      s
      | run: nil,
        approval: nil,
        partial: "",
        usage: Norn.info(s.id).usage,
        draft: {"", ""},
        notice: nil
    }

    case result do
      {:ok, text} -> log(s, :assistant, text)
      {:error, :cancelled} -> log(s, :event, "Cancelled · ↑ recalls your prompt")
      {:error, reason} -> log(s, :error, ProviderCLI.error(reason) <> "  ↑ recall")
    end
  end

  defp progress(s, _), do: s

  defp fail(s, reason), do: %{s | notice: ProviderCLI.error(reason)}
  defp log(s, role, text), do: %{s | log: [{role, text} | s.log]}
end
