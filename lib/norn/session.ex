defmodule Norn.Session do
  @moduledoc false
  use GenServer, restart: :temporary
  alias Norn.{Activity, Approval, Directory, Edits, Inbox, JobSet, Journal, Transcript}

  def start_link({id, _, _, _} = args) do
    GenServer.start_link(__MODULE__, args,
      name: {:via, Registry, {Norn.Registry, {:session, id}}}
    )
  end

  @impl true
  def init({id, config, history, recovered}) do
    Process.flag(:trap_exit, true)
    if config.origin, do: Registry.register(Norn.Registry, {:offspring, config.origin, id}, nil)

    state = %{
      id: id,
      config: config,
      sequence: System.unique_integer([:positive, :monotonic]),
      merged: if(recovered, do: recovered.merged, else: 0),
      history: history,
      env_ref: if(config.environment, do: Process.monitor(config.environment)),
      owner_ref: if(config.owner, do: Process.monitor(config.owner)),
      run: nil,
      queue: if(recovered, do: Inbox.settle(recovered.queue, false), else: Inbox.new()),
      jobs: if(recovered, do: recovered.jobs, else: []),
      edits: [],
      edit_token: make_ref(),
      command_count: 0,
      approval: nil,
      reviewing: nil,
      decisions: [],
      remembered: MapSet.new(),
      exports: %{},
      observers: %{},
      context: recovered && recovered.context,
      usage: (recovered && recovered.usage) || Norn.Usage.new(),
      last: recovered && recovered.last
    }

    result =
      if recovered,
        do: Journal.Retention.recover(config.store, id),
        else: Journal.create(config.store, id, config, history)

    case result do
      :ok ->
        if config.environment,
          do: :ok = Norn.Environment.lease(config.environment, config.managed_environment)

        if recovered && recovered.pending do
          delta = Journal.interrupted(recovered.pending)

          :ok =
            Journal.append(config.store, id, "finished", %{
              ok: false,
              error: "interrupted",
              messages: delta
            })

          {:ok,
           Directory.track(%{state | history: history ++ delta, last: {:error, :interrupted}})}
        else
          {:ok, Directory.track(state)}
        end

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call({:info, mode}, _, s), do: {:reply, snapshot(s, mode), s}

  def handle_call(:archive, _, s) do
    cond do
      !s.config.store -> {:reply, {:error, :ephemeral_history}, s}
      s.run -> {:reply, {:error, :busy}, s}
      s.queue.items != [] -> {:reply, {:error, :queue_pending}, s}
      JobSet.running?(s.jobs) -> {:reply, {:error, :jobs_running}, s}
      Norn.children(s.id) != [] -> {:reply, {:error, :live_forks}, s}
      true -> {:stop, :normal, :ok, s}
    end
  end

  def handle_call({:transcript, before, scope}, _, s),
    do: {:reply, Transcript.page(s.history, before, scope), s}

  def handle_call({:rename, name}, _, s) do
    record(s, "renamed", %{name: name})
    notify(s, {:renamed, name})
    {:reply, :ok, Directory.update(put_in(s.config.name, name))}
  end

  def handle_call(:settings, _, %{run: nil} = s),
    do: {:reply, {:ok, Norn.Access.settings(s.config, s.history)}, s}

  def handle_call(:settings, _, s), do: {:reply, {:error, :busy}, s}

  def handle_call({:memory, _}, _, %{run: run} = s) when not is_nil(run),
    do: {:reply, {:error, :busy}, s}

  def handle_call({:memory, enabled}, _, s) do
    case Norn.Access.memory(s.config, enabled) do
      {:ok, config} ->
        notify(s, :settings_changed)

        {:reply, {:ok, s.id},
         Directory.update(%{s | config: config, remembered: MapSet.new(), exports: %{}})}

      err ->
        {:reply, err, s}
    end
  end

  def handle_call({:permissions, env, mode, memory, catalog, managed}, _, s) do
    cond do
      s.run != nil ->
        {:reply, {:error, :busy}, s}

      JobSet.running?(s.jobs) ->
        {:reply, {:error, :jobs_running}, s}

      s.config.environment != env and s.config.environment != nil ->
        {:reply, {:error, :different_workspace}, s}

      true ->
        managed = s.config.managed_environment || (s.env_ref == nil and managed == true)
        if env && !s.env_ref, do: :ok = Norn.Environment.lease(env, managed)

        config = %{
          s.config
          | mode: mode,
            catalog: catalog,
            memory: memory,
            environment: env,
            managed_environment: managed
        }

        monitor = s.env_ref || if(env, do: Process.monitor(env))
        notify(s, :settings_changed)

        {:reply, :ok,
         Directory.update(%{
           s
           | config: config,
             env_ref: monitor,
             remembered: MapSet.new(),
             exports: %{}
         })}
    end
  end

  def handle_call({:attach, mode}, {pid, _}, s) do
    observers = Map.put_new_lazy(s.observers, pid, fn -> Process.monitor(pid) end)
    {:reply, {:ok, snapshot(s, mode)}, %{s | observers: observers}}
  end

  def handle_call({:monitor, mode}, from, s) do
    {:reply, {:ok, info}, s} = handle_call({:attach, mode}, from, s)
    {:reply, {:ok, info, self()}, s}
  end

  def handle_call(:detach, {pid, _}, s) do
    {ref, observers} = Map.pop(s.observers, pid)
    if ref, do: Process.demonitor(ref, [:flush])
    {:reply, :ok, %{s | observers: observers}}
  end

  def handle_call(:branch, _, %{run: nil} = s), do: {:reply, {:ok, s.config, s.history}, s}
  def handle_call(:branch, _, s), do: {:reply, {:error, :busy}, s}

  # Calls travel from child to ancestor only. Serialize the import with both
  # sessions, so a permission downgrade cannot race a write to the parent.
  def handle_call({:changes, expected, paths}, _, s) do
    origin = s.config.origin
    env = s.config.environment

    result =
      cond do
        expected != nil and origin != expected -> {:error, :not_a_child}
        s.run -> {:error, :busy}
        !env -> {:error, :no_environment}
        !origin -> {:error, :not_forked}
        paths == :all -> Norn.Environment.changes(env, paths)
        true -> Norn.import_changes(origin, s.id, env, paths)
      end

    case result do
      {:ok, [_ | _] = files} when is_list(paths) ->
        record(s, "files_merged", %{count: length(files)})
        {:reply, result, Directory.update(%{s | merged: s.merged + length(files)})}

      _ ->
        {:reply, result, s}
    end
  end

  def handle_call({:import, child, child_env, paths}, {caller, _}, s) do
    result =
      cond do
        Registry.lookup(Norn.Registry, {:offspring, s.id, child}) != [{caller, nil}] ->
          {:error, :not_a_child}

        s.run ->
          {:error, :busy}

        !Norn.Access.writable?(s.config) ->
          {:error, :parent_read_only}

        true ->
          Norn.Environment.changes(child_env, paths)
      end

    {:reply, result, s}
  end

  # An approved create_environment tool runs inside this session's own
  # task. Other clients must still wait for the current turn to finish.
  def handle_call({:fork, _}, {pid, _}, %{run: %{task: task}} = s) when task.pid != pid,
    do: {:reply, {:error, :busy}, s}

  def handle_call({:fork, _}, _, %{config: %{environment: nil}} = s),
    do: {:reply, {:error, :no_environment}, s}

  def handle_call({:fork, path}, _, s) do
    env = s.config.environment

    result =
      with :ok <- Norn.Environment.snapshot(env, path),
           do: {:ok, s.config, s.history, Norn.Environment.info(env).backend, self()}

    {:reply, result, s}
  end

  def handle_call({:cancel, _}, _, %{run: nil} = s), do: {:reply, {:error, :idle}, s}

  def handle_call({:cancel, expected}, _, s) when is_nil(expected) or s.run.id == expected,
    do: {:reply, :ok, stop_run(s, :cancelled)}

  def handle_call({:cancel, _}, _, s), do: {:reply, {:error, :stale_run}, s}

  def handle_call({:approvals, mode}, _, s) when mode in [:auto, :ask, :reset] do
    auto = if mode == :reset, do: s.config.auto, else: mode == :auto
    record(s, "approvals_changed", %{auto: auto})
    notify(s, :settings_changed)
    s = %{s | config: %{s.config | auto: auto}, remembered: MapSet.new(), exports: %{}}
    {:reply, :ok, Directory.update(interrupt_review(s, :settings_changed))}
  end

  def handle_call({:decision, key, :grant}, _, %{approval: %{id: key, grant: grant} = a} = s)
      when is_map(grant) do
    if Approval.grant(s.config, a.name, a.plan) == grant,
      do: {:reply, :ok, resolve(s, a, :grant)},
      else: {:reply, {:error, :grant_unavailable}, s}
  end

  def handle_call({:decision, key, choice}, _, %{approval: %{id: key} = a} = s)
      when choice in [:allow, :deny, :always] do
    {:reply, :ok, resolve(s, a, choice)}
  end

  def handle_call({:decision, _, _}, _, s), do: {:reply, {:error, :stale_request}, s}

  def handle_call({:proposal, key}, _, %{approval: %{id: key} = approval} = s),
    do: {:reply, Edits.proposal(approval), s}

  def handle_call({:proposal, _}, _, s), do: {:reply, {:error, :stale_request}, s}

  def handle_call(:edits, _, s), do: {:reply, Edits.list(s.config, s.edits), s}
  def handle_call({:edit, id}, _, s), do: {:reply, Edits.detail(s.config, s.edits, id), s}

  def handle_call({:undo, _}, _, %{run: run} = s) when not is_nil(run),
    do: {:reply, {:error, :busy}, s}

  def handle_call({:undo, id}, _, s) do
    record(s, "undo_requested", %{edit: id})

    case Edits.undo(s.config, s.edits, id) do
      {:ok, meta, edits} ->
        record(s, "undone", %{edit: meta})
        notify(s, {:undone, meta})
        {:reply, :ok, %{s | edits: edits}}

      {:error, reason} = error ->
        record(s, "undo_failed", %{edit: id, error: Norn.Protocol.error(reason)})
        {:reply, error, s}
    end
  end

  def handle_call(:jobs, _, s), do: {:reply, {:ok, JobSet.list(s.jobs)}, s}
  def handle_call({:job, id}, _, s), do: {:reply, JobSet.get(s.jobs, id), s}
  def handle_call({:job_pid, id}, _, s), do: {:reply, JobSet.pid(s.jobs, id), s}

  def handle_call({:stop_job, id}, _, s) do
    case JobSet.stop(s.jobs, id) do
      {:ok, jobs} ->
        job = Enum.find(JobSet.list(jobs), &(&1.id == id))
        notify(s, {:job, job})
        {:reply, :ok, %{s | jobs: jobs}}

      error ->
        {:reply, error, s}
    end
  end

  # Only the active task can spend a one-time approval, on the original
  # backend and with exactly the command the user reviewed.
  def handle_call(
        {:launch_job, run, args},
        {pid, _},
        %{run: %{id: run, task: %{pid: pid}, job_grant: {name, args}}} = s
      )
      when is_map(args) do
    s = put_in(s.run.job_grant, nil)

    with true <- Norn.Access.job?(s.config, name),
         {:ok, spec} <- JobSet.prepare(s.jobs, s.config.environment, run, name, args) do
      record(s, "job_started", %{job: spec.meta})

      case JobSet.launch(s.jobs, spec) do
        {:ok, jobs} ->
          notify(s, {:job, spec.meta})

          {:reply, {:ok, spec.meta},
           Directory.update(%{s | jobs: jobs, command_count: s.command_count + 1})}

        {:error, failed, jobs} ->
          {:reply, {:error, :job_unavailable}, finish_job(s, failed, jobs)}
      end
    else
      {:error, _} = error -> {:reply, error, s}
      _ -> {:reply, {:error, :denied}, s}
    end
  end

  def handle_call({:launch_job, _, _}, _, s), do: {:reply, {:error, :denied}, s}

  def handle_call(:queue, _, s), do: {:reply, s.queue, s}

  def handle_call(:pause_queue, _, s) do
    record(s, "queue_paused", %{})
    {:reply, :ok, set_queue(s, Inbox.pause(s.queue, s.queue.error))}
  end

  def handle_call(:resume_queue, _, s) do
    record(s, "queue_resumed", %{})
    state = set_queue(s, Inbox.resume(s.queue)) |> advance()
    reply = if state.queue.error, do: {:error, state.queue.error}, else: :ok
    {:reply, reply, state}
  end

  def handle_call({:dequeue, key}, _, s) do
    sending = s.run && s.run.sending

    cond do
      sending != nil and key in [sending, :all] ->
        {:reply, {:error, :steering_in_flight}, s}

      key == :all ->
        record(s, "queue_cleared", %{})
        {:reply, :ok, set_queue(s, Inbox.new())}

      Enum.any?(s.queue.items, &(&1.id == key)) ->
        record(s, "dequeued", %{item: key})
        {:reply, :ok, set_queue(s, Inbox.drop(s.queue, key))}

      true ->
        {:reply, {:error, :unknown_item}, s}
    end
  end

  def handle_call({:enqueue, :steer, _, _, _}, _, %{run: nil} = s),
    do: {:reply, {:error, :idle}, s}

  def handle_call({:enqueue, :steer, _, _, _}, _, %{run: %{tool: name}} = s)
      when is_binary(name), do: {:reply, {:error, :tool_only}, s}

  def handle_call({:enqueue, _, _, _, expected}, _, s)
      when not is_nil(expected) and expected != s.run.id,
      do: {:reply, {:error, :stale_run}, s}

  def handle_call({:enqueue, kind, text, opts, _}, _, s) do
    with {:ok, _} <- Norn.Turn.prepare(s.config, opts),
         {:ok, item, queue} <- Inbox.push(s.queue, kind, text, opts) do
      record(s, "queued", %{item: item})
      state = set_queue(s, queue)

      state =
        if kind == :steer do
          if Norn.Providers.describe(s.config.model).kind == :agent,
            do: send(s.run.task.pid, :norn_steer)

          if s.approval,
            do: resolve(state, s.approval, :deny),
            else: interrupt_review(state, :steering)
        else
          advance(state)
        end

      {:reply, {:ok, item.id}, state}
    else
      error -> {:reply, error, s}
    end
  end

  def handle_call({:event, id, :take_steering}, _, %{run: %{id: id}} = s) do
    items = Enum.take_while(s.queue.items, &(&1.kind == :steer))
    {:reply, items, Enum.reduce(items, s, &deliver/2)}
  end

  # A remote agent owns its model loop. Reserve a correction until the
  # provider accepts it, so the same input can never also be withdrawn.
  def handle_call({:event, id, :claim_steering}, _, %{run: %{id: id, sending: nil}} = s) do
    if Inbox.steering?(s.queue) do
      item = hd(s.queue.items)
      {:reply, item, put_in(s.run.sending, item.id)}
    else
      {:reply, nil, s}
    end
  end

  def handle_call({:event, id, {:accept_steering, key}}, _, %{run: %{id: id, sending: key}} = s),
    do: {:reply, :ok, deliver(hd(s.queue.items), put_in(s.run.sending, nil))}

  def handle_call({:event, id, :reject_steering}, _, %{run: %{id: id}} = s),
    do: {:reply, :ok, put_in(s.run.sending, nil)}

  def handle_call({:event, id, {:authorize, name, args}}, from, %{run: %{id: id}} = s) do
    handle_call({:event, id, {:authorize, name, args, :untracked}}, from, s)
  end

  def handle_call({:event, id, {:authorize, name, args, plan}}, from, %{run: %{id: id}} = s) do
    # Corrections supersede proposals based on earlier instructions.
    decision =
      if s.run.model_started and Inbox.steering?(s.queue),
        do: {:superseded, :steering},
        else: Approval.check(s, name, args, plan)

    request = %{
      from: from,
      name: name,
      arguments: args,
      plan: plan,
      scope: Approval.scope(name, plan)
    }

    case decision do
      :ask ->
        {:noreply, ask(s, request, :confirmation_required)}

      :review ->
        {:noreply, review(s, request)}

      {action, source} ->
        s = permission(s, request, action, source)
        {:reply, action, grant_job(s, name, args, action)}
    end
  end

  def handle_call({:event, id, {:export_digest, path}}, _, %{run: %{id: id}} = s),
    do: {:reply, Map.get(s.exports, path), s}

  def handle_call({:event, id, {:exported, path, digest}}, _, %{run: %{id: id}} = s),
    do: {:reply, :ok, put_in(s.exports[path], digest)}

  def handle_call({:event, id, {:context, report}}, _, %{run: %{id: id}} = s) do
    notify(s, {:context, report})
    {:reply, :ok, %{s | context: report}}
  end

  def handle_call({:event, id, event}, _, %{run: %{id: id}} = s) do
    if event == :model_started do
      case Norn.Context.budget(s.usage, s.config.limits) do
        :ok -> publish(put_in(s.run.model_started, true), event)
        err -> {:reply, err, s}
      end
    else
      publish(s, event)
    end
  end

  def handle_call({:event, _, _}, _, s), do: {:reply, {:error, :stale_run}, s}

  def handle_call({:invoke, name, args}, _, %{run: nil} = s) do
    case Norn.Tool.validate(s.config.catalog, name, args) do
      :ok ->
        id = Journal.id()
        {:reply, {:ok, id}, start_run(s, s.config, {:tool, name, args}, nil, id)}

      error ->
        {:reply, error, s}
    end
  end

  def handle_call({:invoke, _, _}, _, s), do: {:reply, {:error, :busy}, s}

  def handle_call({:prompt, _, _, _}, _, %{run: run} = s) when not is_nil(run),
    do: {:reply, {:error, :busy}, s}

  def handle_call({:prompt, text, mode, opts}, from, s) do
    with true <- String.valid?(text),
         {:ok, config} <- Norn.Turn.prepare(s.config, opts) do
      id = Journal.id()
      state = start_run(s, config, text, if(mode == :sync, do: from), id)
      if mode == :sync, do: {:noreply, state}, else: {:reply, {:ok, id}, state}
    else
      false ->
        {:reply, {:error, :invalid_prompt}, s}

      error ->
        {:reply, error, s}
    end
  end

  defp permission(s, request, action, source, extra \\ %{}) do
    entry =
      Map.merge(
        %{name: request.name, scope: request.scope, action: action, source: source},
        extra
      )

    record(s, "permission", entry)
    %{s | decisions: [entry | Enum.take(s.decisions, 49)]}
  end

  defp ask(s, request, reason) do
    key = Journal.id()
    grant = Approval.grant(s.config, request.name, request.plan)
    approval = Map.merge(request, %{id: key, reason: reason, grant: grant})

    record(
      s,
      "approval_requested",
      Map.take(approval, [:name, :scope, :arguments, :reason]) |> Map.put(:request, key)
    )

    state = Directory.update(pause_idle(%{s | approval: approval}))
    notify(s, {:approval, key, request.name, request.arguments})
    state
  end

  # The run task is waiting for this exact authorization. The session stays
  # responsive to cancellation and steering while a separate task reviews.
  defp review(s, request) do
    %{model: model, timeout: timeout} = s.config.review
    command = request.arguments["command"]
    intent = if s.run.tool, do: "Direct request to run this command", else: s.run.intent
    skills = s.run.review_skills

    cond do
      Norn.Context.budget(s.usage, s.config.limits) != :ok ->
        ask(s, request, :review_budget)

      byte_size(intent) > 4096 ->
        ask(s, request, :review_context_limit)

      true ->
        task =
          Task.Supervisor.async_nolink(Norn.Runs, fn ->
            Norn.Reviewer.run(model, intent, command, request.scope, skills)
          end)

        timer = Process.send_after(self(), {:review_timeout, task.ref}, timeout)

        record(s, "review_started", %{
          name: request.name,
          scope: request.scope,
          reviewer: Norn.Reviewer.describe(s.config.review)
        })

        notify(s, {:review_started, request.name, s.config.review.mode})
        pause_idle(%{s | reviewing: %{task: task, timer: timer, request: request}})
    end
  end

  defp interrupt_review(%{reviewing: nil} = s, _), do: s

  defp interrupt_review(s, reason) do
    Task.shutdown(s.reviewing.task, :brutal_kill)
    reviewed(s, {:ask, reason, %{}})
  end

  defp reviewed(s, {decision, reason, report}) do
    %{request: request, timer: timer} = s.reviewing
    Process.cancel_timer(timer)
    s = %{s | reviewing: nil}
    {:reply, :ok, s} = publish(s, {:usage, report})

    action =
      cond do
        reason == :steering or Inbox.steering?(s.queue) -> :superseded
        s.config.review.mode == "observe" -> :ask
        true -> decision
      end

    s =
      permission(s, request, action, :reviewer, %{
        recommendation: decision,
        reason: reason,
        mode: s.config.review.mode
      })

    if action == :ask do
      ask(s, request, reason)
    else
      GenServer.reply(request.from, action)
      resume_idle(s)
    end
  end

  defp resolve(s, a, choice) do
    action = if choice == :deny, do: :deny, else: :allow
    source = if choice in [:always, :grant], do: choice, else: :once
    s = permission(s, a, action, source, %{request: a.id, reason: a.reason})

    s =
      if choice in [:always, :grant] do
        notify(s, :settings_changed)

        key =
          if choice == :grant,
            do: Approval.grant_key(a.grant),
            else: Approval.key(a.name, a.arguments, a.plan)

        %{s | remembered: MapSet.put(s.remembered, key)}
      else
        s
      end

    notify(s, {:approval_resolved, a.id, choice})
    GenServer.reply(a.from, action)

    s
    |> grant_job(a.name, a.arguments, action)
    |> Map.put(:approval, nil)
    |> resume_idle()
    |> Directory.update()
  end

  defp grant_job(s, name, args, :allow) when name in ["start_job", "start_container_job"],
    do: put_in(s.run.job_grant, {name, args})

  defp grant_job(s, _, _, _), do: s

  defp deliver(item, s) do
    s =
      update_in(s.run.intent, fn text ->
        if byte_size(text) > 4096, do: text, else: text <> "\nUser correction\n" <> item.prompt
      end)

    event = {:steered, item.id, item.prompt}
    {type, data} = Journal.metric(event)
    record(s, type, data)
    notify(s, event)
    set_queue(s, Inbox.drop(s.queue, item.id))
  end

  defp set_queue(%{queue: queue} = s, queue), do: s

  defp set_queue(s, queue) do
    notify(s, {:queue, queue})
    Directory.update(%{s | queue: queue})
  end

  defp advance(%{run: nil, queue: %{paused: false, items: [item | _]}} = s) do
    with {:ok, config} <- Norn.Turn.prepare(s.config, files: item.files, skills: item.skills),
         :ok <- Norn.Context.budget(s.usage, s.config.limits) do
      s |> start_run(config, item.prompt, nil, item.id) |> set_queue(Inbox.drop(s.queue, item.id))
    else
      {:error, reason} -> set_queue(s, Inbox.pause(s.queue, Norn.Protocol.error(reason)))
    end
  end

  defp advance(s), do: s

  defp start_run(s, config, input, from, id) do
    config =
      config
      |> Norn.Tools.Family.bind(s.id)
      |> Norn.Tools.Jobs.bind(s.id, id)
      |> Map.put(:edit_owner, {self(), s.edit_token, id})

    {text, tool} =
      case input do
        {:tool, name, _} -> {name, name}
        prompt -> {prompt, nil}
      end

    owner = self()

    emit = fn event -> emit(owner, id, event) end

    history = s.history

    run = %{
      id: id,
      from: from,
      prompt: text,
      intent: text,
      review_skills: [],
      tool: tool,
      activity: Activity.new(),
      job_grant: nil,
      model_started: false,
      sending: nil,
      actions: [],
      idle_timer: nil,
      last_progress: nil,
      start: System.monotonic_time(:millisecond)
    }

    state = %{s | run: run, command_count: 0}
    record(state, "started", %{prompt: text, tool: tool})

    task =
      Task.Supervisor.async(Norn.Runs, fn ->
        try do
          Norn.Loop.run(config, history, input, emit)
        catch
          {:halt_run, reason} -> {:error, reason}
        end
      end)

    timer =
      if config.limits.timeout,
        do: Process.send_after(self(), {:deadline, id}, config.limits.timeout)

    state =
      Directory.update(resume_idle(%{state | run: Map.merge(run, %{task: task, timer: timer})}))

    notify(state, if(tool, do: {:action_started, tool}, else: {:started, text}))
    state
  end

  # Validate provider data in the run process, before it can affect the
  # session's journal, observers or the next turn.
  defp emit(owner, id, {:delta, text} = event) do
    checked_text(text)
    send(owner, {:stream, id, event})
    :ok
  end

  defp emit(owner, id, event) do
    event =
      case event do
        {:usage, report} -> {:usage, Norn.Usage.report(report)}
        {:agent_progress, text} -> {:agent_progress, checked_text(text)}
        other -> other
      end

    case GenServer.call(owner, {:event, id, event}, :infinity) do
      {:error, reason} -> throw({:halt_run, reason})
      value -> value
    end
  end

  defp checked_text(text) do
    if is_binary(text) and String.valid?(text),
      do: text,
      else: throw({:halt_run, :invalid_response})
  end

  # The optional hard cap runs independently. Keep one idle alarm in flight
  # across streamed tokens and recheck the latest progress when it fires.
  defp pause_idle(s) do
    if s.run.idle_timer, do: Process.cancel_timer(s.run.idle_timer)
    put_in(s.run.idle_timer, nil)
  end

  defp resume_idle(s) do
    if ms = s.config.limits.idle_timeout do
      s |> progress() |> arm_idle(ms)
    else
      s
    end
  end

  defp arm_idle(s, ms) do
    put_in(s.run.idle_timer, :erlang.start_timer(ms, self(), :idle))
  end

  defp progress(s), do: put_in(s.run.last_progress, System.monotonic_time(:millisecond))

  defp publish(s, :agent_activity), do: {:reply, :ok, progress(s)}

  defp publish(s, event) do
    s = progress(s)
    s = update_in(s.run.activity, &Activity.observe(&1, event))

    s =
      case event do
        {:skills_selected, items} ->
          put_in(s.run.review_skills, Enum.map(items, & &1.name))

        {:tool_started, name, _} when name in ["bash", "run_command", "run_host_command"] ->
          %{s | command_count: s.command_count + 1}

        _ ->
          s
      end

    state =
      case Journal.metric(event) do
        nil ->
          s

        {"model_started", fields} ->
          record(s, "model_started", Map.put(fields, :context, s.context))
          s

        {type, fields} ->
          record(s, type, fields)

          if type in ["tool_started", "tool_finished"] do
            update_in(s.run.actions, &[Map.put(fields, :type, type) | &1])
          else
            s
          end
      end

    # Empty reports count towards coverage and must reach subscribers too.
    notify(state, event)

    case event do
      {kind, "delegate", _} when kind in [:tool_started, :tool_finished] ->
        {:reply, :ok, Directory.update(state)}

      {:usage, report} ->
        {:reply, :ok, %{state | usage: Norn.Usage.add(s.usage, report)}}

      _ ->
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info({:stream, id, {:delta, ""}}, %{run: %{id: id}} = s), do: {:noreply, s}

  def handle_info({:stream, id, event}, %{run: %{id: id}} = s) do
    notify(s, event)
    {:noreply, progress(update_in(s.run.activity, &Activity.observe(&1, event)))}
  end

  def handle_info({:timeout, ref, :idle}, %{run: %{idle_timer: ref}} = s)
      when is_reference(ref) do
    remaining =
      s.run.last_progress + s.config.limits.idle_timeout - System.monotonic_time(:millisecond)

    if remaining > 0,
      do: {:noreply, arm_idle(s, remaining)},
      else: {:noreply, stop_run(s, :idle_timeout)}
  end

  def handle_info({:deadline, id}, %{run: %{id: id}} = s), do: {:noreply, stop_run(s, :timeout)}

  def handle_info({ref, result}, %{reviewing: %{task: %{ref: ref}}} = s) do
    Process.demonitor(ref, [:flush])
    {:noreply, reviewed(s, result)}
  end

  def handle_info({:review_timeout, ref}, %{reviewing: %{task: %{ref: ref}}} = s),
    do: {:noreply, interrupt_review(s, :review_timeout)}

  def handle_info({:DOWN, ref, _, _, _}, %{reviewing: %{task: %{ref: ref}}} = s),
    do: {:noreply, reviewed(s, {:ask, :review_failed, %{}})}

  def handle_info({:edited, token, entry}, %{edit_token: token} = s) do
    meta = Edits.summary(entry)
    :ok = Journal.append(s.config.store, s.id, "edited", %{run: entry.run, edit: meta})
    notify(s, entry.run, {:edited, meta})
    {:noreply, %{s | edits: Edits.remember(s.edits, entry)}}
  end

  def handle_info({ref, result}, %{run: %{task: %{ref: ref}}} = s) do
    Process.demonitor(ref, [:flush])

    case result do
      {:ok, answer, delta} -> {:noreply, finish(s, {:ok, answer}, delta)}
      {:error, _} = err -> {:noreply, finish(s, err, Journal.interrupted(s.run))}
      _ -> {:noreply, finish(s, {:error, :invalid_response}, Journal.interrupted(s.run))}
    end
  end

  def handle_info({:DOWN, ref, _, _, _}, %{env_ref: ref} = s), do: {:stop, :normal, s}
  def handle_info({:DOWN, ref, _, _, _}, %{owner_ref: ref} = s), do: {:stop, :normal, s}

  def handle_info({:DOWN, ref, _, _, reason}, %{run: %{task: %{ref: ref}}} = s),
    do: {:noreply, finish(s, {:error, {:run_crashed, reason}}, Journal.interrupted(s.run))}

  def handle_info({:job_finished, pid, result}, s) do
    case JobSet.complete(s.jobs, pid, result) do
      {:ok, jobs} -> {:noreply, finish_job(s, result, jobs)}
      :stale -> {:noreply, s}
    end
  end

  def handle_info({:DOWN, ref, _, pid, _}, s) do
    case JobSet.down(s.jobs, ref) do
      {:ok, job, jobs} ->
        {:noreply, finish_job(s, job, jobs)}

      :stale ->
        observers =
          if s.observers[pid] == ref, do: Map.delete(s.observers, pid), else: s.observers

        {:noreply, %{s | observers: observers}}
    end
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(reason, s) do
    if s.run, do: stop_run(s, :session_closed)

    if reason == :normal and is_nil(s.run) and s.queue.items == [] and not JobSet.running?(s.jobs) do
      Journal.Retention.close(s.config.store, s.id)
    end

    Directory.close(s)
    for pid <- Map.keys(s.observers), do: send(pid, {:norn, s.id, nil, :closed})
    :ok
  end

  defp stop_run(s, reason) do
    Task.shutdown(s.run.task, :brutal_kill)
    finish(s, {:error, reason}, Journal.interrupted(s.run))
  end

  defp finish_job(s, result, jobs) do
    job = JobSet.summary(result)
    :ok = Journal.append(s.config.store, s.id, "job_finished", %{job: job, run: job.run})
    notify(s, {:job, job})
    Directory.update(%{s | jobs: jobs})
  end

  defp finish(s, result, delta) do
    if s.reviewing do
      Process.cancel_timer(s.reviewing.timer)
      Task.shutdown(s.reviewing.task, :brutal_kill)
    end

    if s.run.timer, do: Process.cancel_timer(s.run.timer)
    if s.run.idle_timer, do: Process.cancel_timer(s.run.idle_timer)

    err =
      case result do
        {:ok, _} -> nil
        {:error, {:run_crashed, _}} -> "run_crashed"
        {:error, reason} when is_atom(reason) -> Atom.to_string(reason)
        _ -> "failed"
      end

    record(s, "finished", %{
      ok: is_nil(err),
      error: err,
      messages: delta,
      duration_ms: System.monotonic_time(:millisecond) - s.run.start
    })

    s = set_queue(s, Inbox.settle(s.queue, is_nil(err)))

    state =
      Directory.update(%{
        s
        | run: nil,
          reviewing: nil,
          approval: nil,
          last: result,
          history: s.history ++ delta,
          config: if(s.run.tool, do: s.config, else: %{s.config | image: nil})
      })

    if s.run.from, do: GenServer.reply(s.run.from, result)
    notify(s, {:finished, result})
    advance(state)
  end

  defp record(s, type, fields) do
    :ok = Journal.append(s.config.store, s.id, type, Map.put(fields, :run, s.run && s.run.id))
  end

  defp notify(s, {:job, job} = event), do: notify(s, job.run, event)
  defp notify(s, event), do: notify(s, s.run && s.run.id, event)

  defp notify(s, run, event) do
    for pid <- Map.keys(s.observers), do: send(pid, {:norn, s.id, run, event})
  end

  defp active(nil, _), do: nil

  defp active(run, mode) do
    %{
      id: run.id,
      prompt: if(mode == :all, do: run.prompt, else: Transcript.excerpt(run.prompt)),
      tool: run.tool,
      elapsed_ms: System.monotonic_time(:millisecond) - run.start,
      activity: run.activity
    }
  end

  defp snapshot(s, mode) do
    {history, window} = Transcript.window(s.history, mode)

    %{
      id: s.id,
      name: s.config.name,
      parent: s.config.parent,
      relation: s.config.relation,
      origin: s.config.origin,
      mode: s.config.mode,
      container_engine: s.config.container_engine,
      memory: s.config.memory,
      auto: s.config.auto,
      reviewer: Norn.Reviewer.describe(s.config.review),
      reviewing: s.reviewing != nil,
      decisions: s.decisions,
      remembered: Enum.frequencies_by(s.remembered, &elem(&1, 0)),
      folder_grants: for({_, grant} <- s.remembered, is_map(grant), do: grant),
      permissions: Norn.Access.permissions(s.config),
      persistent: not is_nil(s.config.store),
      skill_index: Norn.Skills.index(s.config.skills),
      environment: s.config.environment,
      selection: Norn.Providers.describe(s.config.model),
      context: s.context,
      limits: s.config.limits,
      usage: s.usage,
      queue: s.queue,
      jobs: JobSet.list(s.jobs),
      command_count: s.command_count,
      history: history,
      history_window: window,
      last: s.last,
      tools: Map.keys(s.config.catalog),
      skills: Enum.map(Norn.Skills.list(s.config.skills), & &1.name),
      approval:
        s.approval && Map.take(s.approval, [:id, :name, :arguments, :scope, :reason, :grant]),
      active: active(s.run, mode)
    }
  end
end
