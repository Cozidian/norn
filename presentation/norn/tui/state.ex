defmodule Norn.TUI.State do
  @moduledoc false
  alias Norn.{Client, ProviderCLI, Providers}
  alias Norn.TUI.{Input, Menu}

  defstruct config: nil,
            resume: nil,
            id: nil,
            endpoint: :local,
            origin: nil,
            backend: nil,
            grants: %{},
            setup: false,
            commands: 0,
            selection: nil,
            root: nil,
            access: "",
            usage: nil,
            skills: %Norn.Skills{},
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
      access: "Choose a model"
    }

    case {config[:provider], config[:model]} do
      {nil, nil} -> show(state, Menu.providers())
      {provider, model} -> models(state, provider || "ollama", model)
    end
  end

  def connect(id, root) do
    s = %__MODULE__{endpoint: {:socket, root}, config: []}
    with {:ok, info} <- request(s, "info", %{}, id), do: {:ok, selected(s, info)}
  end

  defp request(s, op, params \\ %{}, id \\ nil),
    do: Client.command(s.endpoint, id || s.id, op, params)

  defp access(info) do
    allowed = fn name -> to_string(info.permissions[name]) in ["ask", "allow"] end
    edits = allowed.("create_file") or allowed.("apply_patch")

    cond do
      info.mode == "chat" ->
        "Chat"

      info.mode == "read" ->
        "Read"

      info.mode == "agent" ->
        writes = if edits, do: "ask edits", else: "no edits"
        bash = if allowed.("bash"), do: " + Bash", else: " · no Bash"
        "Agent · " <> writes <> bash

      info.mode == "isolated" ->
        "Isolated · Podman"

      !info.environment ->
        "No workspace"

      allowed.("run_command") ->
        "Container · shell"

      edits and to_string(info.permissions["create_file"]) == "ask" ->
        "Writes · ask"

      edits ->
        "Read + write"

      true ->
        "Read only"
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
    result =
      if s.id do
        request(s, "new_session", %{"provider" => provider, "model" => model})
      else
        Client.open(s.config, s.resume, provider, model)
      end

    s = switch(s, result)
    if s.setup && s.id, do: permissions(%{s | setup: false}, File.cwd!()), else: s
  end

  defp switch(s, {:error, reason}), do: fail(%{s | menu: nil}, reason)

  defp switch(s, {:ok, id}) do
    case request(s, "info", %{}, id) do
      {:ok, info} -> selected(s, info)
      {:error, reason} -> fail(s, reason)
    end
  end

  defp project(s, info) do
    root = info.environment && info.environment.root
    index = info.skill_index

    skills = %Norn.Skills{
      automatic: index.automatic,
      pinned: index.pinned,
      entries: Map.new(index.entries, &{&1.name, &1})
    }

    %{
      s
      | id: info.id,
        origin: info.origin,
        commands: info.command_count,
        selection: info.selection,
        resume: nil,
        config: [mode: info.mode, memory: info.memory, persistent: info.persistent],
        skills: skills,
        usage: info.usage,
        grants: info.permissions,
        access: access(info),
        root: root,
        backend: info.environment && to_string(info.environment.backend),
        context: if(s.root == root && info.mode != "chat", do: s.context, else: [])
    }
  end

  defp selected(s, info) do
    messages =
      for %{role: role, content: text} <- info.history,
          role in [:user, :assistant, "user", "assistant"],
          text != "",
          do: {if(role in [:user, "user"], do: :user, else: :assistant), text}

    history = for {:user, text} <- Enum.reverse(messages), do: {text, []}

    s = %{
      project(s, info)
      | menu: nil,
        log: Enum.reverse(messages),
        history: history,
        recall: nil,
        scroll: 0,
        notice: nil,
        commands: 0,
        partial: "",
        approval: nil,
        run: nil
    }

    if info.active do
      case Client.watch(s.endpoint, info.id, info.active.id) do
        {:ok, run} -> log(%{s | run: run}, :user, info.active.prompt)
        {:error, reason} -> fail(s, reason)
      end
    else
      s
    end
  end

  def key(s, :quit) do
    if s.run, do: Client.detach(s.endpoint, s.id, s.run)
    if s.job, do: Task.shutdown(s.job, :brutal_kill)
    :quit
  end

  def key(s, :page_up), do: %{s | scroll: s.scroll + 6}
  def key(s, :page_down), do: %{s | scroll: max(0, s.scroll - 6)}

  def key(%{run: ref} = s, key) when not is_nil(ref) and key in [:escape, :interrupt] do
    request(s, "cancel")
    %{s | notice: "Cancelling…"}
  end

  def key(%{approval: {name, request, _}} = s, :enter) do
    decision = Norn.Feedback.decision(name, request, String.trim(text(s)))
    s = %{s | approval: nil, draft: {"", ""}, scroll: 0}

    case request(s, to_string(decision), %{"request" => request}) do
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
    case request(s, "forget", %{"scope" => scope, "key" => key}) do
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
        load(s, Menu.files([]), fn ->
          with {:ok, paths} <- request(s, "files"), do: Menu.files(paths)
        end)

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
    case request(s, "info") do
      {:ok, info} -> show_tools(project(s, info))
      {:error, reason} -> fail(s, reason)
    end
  end

  defp command(s, "sessions") do
    case request(s, "sessions") do
      {:ok, rows} -> show(s, Menu.sessions(rows, s.id))
      {:error, reason} -> fail(s, reason)
    end
  end

  defp command(s, "environments"), do: environments(s, :sessions)
  defp command(s, "diff"), do: environments(s, :diff)
  defp command(s, "diff " <> id), do: diff(s, id)
  defp command(s, "merge " <> args), do: merge(s, args)
  defp command(s, "usage"), do: log(s, :event, ProviderCLI.usage(s.usage))
  defp command(s, "new"), do: open(s, s.selection.provider, s.selection.model)
  defp command(s, "branch"), do: switch(s, request(s, "branch"))

  defp command(s, cmd) when cmd in ["fork", "save", "workspace", "merge"],
    do: %{s | draft: {"/#{cmd} ", ""}}

  defp command(s, "fork " <> path),
    do: switch(s, request(s, "fork", %{"into" => Path.expand(path)}))

  defp command(s, "switch " <> id), do: switch(s, {:ok, id})

  defp command(s, "save " <> path) do
    case request(s, "checkpoint", %{"path" => Path.expand(path)}) do
      :ok -> log(s, :event, "Saved #{path}")
      {:error, reason} -> fail(s, reason)
    end
  end

  defp command(s, _), do: %{s | notice: "Unknown command. Press / for commands."}

  defp show_tools(s) do
    names =
      s.grants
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

  defp memory_command(s, cmd),
    do: if(s.config[:persistent], do: note_command(s, cmd), else: fail(s, :ephemeral_memory))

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
    container = s.root == dir and s.backend == "podman"
    show(s, Menu.permissions(dir, container, dir == s.root and !container))
  end

  defp grant(s, dir, mode),
    do: changed(s, request(s, "permissions", %{"workspace" => dir, "mode" => mode}))

  defp memory(s, enabled), do: changed(s, request(s, "memory", %{"enabled" => enabled}))

  defp changed(s, {:ok, id}) when id == s.id do
    case request(s, "info") do
      {:ok, info} -> %{project(s, info) | notice: "Updated · /tools to inspect grants"}
      {:error, r} -> fail(s, r)
    end
  end

  defp changed(s, result), do: switch(s, result)

  defp notes(s, forget?) do
    case request(s, "notes") do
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
         :ok <- request(s, "remember", %{"scope" => scope, "key" => key, "text" => text}) do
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
    case request(s, "children") do
      {:ok, children} -> show_environments(s, kind, children)
      {:error, reason} -> fail(s, reason)
    end
  end

  defp show_environments(s, kind, children) do
    parent = if s.origin && kind == :sessions, do: [{s.origin, "Parent workspace"}], else: []

    rows =
      for child <- children do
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
    case request(s, "diff", %{"child" => id}) do
      {:ok, []} ->
        log(s, :event, "No changes in #{id}")

      {:ok, rows} ->
        changes =
          Enum.map_join(rows, "\n", fn row -> "#{row.state}  #{row.path}\n#{row.preview}" end)

        log(s, :event, changes <> "\nUse /merge #{id} PATH to import a file.")

      {:error, r} ->
        fail(s, r)
    end
  end

  defp merge(s, args) do
    with [id, path] <- String.split(args, " ", parts: 2, trim: true),
         {:ok, merged} <- request(s, "merge", %{"child" => id, "paths" => [path]}) do
      log(s, :event, if(merged == [], do: "No changes", else: "Merged #{path}"))
    else
      {:error, r} -> fail(s, r)
      _ -> fail(s, "Use /merge CHILD_ID PATH in a writable parent.")
    end
  end

  defp submit(s, prompt) do
    names = Keyword.get_values(s.context, :skills)
    files = Keyword.get_values(s.context, :files)

    with {:ok, ref} <-
           Client.submit(s.endpoint, s.id, %{
             "prompt" => prompt,
             "skills" => names,
             "files" => files
           }) do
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
        fail(s, reason)
    end
  end

  defp progress(s, {:approval, key, name, args}) do
    question = Norn.Feedback.approval(name, args, key)
    %{s | approval: {name, key, question}, scroll: 0, draft: {"", ""}}
  end

  defp progress(%{approval: {_, key, _}} = s, {:approval_resolved, key, _}),
    do: %{s | approval: nil, draft: {"", ""}}

  defp progress(s, {:delta, text}), do: %{s | partial: s.partial <> text}
  defp progress(s, {:agent_progress, text}), do: log(%{s | partial: ""}, :event, text)

  defp progress(s, {:skills_selected, items}),
    do: log(s, :event, Enum.map_join(items, "   ", &("$" <> &1.name)))

  defp progress(s, {:files_selected, paths}),
    do: log(s, :event, Enum.map_join(paths, "   ", &("@" <> &1)))

  defp progress(s, {:memory_loaded, count}), do: log(s, :event, "Memory · #{count} notes")

  defp progress(s, {:tool_started, name, args}),
    do: log(s, :event, Norn.Feedback.started(name, args))

  defp progress(s, {:tool_finished, "create_environment", {:ok, _}}) do
    log(s, :event, "Child created · /environments to switch")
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
    Client.detach(s.endpoint, s.id, s.run)

    s =
      case request(s, "info") do
        {:ok, info} -> project(s, info)
        _ -> s
      end

    s = %{
      s
      | run: nil,
        approval: nil,
        partial: "",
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

  defp fail(s, reason), do: %{s | notice: ProviderCLI.error(reason)}
  defp log(s, role, text), do: %{s | log: [{role, text} | s.log]}
end
