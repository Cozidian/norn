defmodule Norn.Session do
  @moduledoc false
  use GenServer, restart: :temporary
  alias Norn.Journal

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
      history: history,
      env_ref: if(config.environment, do: Process.monitor(config.environment)),
      run: nil,
      approval: nil,
      observers: %{},
      usage: (recovered && recovered.usage) || Norn.Usage.new(),
      last: recovered && recovered.last
    }

    result =
      if recovered,
        do: Journal.repair(config.store, id),
        else: Journal.create(config.store, id, config, history)

    case result do
      :ok ->
        if config.managed_environment && config.environment,
          do: :ok = Norn.Environment.lease(config.environment)

        if recovered && recovered.pending do
          delta = Journal.interrupted(recovered.pending)

          :ok =
            Journal.append(config.store, id, "finished", %{
              ok: false,
              error: "interrupted",
              messages: delta
            })

          {:ok, %{state | history: history ++ delta, last: {:error, :interrupted}}}
        else
          {:ok, state}
        end

      {:error, reason} ->
        {:stop, reason}
    end
  end

  @impl true
  def handle_call(:info, _, s), do: {:reply, snapshot(s), s}

  def handle_call({:permissions, env, mode, memory, catalog}, _, s) do
    cond do
      s.run != nil ->
        {:reply, {:error, :busy}, s}

      s.config.environment != env and
          (s.config.environment != nil or s.config.managed_environment == true) ->
        {:reply, {:error, :different_workspace}, s}

      true ->
        config = %{s.config | mode: mode, catalog: catalog, memory: memory, environment: env}
        monitor = s.env_ref || if(env, do: Process.monitor(env))
        {:reply, :ok, %{s | config: config, env_ref: monitor}}
    end
  end

  def handle_call(:attach, {pid, _}, s) do
    observers = Map.put_new_lazy(s.observers, pid, fn -> Process.monitor(pid) end)
    {:reply, {:ok, snapshot(s)}, %{s | observers: observers}}
  end

  def handle_call(:detach, {pid, _}, s) do
    {ref, observers} = Map.pop(s.observers, pid)
    if ref, do: Process.demonitor(ref, [:flush])
    {:reply, :ok, %{s | observers: observers}}
  end

  def handle_call(:branch, _, %{run: nil} = s), do: {:reply, {:ok, s.config, s.history}, s}
  def handle_call(:branch, _, s), do: {:reply, {:error, :busy}, s}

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
           do: {:ok, s.config, s.history, Norn.Environment.info(env).backend}

    {:reply, result, s}
  end

  def handle_call(:cancel, _, %{run: nil} = s), do: {:reply, {:error, :idle}, s}
  def handle_call(:cancel, _, s), do: {:reply, :ok, stop_run(s, :cancelled)}

  def handle_call({:decision, key, choice}, _, %{approval: %{id: key} = a} = s) do
    record(s, "permission", %{name: a.name, request: key, action: choice})
    GenServer.reply(a.from, choice)
    {:reply, :ok, %{s | approval: nil}}
  end

  def handle_call({:decision, _, _}, _, s), do: {:reply, {:error, :stale_request}, s}

  def handle_call({:event, id, {:authorize, name, args}}, from, %{run: %{id: id}} = s) do
    case Norn.Access.action(s.config, name) do
      :ask ->
        key = Journal.id()
        record(s, "approval_requested", %{name: name, request: key, arguments: args})
        notify(s, {:approval, key, name, args})
        {:noreply, %{s | approval: %{from: from, id: key, name: name, arguments: args}}}

      action ->
        record(s, "permission", %{name: name, action: action})
        {:reply, action, s}
    end
  end

  def handle_call({:event, id, event}, _, %{run: %{id: id}} = s) do
    if event == :model_started do
      case Norn.Context.budget(s.usage, s.config.limits) do
        :ok -> publish(s, event)
        err -> {:reply, err, s}
      end
    else
      publish(s, event)
    end
  end

  def handle_call({:event, _, _}, _, s), do: {:reply, {:error, :stale_run}, s}

  def handle_call({:prompt, _, _, _}, _, %{run: run} = s) when not is_nil(run),
    do: {:reply, {:error, :busy}, s}

  def handle_call({:prompt, text, mode, opts}, from, s) do
    case Norn.Turn.prepare(s.config, opts) do
      {:ok, config} -> start_run(s, config, text, if(mode == :sync, do: from))
      error -> {:reply, error, s}
    end
  end

  defp start_run(s, config, text, from) do
    config = Norn.Tools.Family.bind(config, s.id)
    owner = self()
    id = Journal.id()

    emit = fn
      {:delta, _} = event ->
        send(owner, {:stream, id, event})
        :ok

      event ->
        case GenServer.call(owner, {:event, id, event}, :infinity) do
          {:error, reason} -> throw({:halt_run, reason})
          value -> value
        end
    end

    history = s.history

    run = %{
      id: id,
      from: from,
      prompt: text,
      actions: [],
      start: System.monotonic_time(:millisecond)
    }

    state = %{s | run: run}
    record(state, "started", %{prompt: text})

    task =
      Task.Supervisor.async(Norn.Runs, fn ->
        try do
          Norn.Loop.run(config, history, text, emit)
        catch
          {:halt_run, reason} -> {:error, reason}
        end
      end)

    timer =
      if config.limits.timeout,
        do: Process.send_after(self(), {:deadline, id}, config.limits.timeout)

    state = %{state | run: Map.merge(run, %{task: task, timer: timer})}
    notify(state, {:started, text})
    if from, do: {:noreply, state}, else: {:reply, {:ok, id}, state}
  end

  defp publish(s, event) do
    state =
      case Journal.metric(event) do
        nil ->
          s

        {type, fields} ->
          record(s, type, fields)

          if type in ["tool_started", "tool_finished"] do
            update_in(s.run.actions, &[Map.put(fields, :type, type) | &1])
          else
            s
          end
      end

    unless event == {:usage, %{}}, do: notify(state, event)

    case event do
      {:usage, report} -> {:reply, :ok, %{state | usage: Norn.Usage.add(s.usage, report)}}
      _ -> {:reply, :ok, state}
    end
  end

  @impl true
  def handle_info({:stream, id, event}, %{run: %{id: id}} = s) do
    notify(s, event)
    {:noreply, s}
  end

  def handle_info({:deadline, id}, %{run: %{id: id}} = s), do: {:noreply, stop_run(s, :timeout)}

  def handle_info({ref, result}, %{run: %{task: %{ref: ref}}} = s) do
    Process.demonitor(ref, [:flush])

    case result do
      {:ok, answer, delta} -> {:noreply, finish(s, {:ok, answer}, delta)}
      {:error, _} = err -> {:noreply, finish(s, err, Journal.interrupted(s.run))}
    end
  end

  def handle_info({:DOWN, ref, _, _, _}, %{env_ref: ref} = s), do: {:stop, :normal, s}

  def handle_info({:DOWN, ref, _, _, reason}, %{run: %{task: %{ref: ref}}} = s),
    do: {:noreply, finish(s, {:error, {:run_crashed, reason}}, Journal.interrupted(s.run))}

  def handle_info({:DOWN, ref, _, pid, _}, s) do
    observers = if s.observers[pid] == ref, do: Map.delete(s.observers, pid), else: s.observers
    {:noreply, %{s | observers: observers}}
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_, s) do
    if s.run, do: stop_run(s, :session_closed)
    for pid <- Map.keys(s.observers), do: send(pid, {:norn, s.id, nil, :closed})
    :ok
  end

  defp stop_run(s, reason) do
    Task.shutdown(s.run.task, :brutal_kill)
    finish(s, {:error, reason}, Journal.interrupted(s.run))
  end

  defp finish(s, result, delta) do
    if s.run.timer, do: Process.cancel_timer(s.run.timer)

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

    if s.run.from, do: GenServer.reply(s.run.from, result)
    notify(s, {:finished, result})

    %{
      s
      | run: nil,
        approval: nil,
        last: result,
        history: s.history ++ delta,
        config: %{s.config | image: nil}
    }
  end

  defp record(s, type, fields) do
    :ok = Journal.append(s.config.store, s.id, type, Map.put(fields, :run, s.run.id))
  end

  defp notify(s, event) do
    for pid <- Map.keys(s.observers), do: send(pid, {:norn, s.id, s.run.id, event})
  end

  defp snapshot(s) do
    %{
      id: s.id,
      name: s.config.name,
      origin: s.config.origin,
      mode: s.config.mode,
      memory: s.config.memory,
      permissions:
        Map.new(s.config.catalog, fn {name, _} -> {name, Norn.Access.action(s.config, name)} end),
      environment: s.config.environment,
      selection: Norn.Providers.describe(s.config.model),
      usage: s.usage,
      history: s.history,
      last: s.last,
      tools: Map.keys(s.config.catalog),
      skills: Enum.map(Norn.Skills.list(s.config.skills), & &1.name),
      approval: s.approval && Map.delete(s.approval, :from),
      active: s.run && Map.take(s.run, [:id, :prompt])
    }
  end
end
