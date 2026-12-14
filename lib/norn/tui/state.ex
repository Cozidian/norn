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
            setup: false,
            commands: 0,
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

  def init(config, resume, setup \\ false) do
    state = %__MODULE__{
      config: config,
      setup: setup,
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
      opts[:mode] == "chat" -> "Chat"
      opts[:mode] == "read" -> "Read"
      opts[:mode] == "agent" and Norn.Tools.Bash in tools -> "Agent · ask edits + Bash"
      opts[:mode] == "agent" -> "Agent · ask edits · no Bash"
      opts[:mode] == "isolated" -> "Isolated · Podman"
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

    s = switch(s, result)
    if s.setup && s.id, do: permissions(%{s | setup: false}, File.cwd!()), else: s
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
        config: opts,
        configs: Map.put(s.configs, id, opts),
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

    if before == "" or
         (not String.starts_with?(before, "/") and String.ends_with?(before, [" ", "\n"])) do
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
       when cmd in [
              "new",
              "switch",
              "fork",
              "save",
              "workspace",
              "remember",
              "forget",
              "merge",
              "diff"
            ] do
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

  defp choose(s, {:permissions, _}, "directory"), do: command(s, "workspace")
  defp choose(s, {:permissions, dir}, mode), do: grant(s, dir, mode)
  defp choose(s, :memory, "View"), do: notes(s, false)
  defp choose(s, :memory, "Forget"), do: notes(s, true)

  defp choose(s, :memory, scope) when scope in ["Global", "Project"],
    do: %{
      s
      | draft: {"/remember " <> String.downcase(scope) <> " ", ""},
        notice: "Enter KEY followed by the note"
    }

  defp choose(s, :memory, choice), do: memory(s, choice == "Enable")
  defp choose(s, :forget, key), do: command(s, "forget " <> key)
  defp choose(s, {:forget, _, _}, "Cancel"), do: s

  defp choose(s, {:forget, scope, key}, "Forget") do
    case Norn.Memory.forget(scope, s.config[:environment], key) do
      :ok -> log(s, :event, "Forgot #{scope} note #{key}")
      {:error, r} -> fail(s, r)
    end
  end

  defp choose(s, :diff, id), do: command(s, "diff " <> id)

  defp choose(s, :workspace, dir) do
    next = grant(s, dir, "read")
    if next.root, do: command(next, "files"), else: next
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
    cond do
      s.config[:mode] == "chat" ->
        permissions(s, s.root || File.cwd!())

      s.root ->
        root = s.root
        load(s, Menu.new(:files, "Workspace files", []), fn -> Menu.files(root) end)

      true ->
        show(
          s,
          Menu.new(:workspace, "No workspace · grant read access here?", [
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
    /workspace DIR   /permissions   /tools   /memory
    /fork DIR   /environments   /diff   /merge CHILD_ID PATH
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
  defp command(s, cmd) when cmd in ["memory", "remember", "forget"], do: memory_command(s, cmd)
  defp command(s, "remember " <> _ = cmd), do: memory_command(s, cmd)
  defp command(s, "forget " <> _ = cmd), do: memory_command(s, cmd)
  defp command(s, "permissions"), do: permissions(s, s.root || File.cwd!())
  defp command(s, "workspace " <> dir), do: permissions(s, Path.expand(dir))

  defp command(s, "tools") do
    names =
      Norn.info(s.id).permissions
      |> Enum.sort()
      |> Enum.map_join("\n", fn {name, policy} ->
        String.pad_trailing(name, 24) <> to_string(policy)
      end)

    extra =
      if s.skills.entries != %{} and s.config[:mode] != "chat",
        do: "\nSkill resources appear when a selected skill declares them.",
        else: ""

    log(
      s,
      :event,
      "#{s.access}\n" <>
        if(names == "", do: "No base tools. Use /permissions.", else: names) <> extra
    )
  end

  defp command(s, "environments"), do: environments(s, :sessions)
  defp command(s, "diff"), do: environments(s, :diff)
  defp command(s, "diff " <> id), do: diff(s, id)
  defp command(s, "merge " <> args), do: merge(s, args)
  defp command(s, "sessions"), do: show(s, Menu.sessions(s.sessions, s.id))
  defp command(s, "usage"), do: log(s, :event, ProviderCLI.usage(s.usage))
  defp command(s, "new"), do: open(s, s.selection.provider, s.selection.model)
  defp command(s, "branch"), do: switch(s, Norn.branch(s.id))

  defp command(s, cmd) when cmd in ["fork", "save", "workspace", "merge"],
    do: %{s | draft: {"/#{cmd} ", ""}}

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

  defp memory_command(s, cmd),
    do: if(s.config[:store], do: note_command(s, cmd), else: fail(s, :ephemeral_memory))

  defp note_command(s, "memory"), do: show(s, Menu.memory(s.config[:memory]))
  defp note_command(s, "remember " <> args), do: remember(s, args)

  defp note_command(s, "forget " <> args) do
    case String.split(args, " ", parts: 2, trim: true) do
      [scope, key] ->
        show(
          s,
          Menu.new({:forget, scope, key}, "Forget #{scope} note #{key}?", [
            {"Cancel", "Keep note"},
            {"Forget", "Delete permanently"}
          ])
        )

      _ ->
        fail(s, "Use /forget global|project KEY")
    end
  end

  defp note_command(s, cmd), do: %{s | draft: {"/#{cmd} ", ""}}

  defp permissions(s, dir) do
    container =
      s.root == dir && s.config[:environment] &&
        Norn.Environment.info(s.config[:environment]).backend == :podman

    show(s, Menu.permissions(dir, container, dir == s.root and !container))
  end

  defp grant(s, dir, mode) do
    current = s.config[:environment]

    cond do
      mode == "chat" ->
        reconfigure(%{s | context: []}, Norn.Access.configure(s.config, mode, false))

      dir == s.root and mode == "isolated" and Norn.Environment.info(current).backend == :local ->
        # Do not replace the live local environment or bind it twice.
        case Norn.fork(s.id,
               into: Norn.Tools.Family.destination("isolated"),
               backend: :podman,
               context: :empty
             ) do
          {:ok, id} ->
            child = switch(%{s | owned: [Norn.info(id).environment | s.owned]}, {:ok, id})
            grant(child, child.root, "isolated")

          {:error, reason} ->
            fail(s, reason)
        end

      dir == s.root ->
        reconfigure(s, Norn.Access.configure(s.config, mode, s.config[:memory]))

      true ->
        open_workspace(s, dir, mode)
    end
  end

  defp open_workspace(s, dir, mode) do
    backend = if mode == "isolated", do: :podman, else: :local

    known =
      Enum.find(s.owned ++ Enum.map(Map.values(s.configs), & &1[:environment]), fn env ->
        is_pid(env) and Process.alive?(env) and root(env) == dir
      end)

    result = if known, do: {:ok, known}, else: Norn.Environment.open_or_create(dir, backend)

    with {:ok, env} <- result do
      # A new directory after the first gets fresh grants and a fresh transcript.
      base =
        if s.root do
          s.config
          |> Keyword.put(:tools, [])
          |> Keyword.update!(:skills, &Norn.Skills.without_project/1)
          |> Keyword.delete(:system)
        else
          s.config
        end

      outcome =
        with {:ok, opts} <-
               Norn.Access.configure(
                 Keyword.put(base, :environment, env),
                 mode,
                 s.config[:memory]
               ) do
          cond do
            is_nil(s.id) ->
              {:ok, %{s | config: opts, root: dir, access: access(opts)}}

            is_nil(s.root) ->
              with :ok <- Norn.permissions(s.id, opts), do: {:ok, updated(%{s | root: dir}, opts)}

            true ->
              with {:ok, id} <- Norn.session(opts),
                   do: {:ok, switch(%{s | config: opts}, {:ok, id})}
          end
        end

      case outcome do
        {:ok, next} ->
          if known, do: next, else: %{next | owned: [env | s.owned]}

        {:error, r} ->
          unless known, do: Norn.close_environment(env)
          fail(s, r)
      end
    else
      {:error, r} -> fail(s, r)
    end
  end

  defp updated(s, opts) do
    %{
      s
      | config: opts,
        configs: Map.put(s.configs, s.id, opts),
        access: access(opts),
        notice: "Updated · /tools to inspect grants"
    }
  end

  defp reconfigure(s, {:error, r}), do: fail(s, r)

  defp reconfigure(s, {:ok, opts}) do
    case Norn.permissions(s.id, opts) do
      :ok -> updated(s, opts)
      {:error, r} -> fail(s, r)
    end
  end

  defp memory(s, enabled) do
    cond do
      is_nil(s.config[:store]) ->
        fail(s, :ephemeral_memory)

      s.config[:mode] == "chat" ->
        fail(s, :chat_has_no_tools)

      true ->
        tools = List.delete(s.config[:tools], Norn.Tools.Memory)
        tools = if enabled, do: [Norn.Tools.Memory | tools], else: tools
        reconfigure(s, {:ok, Keyword.merge(s.config, tools: tools, memory: enabled)})
    end
  end

  defp notes(s, forget?) do
    case Norn.Memory.recall(s.config[:environment], "") do
      {:ok, []} ->
        log(
          s,
          :event,
          "No saved notes. Use /remember project KEY TEXT or /remember global KEY TEXT."
        )

      {:ok, items} ->
        rows = Enum.map(items, &{&1.scope <> " " <> &1.key, &1.text})

        if forget?,
          do: show(s, Menu.new(:forget, "Choose note to forget", rows)),
          else:
            log(s, :event, Enum.map_join(rows, "\n", fn {key, text} -> "#{key} · #{text}" end))

      {:error, r} ->
        fail(s, r)
    end
  end

  defp remember(s, args) do
    with [scope, key, text] <- String.split(args, " ", parts: 3, trim: true),
         :ok <- Norn.Memory.save(scope, s.config[:environment], key, text) do
      log(
        s,
        :event,
        "Saved #{scope} note #{key}" <>
          if(s.config[:memory], do: "", else: " · /memory to enable recall")
      )
    else
      {:error, r} -> fail(s, r)
      _ -> fail(s, "Use /remember global|project KEY TEXT")
    end
  end

  defp environments(s, kind) do
    origin = Norn.info(s.id).origin

    parent =
      if origin && origin in s.sessions && kind == :sessions,
        do: [{origin, "Parent workspace"}],
        else: []

    rows =
      for child <- Norn.Tools.Family.describe(s.id) do
        {child.id, "#{child.name || "fork"} · #{child.backend} · #{child.status}"}
      end

    if parent ++ rows == [],
      do: log(s, :event, "No live children. Use /fork DIR to make a separate copy."),
      else:
        show(
          s,
          Menu.new(
            kind,
            if(kind == :diff, do: "Preview changes", else: "Workspaces · Enter to switch"),
            parent ++ rows
          )
        )
  end

  defp diff(s, id) do
    if id in Norn.children(s.id) do
      case Norn.diff(id) do
        {:ok, []} ->
          log(s, :event, "No changes in #{id}")

        {:ok, rows} ->
          changes =
            Enum.map_join(rows, "\n", fn row -> "#{row.state}  #{row.path}\n#{row.preview}" end)

          log(s, :event, changes <> "\nUse /merge #{id} PATH to import a file.")

        {:error, r} ->
          fail(s, r)
      end
    else
      fail(s, :not_a_child)
    end
  end

  defp merge(s, args) do
    with [id, path] <- String.split(args, " ", parts: 2, trim: true),
         true <- id in Norn.children(s.id),
         %{permissions: %{"create_file" => create, "apply_patch" => edit}}
         when create != :deny and edit != :deny <- Norn.info(s.id),
         {:ok, merged} <- Norn.merge(id, [path]) do
      log(s, :event, if(merged == [], do: "No changes", else: "Merged #{path}"))
    else
      false -> fail(s, :not_a_child)
      {:error, r} -> fail(s, r)
      _ -> fail(s, "Use /merge CHILD_ID PATH in a writable parent.")
    end
  end

  defp submit(s, prompt) do
    names = Keyword.get_values(s.context, :skills)
    files = Keyword.get_values(s.context, :files)

    with {:ok, _} <- Norn.attach(s.id),
         {:ok, ref} <- Norn.submit(s.id, prompt, skills: names, files: files) do
      log(
        %{
          s
          | run: ref,
            commands: 0,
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

  defp progress(s, {:memory_loaded, count}), do: log(s, :event, "Memory · #{count} notes")

  defp progress(s, {:tool_started, name, args}) do
    s =
      if name in ["bash", "run_command", "run_host_command"],
        do: %{s | commands: s.commands + 1},
        else: s

    log(s, :event, Norn.Feedback.started(name, args))
  end

  defp progress(s, {:tool_finished, "create_environment", {:ok, _}}) do
    track_children(s)
  end

  defp progress(s, {:tool_finished, name, {status, result}})
       when name in ["bash", "run_command", "run_host_command"] do
    output = if is_binary(result), do: result, else: ProviderCLI.error(result)

    log(
      s,
      if(status == :ok, do: :event, else: :error),
      Norn.Feedback.clip(output)
    )
  end

  defp progress(s, {:tool_finished, name, {:ok, result}})
       when name in [
              "create_file",
              "apply_patch",
              "replace_text",
              "copy_skill_asset",
              "create_document",
              "memory_write",
              "memory_forget"
            ],
       do: log(s, :event, "✓ " <> Norn.Feedback.clip(result))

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
      {:ok, text} ->
        log(s, :assistant, text) |> log(:event, "Commands started by Norn · #{s.commands}")

      {:error, :cancelled} ->
        log(s, :event, "Cancelled · ↑ recalls your prompt")

      {:error, reason} ->
        log(s, :error, ProviderCLI.error(reason) <> "  ↑ recall")
    end
  end

  defp progress(s, _), do: s

  defp track_children(s) do
    Enum.reduce(Norn.children(s.id) -- s.sessions, s, fn id, state ->
      info = Norn.info(id)
      opts = Terminal.session_options(id, s.config, info.selection.provider, info.selection.model)

      log(
        %{
          state
          | owned: [info.environment | state.owned],
            sessions: state.sessions ++ [id],
            configs: Map.put(state.configs, id, opts)
        },
        :event,
        "Child #{id} · #{root(info.environment)} · /environments to switch"
      )
    end)
  end

  defp fail(s, reason), do: %{s | notice: ProviderCLI.error(reason)}
  defp log(s, role, text), do: %{s | log: [{role, text} | s.log]}
end
