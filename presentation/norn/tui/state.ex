defmodule Norn.TUI.State do
  @moduledoc false
  alias Norn.{Client, ProviderCLI}
  alias Norn.TUI.{Approval, Composer, Conversation, History, Input, Jobs, Menu, Review}
  import Norn.TUI.Composer, only: [begin_command: 2, begin_command: 4, insert: 2, sent: 2]

  defstruct config: nil,
            initial_options: nil,
            viewer: nil,
            resume: nil,
            id: nil,
            name: nil,
            attention: 0,
            other_runs: 0,
            directory_dirty: false,
            endpoint: :local,
            providers: [],
            subscription: nil,
            queue: %{items: [], paused: false, error: nil},
            origin: nil,
            backend: nil,
            grants: %{},
            remembered: %{},
            folder_grants: [],
            setup: false,
            commands: 0,
            selection: nil,
            root: nil,
            access: "",
            usage: nil,
            model_context: nil,
            skills: %Norn.Skills{},
            draft: {"", ""},
            entry: nil,
            drafts: %{},
            decision: "",
            context: [],
            menu: nil,
            job: nil,
            jobs: [],
            action: nil,
            log: [],
            outputs: [],
            expanded_output: false,
            scroll: 0,
            notice: nil,
            run: nil,
            approval: nil,
            folder_grant: false,
            preview: nil,
            activity: Norn.Activity.new(),
            started: nil,
            older: nil,
            history: [],
            recall: nil

  def setup?(flags),
    do: !Enum.any?(~w(workspace share mode host_command mcp delegate resume image), &flags[&1])

  def init(config, resume, setup \\ false) do
    {:ok, providers} = Client.command(:local, nil, "providers")

    state = %__MODULE__{
      providers: providers,
      config: config,
      setup: setup,
      resume: resume,
      skills: config[:skills],
      access: "Choose a model"
    }

    pick(state, config[:provider], config[:model])
  end

  def shared(flags, setup, endpoint \\ Client.service()) do
    with {:ok, providers} <- Client.command(endpoint, nil, "providers") do
      state = %__MODULE__{
        providers: providers,
        endpoint: endpoint,
        config: [],
        initial_options: flags,
        setup: setup,
        access: "Choose a model or press Ctrl-S to switch sessions"
      }

      {:ok, pick(state, flags["provider"], flags["model"])}
    end
  end

  defp pick(state, provider, model) do
    case {provider, model} do
      {nil, nil} -> show(state, provider_menu(state))
      {provider, model} -> models(state, provider || "ollama", model)
    end
  end

  defp provider_menu(s) do
    menu = Menu.providers(s.providers)

    if is_nil(s.id) and s.endpoint != :local do
      extra = [
        {"Sessions", "Switch live conversations · Ctrl-S"},
        {"Resume", "Open saved conversations"},
        {"Yggdrasil", "Open the browser control center"}
      ]

      Menu.new(:providers, menu.title, menu.all ++ extra)
    else
      menu
    end
  end

  def connect(id, endpoint \\ Client.service())
  def connect(id, root) when is_binary(root), do: connect(id, {:socket, root})

  def connect(id, endpoint) do
    case Client.command(endpoint, nil, "providers") do
      {:ok, providers} ->
        connect_to(%__MODULE__{endpoint: endpoint, providers: providers, config: []}, id)

      {:error, "invalid_request"} ->
        {:error, :incompatible_service}

      error ->
        error
    end
  end

  def resume(target, endpoint \\ :local) do
    with {:ok, providers} <- Client.command(endpoint, nil, "providers") do
      s = %__MODULE__{
        endpoint: endpoint,
        config: [],
        providers: providers,
        access: "Saved conversations"
      }

      if target do
        with {:ok, id} <- Client.resume(endpoint, nil, target), do: connect_to(s, id)
      else
        {:ok, saved(s)}
      end
    end
  end

  defp connect_to(s, id) do
    with {:ok, info, sub} <- Client.subscribe(s.endpoint, id, activity: true, history: :recent),
         do: {:ok, selected(%{s | subscription: sub}, info)}
  end

  defp request(s, op, params \\ %{}, id \\ nil),
    do: Client.live(s.endpoint, id || s.id, op, params)

  defp access(info) do
    allowed = fn name -> to_string(info.permissions[name]) in ["ask", "allow", "auto"] end
    edits = allowed.("create_file") or allowed.("apply_patch")

    cond do
      info.mode == "chat" ->
        "Chat"

      info.mode == "read" ->
        "Read"

      info.mode == "agent" ->
        writes = if edits, do: "edits", else: "no edits"
        bash = if allowed.("bash"), do: " + Bash", else: " · no Bash"

        review =
          if info[:auto] && info[:reviewer] && allowed.("bash"),
            do: "  ·  AI review " <> to_string(info.reviewer.mode),
            else: ""

        "Agent · " <> writes <> bash <> review

      info.mode == "isolated" ->
        "Isolated · " <> String.capitalize(to_string(info.environment.backend))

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
    if provider in s.providers do
      menu = Menu.new({:models, provider, wanted}, "#{provider} · Choose a model", [])
      endpoint = s.endpoint
      load(s, menu, fn -> Client.command(endpoint, nil, "models", %{"provider" => provider}) end)
    else
      show(s, %{provider_menu(s) | error: "Unknown provider #{provider}"})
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
    if s.subscription, do: Client.unsubscribe(s.subscription)
    disconnected(s)
  end

  def event(%{subscription: %{ref: ref}} = s, {:DOWN, ref, _, _, _}) do
    if s.endpoint == :local, do: Client.unsubscribe(s.subscription)
    disconnected(s)
  end

  def event(%{id: id} = s, {:norn, id, _, :sessions_changed}), do: %{s | directory_dirty: true}
  def event(%{id: id} = s, {:norn, id, _, {:renamed, name}}), do: %{s | name: name}

  def event(%{id: id} = s, {:norn, id, _, :settings_changed}) do
    case request(s, "info", %{"history" => "none"}) do
      {:ok, info} ->
        updated = project(s, info)
        %{updated | usage: s.usage, queue: s.queue, commands: s.commands, jobs: s.jobs}

      {:error, _} ->
        s
    end
  end

  def event(%{id: id} = s, {:norn, id, _, {:queue, queue}}) do
    menu =
      case s.menu do
        %{kind: :queue} = m -> Menu.refresh(m, Menu.queue(queue))
        m -> m
      end

    %{s | queue: queue, menu: menu}
  end

  def event(%{id: id} = s, {:norn, id, _, {:job, job}}), do: Jobs.event(s, job)

  def event(%{id: id} = s, {:norn, id, _, {kind, edit}}) when kind in [:edited, :undone] do
    s = if kind == :undone, do: log(s, :event, "Undone · #{edit.path}"), else: s

    case s.menu do
      %{kind: :edits} -> Review.list(s)
      %{kind: {view, key}} when view in [:edit, :undo] and key == edit.id -> Review.list(s)
      _ -> s
    end
  end

  def event(%{id: id} = s, {:norn, id, run, {:action_started, name}}),
    do: Conversation.start(s, run, name)

  def event(%{id: id} = s, {:norn, id, run, {:started, prompt}}) do
    if run == s.run do
      s
    else
      log(Conversation.start(s, run), :user, prompt)
    end
  end

  def event(%{id: id, run: ref} = s, {:norn, id, ref, event}) when not is_nil(ref),
    do: progress(Conversation.observe(s, event), event)

  def event(s, _), do: s

  defp disconnected(s) do
    %{
      s
      | run: nil,
        subscription: nil,
        action: nil,
        approval: nil,
        preview: nil,
        decision: "",
        activity: Norn.Activity.new(),
        notice: "Session disconnected. Use /sessions for live chats or /resume for saved ones."
    }
  end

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

      error =
        if is_binary(wanted),
          do: "#{wanted} is not listed by #{provider}. Choose an available model."

      menu = Menu.filter(%{s.menu | all: rows, error: error}, s.menu.query)
      show(s, menu)
    end
  end

  defp current?(s, provider, model),
    do: match?(%{provider: ^provider, model: ^model}, s.selection)

  # After archiving or leaving the saved picker there are no launch flags.
  # Start fresh with the client's preferences and no previous session grants.
  defp open(%{id: nil, initial_options: nil, endpoint: {:socket, _}} = s, provider, model) do
    case Client.defaults() do
      {:ok, flags} ->
        open(%{s | initial_options: flags, setup: setup?(flags)}, provider, model)

      {:error, reason} ->
        fail(%{s | menu: nil}, reason)
    end
  end

  defp open(s, provider, model) do
    result =
      cond do
        s.id ->
          request(s, "new_session", %{"provider" => provider, "model" => model})

        s.endpoint == :local ->
          Client.open(s.config, s.resume, provider, model)

        true ->
          Client.create(
            s.endpoint,
            Map.merge(s.initial_options, %{"provider" => provider, "model" => model})
          )
      end

    setup = s.setup
    s = switch(s, result)
    if setup && s.id, do: permissions(s, File.cwd!()), else: s
  end

  defp switch(s, {:error, reason}), do: fail(%{s | menu: nil}, reason)

  defp switch(%{id: id, subscription: sub} = s, {:ok, id}) when not is_nil(sub),
    do: %{s | menu: nil}

  defp switch(s, {:ok, id}) do
    case Client.subscribe(s.endpoint, id, activity: true, history: :recent, live_only: true) do
      {:ok, info, sub} ->
        if s.subscription, do: Client.unsubscribe(s.subscription)
        drafts = if s.id, do: Map.put(s.drafts, s.id, {s.draft, s.context}), else: s.drafts
        {{draft, context}, drafts} = Map.pop(drafts, id, {{"", ""}, []})
        state = selected(%{s | subscription: sub, drafts: drafts}, info)
        %{state | draft: draft, context: if(info.mode == "chat", do: [], else: context)}

      {:error, reason} ->
        fail(s, reason)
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
        initial_options: nil,
        setup: false,
        name: info.name,
        origin: info.origin,
        commands: info.command_count,
        queue: info.queue,
        jobs: info.jobs,
        selection: info.selection,
        resume: nil,
        config: [
          mode: info.mode,
          memory: info.memory,
          persistent: info.persistent,
          container_engine: to_string(info[:container_engine] || :podman),
          auto: info[:auto]
        ],
        skills: skills,
        usage: info.usage,
        model_context: info.context,
        grants: info.permissions,
        remembered: info[:remembered] || %{},
        folder_grants: info[:folder_grants] || [],
        access: access(info),
        root: root,
        backend: info.environment && to_string(info.environment.backend),
        context: if(s.root == root && info.mode != "chat", do: s.context, else: [])
    }
  end

  defp selected(s, info) do
    s = s |> project(info) |> Conversation.restore(info)

    s = %{
      s
      | menu: nil,
        entry: nil,
        recall: nil,
        scroll: 0,
        notice: nil,
        decision: "",
        approval: nil,
        preview: nil,
        directory_dirty: true,
        attention: 0,
        other_runs: 0
    }

    if a = info.approval, do: progress(s, {:approval, a.id, a.name, a.arguments}), else: s
  end

  # Coalesce bursts of lifecycle changes. No refresh is needed for text deltas.
  def refresh(s, tick) do
    s = if rem(tick, 8) == 0, do: Jobs.refresh(s), else: s

    polling = match?(%{kind: :sessions}, s.menu) && rem(tick, 12) == 0

    if polling ||
         (s.subscription &&
            (s.directory_dirty || (s.attention + s.other_runs > 0 && rem(tick, 40) == 0))) do
      case Client.directory(s.endpoint, s.id) do
        {:ok, rows} ->
          others = Enum.reject(rows, &(&1.id == s.id))

          menu =
            if match?(%{kind: :sessions}, s.menu),
              do: Menu.refresh(s.menu, Menu.sessions(rows, s.id)),
              else: s.menu

          %{
            s
            | attention: Enum.count(others, &(&1.status == "approval")),
              other_runs: Enum.count(others, &(&1.status in ["running", "background"])),
              menu: menu,
              directory_dirty: false
          }

        _ ->
          %{s | directory_dirty: false}
      end
    else
      s
    end
  end

  # The terminal handles repainting. Passing this to the editor would
  # reset the scroll offset and any in-progress history recall.
  def key(s, :redraw), do: s

  def key(s, :quit) do
    Norn.Yggdrasil.stop(s.viewer)
    if s.subscription, do: Client.unsubscribe(s.subscription)
    if s.job, do: Task.shutdown(s.job, :brutal_kill)
    :quit
  end

  def key(s, key) when key in [:page_up, :page_down, :wheel_up, :wheel_down],
    do: key(s, {key, {80, 24}})

  def key(s, {key, size}) when key in [:page_up, :page_down, :wheel_up, :wheel_down] do
    step = if key in [:wheel_up, :wheel_down], do: 3, else: 6
    delta = if key in [:page_up, :wheel_up], do: step, else: -step

    cond do
      match?(%{kind: {:edit, _}}, s.menu) -> %{s | scroll: max(0, s.scroll - delta)}
      match?(%{kind: {:job, _}}, s.menu) -> %{s | scroll: max(0, s.scroll + delta)}
      s.menu -> s
      s.approval -> %{s | scroll: Norn.TUI.View.review_offset(s, size, key)}
      true -> Conversation.scroll(s, size, delta)
    end
  end

  def key(%{approval: nil, menu: nil} = s, :output),
    do: %{s | expanded_output: not s.expanded_output, scroll: 0}

  def key(s, :output), do: s

  def key(s, :sessions) when not is_nil(s.id) or s.endpoint != :local do
    if s.job, do: Task.shutdown(s.job, :brutal_kill)
    command(%{s | menu: nil, job: nil, decision: ""}, "sessions")
  end

  def key(%{menu: m} = s, key) when not is_nil(m), do: menu_key(s, m, key)

  def key(%{entry: entry, approval: nil} = s, key) when not is_nil(entry) do
    case Composer.edit_command(s, key) do
      {:command, s, "run", args} -> Jobs.run(s, args)
      {:command, s, "steer", args} -> steer(s, args, :command)
      {:command, s, name, args} -> command(s, name <> " " <> args)
      updated -> updated
    end
  end

  def key(%{run: ref} = s, key) when not is_nil(ref) and key in [:escape, :interrupt] do
    case request(s, "cancel", %{"run" => ref}) do
      :ok -> %{s | notice: "Cancelling…"}
      {:error, reason} -> fail(s, reason)
    end
  end

  def key(%{approval: {name, id, _}} = s, :tab) when name in ["replace_text", "apply_patch"] do
    if s.preview do
      %{s | preview: nil, decision: "", scroll: 0}
    else
      preview =
        case request(s, "proposal", %{"request" => id}) do
          {:ok, data} ->
            "Proposed change · #{inspect(data.path)}\n#{data.preview}"

          {:error, reason} ->
            "Preview unavailable · #{ProviderCLI.error(reason)}\n" <> elem(s.approval, 2)
        end

      %{s | preview: preview, decision: "", scroll: 0}
    end
  end

  def key(%{approval: {name, request, _}} = s, :enter) do
    decision = Approval.decision(s)
    cleared = %{s | approval: nil, preview: nil, decision: "", scroll: 0, notice: nil}

    case request(s, to_string(decision), %{"request" => request}) do
      :ok ->
        label =
          case decision do
            :always -> "always allow · this session"
            :grant -> "folder allowed · this session"
            other -> to_string(other)
          end

        log(cleared, :event, "#{name} · #{label}")

      {:error, reason} when reason in [:stale_request, "stale_request"] ->
        fail(cleared, "This request is no longer pending.")

      {:error, reason} ->
        notice =
          if decision == :always and reason in [:invalid_request, "invalid_request"],
            do: "Always needs a newer service · Y once or N deny",
            else: "Decision failed · #{ProviderCLI.error(reason)} · retry or Esc"

        %{s | decision: "", notice: notice}
    end
  end

  def key(%{approval: a} = s, key) when not is_nil(a),
    do: Approval.select(s, key)

  def key(%{run: ref} = s, :tab) when not is_nil(ref), do: steer(s, Composer.prompt(s), :prompt)
  def key(s, :models), do: command(s, "model")
  def key(%{id: id} = s, :history) when is_binary(id), do: History.open(s)
  def key(%{id: nil, endpoint: {:socket, _}} = s, :commands), do: show(s, Menu.start_commands())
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

  def key(s, key) when key in [:up, :down], do: Composer.move(s, key)

  # The message editor is always data, even if a paste, recall or queued
  # message starts with a slash. The palette routes commands separately.
  def key(s, :enter) do
    case Composer.prompt(s) do
      "" -> s
      _ when is_nil(s.id) -> show(s, provider_menu(s))
      _ when is_nil(s.subscription) -> fail(s, "Reconnect with /sessions before sending.")
      prompt -> submit(s, prompt)
    end
  end

  def key(s, key), do: insert(s, key)

  defp menu_key(%{id: nil, endpoint: {:socket, _}} = s, %{kind: :providers, query: ""}, "/"),
    do: key(%{s | menu: nil}, :commands)

  defp menu_key(s, %{kind: {:job, id}}, key), do: Jobs.key(s, id, key)
  defp menu_key(s, %{kind: {:edit, id}}, key), do: Review.key(s, id, key)
  defp menu_key(s, %{kind: {:undo, id}}, key), do: Review.confirm(s, id, key)

  defp menu_key(s, %{kind: {:copy_dialogue, _, _, _}}, key)
       when key not in [:up, :down, :enter, :escape, :interrupt], do: s

  defp menu_key(s, %{kind: {:past_prompt, _, cursors}}, :left), do: History.open(s, cursors)

  defp menu_key(s, menu, key) when key in [:escape, :interrupt] do
    if s.job, do: Task.shutdown(s.job, :brutal_kill)
    s = %{s | job: nil, menu: nil, scroll: 0}

    if (match?({:models, _, _}, menu.kind) or menu.kind in [:sessions, :saved]) and is_nil(s.id),
      do: show(s, provider_menu(s)),
      else: s
  end

  defp menu_key(s, %{kind: {:models, _, {:handoff, turn}}}, :left) do
    if s.job, do: Task.shutdown(s.job, :brutal_kill)
    History.providers(%{s | job: nil}, turn)
  end

  defp menu_key(s, %{kind: {:models, _, _}}, :left) do
    if s.job, do: Task.shutdown(s.job, :brutal_kill)
    show(%{s | job: nil}, provider_menu(s))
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
              "auto",
              "switch",
              "tree",
              "run",
              "jobs",
              "changes",
              "rename",
              "resume",
              "steer",
              "queue",
              "fork",
              "save",
              "workspace",
              "remember",
              "forget",
              "merge",
              "diff"
            ] do
    begin_command(s, cmd)
  end

  defp menu_key(s, %{kind: :commands, query: cmd}, " ")
       when cmd in ["model", "provider", "files", "file", "skill", "skills"],
       do: command(%{s | menu: nil}, cmd)

  defp menu_key(s, %{query: "", kind: :commands} = m, "/"),
    do: insert(menu_key(s, m, :escape), "//")

  defp menu_key(s, %{query: "", kind: kind} = m, key)
       when {kind, key} in [{:skills, "$"}, {:files, "@"}, {:workspace, "@"}],
       do: insert(menu_key(s, m, :escape), key)

  defp menu_key(s, %{query: ""} = m, :backspace), do: menu_key(s, m, :escape)

  defp menu_key(s, m, key) do
    {query, _} = Input.edit({m.query, ""}, key)
    %{s | menu: Menu.filter(m, String.replace(query, "\n", " "))}
  end

  defp choose(s, :providers, "Sessions"), do: command(s, "sessions")
  defp choose(s, :providers, "Resume"), do: saved(s)
  defp choose(s, :providers, "Yggdrasil"), do: command(s, "tree")
  defp choose(s, :providers, provider), do: models(s, provider)

  defp choose(s, {:history, nav}, label), do: History.select(s, nav, label)
  defp choose(s, {:past_prompt, _, cursors}, "Back"), do: History.open(s, cursors)

  defp choose(s, {:past_prompt, item, _}, action) when action in ["Recall", "Insert"],
    do: History.recall(s, item)

  defp choose(s, {:past_prompt, item, _}, "Handoff"), do: History.providers(s, item.turn)

  defp choose(s, {:past_prompt, item, _}, action) when action in ["Revise", "Branch"] do
    turn = if action == "Revise", do: item.turn - 1, else: item.turn
    next = switch(s, request(s, "branch", %{"turn" => turn}))
    if action == "Revise" and next.id != s.id, do: History.recall(next, item), else: next
  end

  defp choose(s, {:handoff, turn}, provider), do: models(s, provider, {:handoff, turn})

  defp choose(s, {:models, provider, {:handoff, turn}}, model),
    do: History.confirm(s, provider, model, turn)

  defp choose(s, {:copy_dialogue, _, _, _}, "Cancel"), do: s

  defp choose(s, {:copy_dialogue, provider, model, turn}, "Continue") do
    next =
      switch(
        s,
        request(s, "handoff", %{"provider" => provider, "model" => model, "turn" => turn})
      )

    if next.id == s.id,
      do: next,
      else: %{next | notice: "Dialogue copied · next prompt shares it with #{provider}"}
  end

  defp choose(s, {:models, provider, _}, model) do
    if current?(s, provider, model), do: s, else: open(s, provider, model)
  end

  defp choose(s, :commands, label), do: command(s, label)
  defp choose(s, :sessions, id), do: switch(s, {:ok, id})
  defp choose(s, :archive, "Cancel"), do: s

  defp choose(s, :archive, "Archive") do
    case Client.live(s.endpoint, s.id, "archive") do
      :ok ->
        if s.subscription, do: Client.unsubscribe(s.subscription)

        fresh = %__MODULE__{
          config: [],
          endpoint: s.endpoint,
          providers: s.providers,
          viewer: s.viewer,
          drafts: Map.delete(s.drafts, s.id),
          access: "Archived · /resume to reopen"
        }

        command(fresh, "sessions")

      {:error, reason} ->
        fail(s, reason)
    end
  end

  defp choose(s, :workspaces, id), do: switch(s, {:ok, id})
  defp choose(s, :saved, id), do: switch(s, Client.resume(s.endpoint, s.id, id))
  defp choose(s, :jobs, id), do: Jobs.open(s, id)
  defp choose(s, :edits, id), do: Review.open(s, id)
  defp choose(s, {:stop_job, id}, "Keep"), do: Jobs.open(s, id)
  defp choose(s, {:stop_job, id}, "Stop"), do: Jobs.stop(s, id)

  defp choose(s, :queue, action) when action in ["Pause", "Resume", "Clear all"],
    do:
      command(
        s,
        "queue " <> if(action == "Clear all", do: "clear", else: String.downcase(action))
      )

  defp choose(s, :queue, id) do
    case Enum.find(s.queue.items, &(&1.id == id)) do
      nil -> fail(s, "This message already left the queue.")
      item -> show(s, Menu.item(item))
    end
  end

  defp choose(s, {:queued, _}, "Keep"), do: s

  defp choose(s, {:queued, _}, "Edit") when s.draft != {"", ""} or s.context != [],
    do: fail(s, "Finish your draft before editing a queued message.")

  defp choose(s, {:queued, item}, action) do
    case request(s, "dequeue", %{"item" => item.id}) do
      :ok when action == "Edit" ->
        files = Enum.map(item.files, &{:files, &1})
        skills = Enum.map(item.skills, &{:skills, &1})

        %{
          s
          | draft: {History.literal(item.prompt), ""},
            context: skills ++ files,
            notice: "Removed from queue · edit and resend"
        }

      :ok ->
        %{s | notice: "Removed from queue"}

      {:error, reason} ->
        fail(s, reason)
    end
  end

  defp choose(s, :clear_queue, "Keep"), do: s
  defp choose(s, :clear_queue, "Clear"), do: queue_action(s, "clear_queue")

  defp choose(s, {:permissions, _}, "directory"), do: command(s, "workspace")

  defp choose(s, {:permissions, dir}, "isolated · " <> engine) do
    changed(
      s,
      request(s, "permissions", %{
        "workspace" => dir,
        "mode" => "isolated",
        "container_engine" => String.downcase(engine)
      })
    )
  end

  defp choose(s, {:permissions, dir}, mode), do: grant(s, dir, mode)
  defp choose(s, :approvals, choice), do: approvals(s, String.downcase(choice))
  defp choose(s, :memory, "View"), do: notes(s, false)
  defp choose(s, :memory, "Forget"), do: notes(s, true)

  defp choose(s, :memory, scope) when scope in ["Global", "Project"],
    do:
      begin_command(
        s,
        "remember",
        String.downcase(scope) <> " ",
        "Enter KEY followed by the note"
      )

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

  defp command(s, "provider"), do: show(s, provider_menu(s))
  defp command(%{selection: nil} = s, "model"), do: command(s, "provider")
  defp command(s, "model"), do: models(s, s.selection.provider)

  defp command(%{id: nil, endpoint: {:socket, _}} = s, cmd)
       when cmd in ~w(skill skills file files),
       do:
         show(s, %{
           provider_menu(s)
           | error: "Start a chat or press Ctrl-S to switch before attaching context."
         })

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
  defp command(s, "details"), do: key(s, :output)
  defp command(s, "quit"), do: key(s, :quit)

  defp command(s, "help") do
    log(s, :event, """
    /  commands    Ctrl-P  models    Ctrl-K  commands while editing
    $  skills      @  files         Repeat $$ or @@ for a literal symbol
    ↑↓  recall     Alt-Enter  newline    Ctrl-U  clear input
    Wheel or PgUp/PgDn  scroll    Esc  close picker or stop run    Ctrl-D  exit
    Ctrl-O or /details  show tool calls, recent output and full code blocks
    While running, Enter queues a follow-up and Tab steers with plain text.
    /queue  edit, pause or resume pending messages    /cancel  stop this turn
    Ctrl-S  live sessions    /rename NAME    /resume  saved chats    /archive  put away
    /tree  open Yggdrasil    /tree link  private URL    /tree stop
    Ctrl-R  search prompts to recall, revise or branch    /handoff  copy dialogue
    /run COMMAND  request a background job    /jobs  inspect and stop jobs
    /changes  inspect a text edit    u  review undo
    /context  message budget and limits    /usage  provider reports
    /doctor  check this runtime and session offline
    Select a skill or file again to remove it. /clear removes all selections.
    /workspace DIR   /permissions   /tools   /memory
    /auto  review risky actions, ask every time or clear remembered approvals
    /decisions  inspect recent permissions and reviewer decisions
    At review, Y yes once, N no, A exact request, S folder for this session when offered. Enter confirms.
    /fork DIR   /environments   /diff   /merge CHILD_ID PATH
    /model starts fresh. /sessions returns to earlier conversations.
    """)
  end

  defp command(s, "new " <> args) do
    case String.split(args) do
      [provider, model] -> models(s, provider, model)
      _ -> %{s | notice: "Use /new PROVIDER MODEL or /model"}
    end
  end

  defp command(%{id: nil} = s, cmd)
       when cmd not in ["tree", "tree control", "tree link", "tree stop", "sessions", "resume"],
       do: show(s, provider_menu(s))

  defp command(s, "run"),
    do: begin_command(s, "run", "", "Background job · review before launch")

  defp command(s, "jobs"), do: Jobs.list(s)
  defp command(s, "jobs " <> id), do: Jobs.open(s, id)
  defp command(s, "changes"), do: Review.list(s)
  defp command(s, "changes " <> id), do: Review.open(s, id)
  defp command(s, "cancel"), do: if(s.run, do: key(s, :escape), else: fail(s, "No active turn."))
  defp command(s, "steer"), do: begin_command(s, "steer")

  defp command(s, "queue") do
    case request(s, "queue") do
      {:ok, %{items: [], paused: false} = queue} ->
        %{s | queue: queue, notice: "Queue empty · /queue pause to hold new messages"}

      {:ok, queue} ->
        show(%{s | queue: queue}, Menu.queue(queue))

      {:error, reason} ->
        fail(s, reason)
    end
  end

  defp command(s, "queue " <> action) when action in ["pause", "resume"],
    do: queue_action(s, action <> "_queue")

  defp command(s, "queue clear"),
    do:
      show(
        s,
        Menu.new(:clear_queue, "Clear all pending messages?", [
          {"Keep", ""},
          {"Clear", "Leave the current turn running"}
        ])
      )

  defp command(s, cmd) when cmd in ["memory", "remember", "forget"], do: memory_command(s, cmd)
  defp command(s, "remember " <> _ = cmd), do: memory_command(s, cmd)
  defp command(s, "forget " <> _ = cmd), do: memory_command(s, cmd)
  defp command(s, "permissions"), do: permissions(s, s.root || File.cwd!())
  defp command(s, "workspace " <> dir), do: permissions(s, Path.expand(dir))
  defp command(s, "auto"), do: show(s, Menu.approvals(s.config[:auto], s.remembered))
  defp command(s, "auto on"), do: approvals(s, "auto")
  defp command(s, "auto off"), do: approvals(s, "ask")
  defp command(s, "auto reset"), do: approvals(s, "reset")
  defp command(s, "auto " <> _), do: fail(s, "Use /auto on, /auto off or /auto reset")

  defp command(s, "doctor") do
    case request(s, "doctor") do
      {:ok, report} -> log(%{s | scroll: 0}, :event, Norn.Doctor.render(report))
      {:error, reason} -> fail(s, reason)
    end
  end

  defp command(s, "decisions") do
    case request(s, "info", %{"history" => "none"}) do
      {:ok, info} -> log(%{s | scroll: 0}, :event, Norn.Feedback.decisions(info))
      {:error, reason} -> fail(s, reason)
    end
  end

  defp command(s, "tools") do
    case request(s, "info", %{"history" => "none"}) do
      {:ok, info} -> show_tools(project(s, info))
      {:error, reason} -> fail(s, reason)
    end
  end

  defp command(s, "earlier"), do: Conversation.earlier(s)
  defp command(s, "history"), do: History.open(s)
  defp command(s, "handoff"), do: History.handoff(s)

  defp command(s, "tree stop") do
    Norn.Yggdrasil.stop(s.viewer)
    %{s | viewer: nil, notice: "Yggdrasil stopped"}
  end

  defp command(s, "tree link") do
    case Norn.Yggdrasil.link(s.viewer) do
      {:ok, url} -> %{s | notice: {:viewer_link, url}}
      :unavailable -> %{s | viewer: nil, notice: "Use /tree to start Yggdrasil."}
    end
  end

  defp command(s, cmd) when cmd in ["tree", "tree control"] do
    case Norn.Yggdrasil.companion(s.endpoint, s.id) do
      {:ok, viewer} ->
        Norn.Yggdrasil.stop(s.viewer)
        send(self(), {:open_viewer, viewer})
        s = if is_nil(s.id), do: command(s, "sessions"), else: s
        %{s | viewer: viewer, notice: "Yggdrasil · Live control · /tree link · /tree stop"}

      {:error, reason} ->
        fail(s, reason)
    end
  end

  defp command(s, "tree " <> _),
    do: %{s | notice: "Use /tree, /tree link or /tree stop"}

  defp command(s, "sessions") do
    case Client.directory(s.endpoint, s.id) do
      {:ok, rows} -> show(s, Menu.sessions(rows, s.id))
      {:error, reason} -> fail(s, reason)
    end
  end

  defp command(s, "resume"), do: saved(s)
  defp command(s, "resume " <> target), do: switch(s, Client.resume(s.endpoint, s.id, target))
  defp command(s, "rename"), do: begin_command(s, "rename")

  defp command(s, "archive") do
    cond do
      s.endpoint == :local ->
        fail(s, "Only shared sessions can be archived.")

      s.draft != {"", ""} or s.context != [] ->
        fail(s, "Clear the draft before archiving.")

      true ->
        show(
          s,
          Menu.new(:archive, "Archive for all clients?", [
            {"Cancel", "Keep this session live"},
            {"Archive", "Keep history · release workspace access and undo records"}
          ])
        )
    end
  end

  defp command(s, "rename " <> name) do
    case request(s, "rename", %{"name" => name}) do
      :ok -> %{s | name: String.trim(name), notice: "Conversation renamed"}
      {:error, reason} -> fail(s, reason)
    end
  end

  defp command(s, "environments"), do: environments(s, :workspaces)
  defp command(s, "diff"), do: environments(s, :diff)
  defp command(s, "diff " <> id), do: diff(s, id)
  defp command(s, "merge " <> args), do: merge(s, args)

  defp command(s, cmd) when cmd in ["context", "usage"] do
    case request(s, "context") do
      {:ok, info} ->
        text =
          if cmd == "usage", do: ProviderCLI.usage(info.usage), else: ProviderCLI.context(info)

        log(%{s | scroll: 0}, :event, text)

      {:error, reason} ->
        fail(s, reason)
    end
  end

  defp command(s, "new"), do: open(s, s.selection.provider, s.selection.model)
  defp command(s, "branch"), do: switch(s, request(s, "branch"))

  defp command(s, cmd) when cmd in ["fork", "save", "workspace", "merge"],
    do: begin_command(s, cmd)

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

  defp saved(s) do
    local? = s.endpoint == :local

    load(s, Menu.saved([], local?), fn ->
      with {:ok, rows} <- Client.saved(s.endpoint, s.id),
           {:ok, live} <- if(local?, do: {:ok, []}, else: Client.directory(s.endpoint, s.id)) do
        Menu.saved(Enum.uniq_by(live ++ rows, & &1.id), local?)
      end
    end)
  end

  defp show_tools(s) do
    grouped = Enum.group_by(s.grants, fn {_, policy} -> to_string(policy) end, &elem(&1, 0))

    names =
      for {key, label} <- [
            {"allow", "Allowed"},
            {"auto", "Auto · checks each request"},
            {"ask", "Ask"},
            {"deny", "Denied"}
          ],
          tools = grouped[key] do
        label <> "  ·  " <> Enum.join(Enum.sort(tools), "   ")
      end
      |> Enum.join("\n")

    extra =
      if s.skills.entries != %{} and s.config[:mode] != "chat",
        do: "\nSkill resources appear when a selected skill declares them.",
        else: ""

    folders = for item <- s.folder_grants, into: "", do: "\n" <> Norn.Feedback.folder(item)

    exceptions =
      for {tool, count} <- Enum.sort(s.remembered), into: "" do
        if tool in ["preview", "export"],
          do: "\nFolder grants · #{tool} · #{count} · /auto reset to clear",
          else: "\nAlways allow · #{tool} · #{count} exact matches · /auto reset to clear"
      end

    log(
      s,
      :event,
      "#{s.access}\n" <>
        if(names == "", do: "No base tools. Use /permissions.", else: names) <>
        exceptions <> folders <> extra
    )
  end

  defp approvals(s, mode) do
    with :ok <- request(s, "approvals", %{"mode" => mode}),
         {:ok, info} <- request(s, "info", %{"history" => "none"}) do
      label = if info.auto, do: "Auto · review risky actions", else: "Ask · review every tool"
      %{project(s, info) | notice: label <> " · remembered approvals cleared"}
    else
      {:error, reason} -> fail(s, reason)
    end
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

  defp note_command(s, cmd), do: begin_command(s, cmd)

  defp permissions(s, dir) do
    container = s.root == dir and s.backend in ["podman", "docker"]
    engine = if container, do: s.backend, else: s.config[:container_engine] || "podman"
    show(s, Menu.permissions(dir, container, dir == s.root and !container, engine))
  end

  defp grant(s, dir, mode),
    do: changed(s, request(s, "permissions", %{"workspace" => dir, "mode" => mode}))

  defp memory(s, enabled), do: changed(s, request(s, "memory", %{"enabled" => enabled}))

  defp changed(s, {:ok, id}) when id == s.id do
    case request(s, "info", %{"history" => "none"}) do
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
    parent = if s.origin && kind == :workspaces, do: [{s.origin, "Parent workspace"}], else: []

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

  defp queue_action(s, action) do
    case request(s, action) do
      :ok -> %{s | notice: nil}
      {:error, reason} -> fail(s, reason)
    end
  end

  defp steer(s, prompt, source) do
    cond do
      !s.run ->
        fail(s, "No active turn to steer.")

      prompt == "" ->
        fail(s, "Type a correction, then press Tab.")

      source == :prompt and s.context != [] ->
        fail(s, "Steering takes text only. Enter queues a turn with files or skills.")

      true ->
        case request(s, "steer", %{"prompt" => prompt, "run" => s.run}) do
          {:ok, _} when source == :command ->
            %{s | history: [{prompt, []} | s.history], recall: nil}

          {:ok, _} ->
            sent(s, prompt)

          {:error, reason} ->
            fail(s, reason)
        end
    end
  end

  defp submit(s, prompt) do
    names = Keyword.get_values(s.context, :skills)
    files = Keyword.get_values(s.context, :files)
    op = if s.run || s.queue.paused, do: "enqueue", else: "submit"

    case request(s, op, %{"prompt" => prompt, "skills" => names, "files" => files}) do
      {:ok, _} when op == "enqueue" ->
        sent(s, prompt)

      {:ok, ref} ->
        s = sent(s, prompt)
        log(Conversation.start(s, ref), :user, prompt)

      {:error, reason} ->
        fail(s, reason)
    end
  end

  defp progress(s, {:approval, key, name, args}) do
    if s.job, do: Task.shutdown(s.job, :brutal_kill)

    {question, folder} =
      Norn.Feedback.ticket(name, args, key, {s.endpoint, s.id}, &Approval.fields/1)

    %{
      s
      | approval: {name, key, question},
        folder_grant: folder,
        preview: nil,
        notice: nil,
        scroll: 0,
        decision: "",
        job: nil,
        menu: nil
    }
  end

  defp progress(%{approval: {_, key, _}} = s, {:approval_resolved, key, _}),
    do: %{s | approval: nil, preview: nil, decision: "", scroll: 0, notice: nil}

  defp progress(s, {:steered, _, prompt}), do: log(s, :user, prompt)

  defp progress(s, {:context, report}) do
    previous = s.model_context
    s = %{s | model_context: report}

    if (report.omitted > 0 or report.clipped > 0) and
         (is_nil(previous) or
            {previous.omitted, previous.clipped} != {report.omitted, report.clipped}) do
      log(
        s,
        :event,
        "Context · #{report.omitted} messages omitted · #{report.clipped} results clipped · /context"
      )
    else
      s
    end
  end

  defp progress(s, {:usage, report}), do: %{s | usage: Norn.Usage.add(s.usage, report)}

  defp progress(s, {:review_started, name, mode}),
    do: log(s, :event, "AI review · #{name} · #{mode}")

  defp progress(s, {:agent_progress, text}), do: log(s, :event, text)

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

    Conversation.started(s, name, args)
  end

  defp progress(s, {:tool_finished, "create_environment", {:ok, _}}) do
    log(s, :event, "Child created · /environments to switch")
  end

  # A direct invocation sends the same result again in :finished.
  defp progress(%{action: name} = s, {:tool_finished, name, _})
       when name in ["bash", "run_command", "run_host_command"], do: s

  defp progress(s, {:tool_finished, name, result})
       when name in ["bash", "run_command", "run_host_command"],
       do: Conversation.output(s, result)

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
       do: Conversation.changed(s, name, result)

  defp progress(s, {:tool_finished, name, {:ok, _}}), do: Conversation.read(s, name)

  defp progress(s, {:tool_finished, name, {:error, reason}}),
    do: log(s, :error, "#{name} · #{ProviderCLI.error(reason)}")

  defp progress(%{action: name} = s, {:finished, result}) when is_binary(name) do
    s = %{
      s
      | run: nil,
        action: nil,
        approval: nil,
        preview: nil,
        activity: Norn.Activity.new(),
        decision: ""
    }

    case result do
      _ when name in ["bash", "run_command", "run_host_command"] -> Conversation.output(s, result)
      {:ok, _} when name in ["start_job", "start_container_job"] -> s
      {:ok, text} -> log(s, :event, Norn.Feedback.clip(text))
      {:error, reason} -> fail(s, reason)
    end
  end

  defp progress(s, {:finished, result}) do
    s = %{
      s
      | run: nil,
        approval: nil,
        preview: nil,
        activity: Norn.Activity.new(),
        decision: "",
        notice: nil
    }

    case result do
      {:ok, text} ->
        log(s, :assistant, text)

      {:error, reason} when reason in [:cancelled, "cancelled"] ->
        log(s, :event, "Cancelled · ↑ recalls your prompt")

      {:error, reason} ->
        log(s, :error, ProviderCLI.error(reason) <> "  ↑ recall")
    end
  end

  defp progress(s, _), do: s

  defp fail(s, reason), do: %{s | notice: ProviderCLI.error(reason)}
  defp log(s, role, text), do: %{s | log: [{role, text} | s.log]}
end
