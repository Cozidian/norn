defmodule Norn.Session do
  @moduledoc false
  use GenServer, restart: :temporary

  def start_link({id, config, history}) do
    name = {:via, Registry, {Norn.Registry, {:session, id}}}
    GenServer.start_link(__MODULE__, {id, config, history}, name: name)
  end

  @impl true
  def init({id, config, history}) do
    # A linked run cannot outlive a crashed owner. DOWN turns a failed model
    # or extension into a failed turn without losing the session.
    Process.flag(:trap_exit, true)
    env_ref = if config.environment, do: Process.monitor(config.environment)

    {:ok,
     %{
       id: id,
       config: config,
       history: history,
       env_ref: env_ref,
       run: nil,
       observers: %{},
       usage: Norn.Usage.new(),
       last: nil
     }}
  end

  @impl true
  def handle_call(:info, _, s), do: {:reply, snapshot(s), s}

  def handle_call(:attach, {pid, _}, s) do
    observers = Map.put_new_lazy(s.observers, pid, fn -> Process.monitor(pid) end)
    {:reply, {:ok, snapshot(s)}, %{s | observers: observers}}
  end

  def handle_call(:detach, {pid, _}, s) do
    {ref, observers} = Map.pop(s.observers, pid)
    if ref, do: Process.demonitor(ref, [:flush])
    {:reply, :ok, %{s | observers: observers}}
  end

  def handle_call({:fork, _}, _, %{run: run} = s) when not is_nil(run),
    do: {:reply, {:error, :busy}, s}

  def handle_call({:fork, _}, _, %{config: %{environment: nil}} = s),
    do: {:reply, {:error, :no_environment}, s}

  def handle_call({:fork, path}, _, s) do
    env = s.config.environment

    result =
      with :ok <- Norn.Environment.snapshot(env, path) do
        {:ok, s.config, s.history, Norn.Environment.info(env).backend}
      end

    {:reply, result, s}
  end

  def handle_call(:cancel, _, %{run: nil} = s), do: {:reply, {:error, :idle}, s}

  def handle_call(:cancel, _, s) do
    Task.shutdown(s.run.task, :brutal_kill)
    {:reply, :ok, finish(s, {:error, :cancelled})}
  end

  def handle_call({:prompt, _, _}, _, %{run: run} = s) when not is_nil(run),
    do: {:reply, {:error, :busy}, s}

  def handle_call({:prompt, text, mode}, from, s) do
    owner = self()
    id = make_ref()
    emit = fn event -> send(owner, {:event, id, event}) end
    %{config: config, history: history} = s
    task = Task.Supervisor.async(Norn.Runs, fn -> Norn.Loop.run(config, history, text, emit) end)
    run = %{id: id, task: task, from: if(mode == :sync, do: from), prompt: text}
    state = %{s | run: run}
    notify(state, {:started, text})
    if mode == :sync, do: {:noreply, state}, else: {:reply, {:ok, id}, state}
  end

  @impl true
  def handle_info({:event, id, event}, %{run: %{id: id}} = s) do
    notify(s, event)

    case event do
      {:usage, report} -> {:noreply, %{s | usage: Norn.Usage.add(s.usage, report)}}
      _ -> {:noreply, s}
    end
  end

  def handle_info({ref, result}, %{run: %{task: %{ref: ref}}} = s) do
    Process.demonitor(ref, [:flush])

    case result do
      {:ok, answer, history} -> {:noreply, finish(%{s | history: history}, {:ok, answer})}
      {:error, _} = error -> {:noreply, finish(s, error)}
    end
  end

  def handle_info({:DOWN, ref, _, _, _}, %{env_ref: ref} = s),
    do: {:stop, :normal, s}

  def handle_info({:DOWN, ref, _, _, reason}, %{run: %{task: %{ref: ref}}} = s),
    do: {:noreply, finish(s, {:error, {:run_crashed, reason}})}

  def handle_info({:DOWN, ref, _, pid, _}, s) do
    observers = if s.observers[pid] == ref, do: Map.delete(s.observers, pid), else: s.observers
    {:noreply, %{s | observers: observers}}
  end

  def handle_info(_, s), do: {:noreply, s}

  @impl true
  def terminate(_, s) do
    if s.run do
      Task.shutdown(s.run.task, :brutal_kill)
      finish(s, {:error, :session_closed})
    end

    for pid <- Map.keys(s.observers), do: send(pid, {:norn, s.id, nil, :closed})
    :ok
  end

  defp finish(s, result) do
    if s.run.from, do: GenServer.reply(s.run.from, result)
    notify(s, {:finished, result})
    %{s | run: nil, last: result}
  end

  defp notify(s, event) do
    for pid <- Map.keys(s.observers), do: send(pid, {:norn, s.id, s.run.id, event})
  end

  defp snapshot(s) do
    %{
      id: s.id,
      environment: s.config.environment,
      selection: Norn.Providers.describe(s.config.model),
      usage: s.usage,
      history: s.history,
      last: s.last,
      tools: Map.keys(s.config.catalog),
      active: s.run && Map.take(s.run, [:id, :prompt])
    }
  end
end
