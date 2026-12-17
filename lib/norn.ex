defmodule Norn do
  @moduledoc """
  Run, observe and fork sessions on a single BEAM node.

  Sessions own conversations. Environments own workspaces. A session needs
  neither a filesystem nor any tools unless its caller grants them.
  """
  alias Norn.{Environment, Session, Tool}
  @type session :: String.t()

  @doc "Open an existing directory once. Pass the returned pid to sessions that share it."
  def environment(path, opts \\ []) do
    opts = Keyword.validate!(opts, [:backend])
    Environment.open(path, Keyword.get(opts, :backend, :local))
  end

  @doc """
  Start a supervised conversation. Provide a model module or {module, options}.
  Options include :environment, :tools, :system, :policy, :name, :stream,
  :store (a private directory), :context_bytes, :max_tokens, :max_cost,
  :idle_timeout (ms without progress, default 360000), :timeout (optional
  hard turn limit in ms), :image (data URL) and :max_steps (default 12).
  Auto reviews the risk of each granted tool call by default. Set
  :auto to false to request confirmation for every tool. Optional :reviewer
  takes "current", "provider/model" or a model adapter. :review_mode defaults
  to :observe for explicit reviewers. Use reviewer: :auto for the CLI
  default of enforcing bounded reviews on model proposals only.
  :review_timeout is in milliseconds (default 15000).
  Pass :owner to close a session when that process exits. By default,
  sessions live independently of callers and subscribers.
  """
  @session_keys [
    :environment,
    :owner,
    :provider,
    :model,
    :system,
    :tools,
    :max_steps,
    :store,
    :name,
    :policy,
    :auto,
    :reviewer,
    :review_mode,
    :review_timeout,
    :inspection,
    :context_bytes,
    :max_tokens,
    :max_cost,
    :timeout,
    :idle_timeout,
    :image,
    :stream,
    :managed_environment,
    :container_engine,
    :mode,
    :memory,
    :skills
  ]
  def session(opts) do
    opts = Keyword.validate!(opts, @session_keys)

    history = if opts[:system], do: [%{role: :system, content: opts[:system]}], else: []
    open_session(opts, history)
  end

  @doc "Save completed turns of an idle session to a new private JSON file."
  def checkpoint(id, path) do
    case info(id) do
      %{active: nil, history: messages} -> Norn.Checkpoint.save(path, messages)
      %{active: _} -> {:error, :busy}
      error -> error
    end
  end

  @doc "Open a saved conversation with a fresh model, environment and tool grants."
  def resume(path, opts) do
    opts = Keyword.validate!(opts, @session_keys -- [:system])
    with {:ok, history} <- Norn.Checkpoint.load(path), do: open_session(opts, history)
  end

  @doc "Reopen an existing private journal by ID. Grants must be supplied afresh."
  def recover(id, opts), do: reopen(id, opts, false)

  @doc """
  Continue a saved transcript in a new journal, safe even when a different
  process owns the original. Pending work and permissions stay behind.
  Pass :source_store to copy a standalone journal into another store.
  """
  def continuation(id, opts) do
    {source, opts} = Keyword.pop(opts, :source_store)
    reopen(id, opts, true, source)
  end

  defp reopen(id, opts, copy?, source \\ nil) do
    opts = Keyword.validate!(opts, @session_keys -- [:system])
    store = Keyword.get(opts, :store, Norn.Journal.store())

    with {:ok, state} <- Norn.Journal.restore(source || store, id) do
      h = state.header
      limits = h["limits"] || %{}

      # Old journals recorded the six-minute default as a wall clock
      # deadline. A fresh continuation follows the new default. In-place
      # recovery keeps the original contract, as do explicit new limits.
      old_default? =
        copy? and limits["timeout"] == 360_000 and not Map.has_key?(limits, "idle_timeout")

      defaults = [
        stream: h["stream"],
        provider: h["provider"],
        model: h["model"],
        name: h["name"],
        store: store,
        max_tokens: limits["tokens"],
        max_cost: limits["cost"],
        context_bytes: limits["context"],
        timeout: if(old_default?, do: nil, else: limits["timeout"]),
        idle_timeout: Map.get(limits, "idle_timeout", 360_000),
        max_steps: limits["steps"] || 12
      ]

      opts = Keyword.merge(defaults, opts)
      opts = if is_binary(opts[:model]), do: opts, else: Keyword.delete(opts, :provider)

      if copy? do
        interrupted = if state.pending, do: Norn.Journal.interrupted(state.pending), else: []
        open_session(opts, state.history ++ interrupted, {:copy, id})
      else
        open_session(opts, state.history, {id, state})
      end
    end
  end

  @doc "Branch at a completed turn, keeping the current environment and grants."
  def branch(id, opts \\ []) do
    opts = Keyword.validate!(opts, [:turn, :name, :context])

    with :ok <- validate_text(nil, opts[:name]),
         {:ok, config, history} <- call(id, :branch),
         {:ok, messages} <- branch_history(history, opts) do
      start(
        %{config | parent: id, relation: "branch", origin: nil, name: opts[:name], image: nil},
        messages
      )
    end
  end

  @doc """
  Start a new chat with the dialogue through an optional completed turn.
  No provider request is made. The copy starts without system instructions,
  tools, skills, memory, image or workspace. Messages can contain private
  text and will be shared with the chosen provider on the next prompt.
  """
  def handoff(id, provider, model, opts \\ []) do
    opts = Keyword.validate!(opts, [:turn])

    with {:ok, next} <- Norn.Providers.resolve(provider, model),
         {:ok, config, history} <- call(id, :branch),
         {:ok, messages} <- branch_history(history, opts),
         [_ | _] = dialogue <- Norn.Transcript.dialogue(messages) do
      copy = %{
        config
        | parent: id,
          relation: "handoff",
          origin: nil,
          name: nil,
          model: next,
          review: nil,
          image: nil,
          environment: nil,
          managed_environment: false,
          skills: %Norn.Skills{automatic: false},
          catalog: %{},
          mode: "chat",
          memory: false
      }

      start(copy, dialogue)
    else
      [] -> {:error, :empty_transcript}
      error -> error
    end
  end

  defp branch_history(history, opts) do
    count = Norn.Context.turns(history)
    n = if opts[:context] == :empty, do: 0, else: Keyword.get(opts, :turn, count)

    if is_integer(n) and n >= 0 and n <= count do
      {messages, _} =
        Enum.reduce_while(history, {[], n}, fn
          %{steering: true} = m, {acc, left} -> {:cont, {[m | acc], left}}
          %{role: :user}, {_, 0} = state -> {:halt, state}
          m, {acc, left} -> {:cont, {[m | acc], if(m.role == :user, do: left - 1, else: left)}}
        end)

      {:ok, Enum.reverse(messages)}
    else
      {:error, :invalid_turn}
    end
  end

  @doc "Preview a pending text change with surrounding lines before making a decision."
  def proposal(id, request) when is_binary(request), do: call(id, {:proposal, request})

  @doc """
  Resolve the current request once with :allow or :deny. The :always choice
  also remembers this tool and its exact arguments for the live session.
  Use :grant only when info(id).approval.grant describes a folder permission.
  A stale request can never add an exception.
  """
  def decide(id, request, decision) when decision in [:allow, :deny, :always, :grant],
    do: call(id, {:decision, request, decision})

  @doc """
  Choose risk-based :auto or :ask for every tool. Both clear remembered
  approvals. Use :reset to clear them without changing the mode. A pending
  request still needs its own decision.
  """
  def approvals(id, mode) when mode in [:auto, :ask, :reset],
    do: call(id, {:approvals, mode})

  defp open_session(opts, history, recovery \\ nil) do
    with {:ok, config} <- configuration(opts), do: start(config, history, recovery)
  end

  @doc false
  def validate_worker(opts) do
    with {:ok, config} <- configuration(Keyword.validate!(opts, @session_keys)) do
      if Norn.Access.interactive?(config), do: {:error, :approval_required}, else: :ok
    end
  end

  defp configuration(opts) do
    env = Keyword.get(opts, :environment)
    steps = Keyword.get(opts, :max_steps, 12)

    limits = %{
      context: Keyword.get(opts, :context_bytes, 196_608),
      tokens: opts[:max_tokens],
      cost: opts[:max_cost],
      timeout: opts[:timeout],
      idle_timeout: Keyword.get(opts, :idle_timeout, 360_000),
      steps: steps
    }

    policy = Keyword.get(opts, :policy, %{})
    auto = Keyword.get(opts, :auto, true)

    with :ok <- validate_limits(limits, policy),
         {:ok, engine} <-
           Environment.Container.engine(Keyword.get(opts, :container_engine, :podman)),
         :ok <- validate_auto(auto),
         :ok <- validate_text(opts[:system], opts[:name]),
         :ok <- check_owner(opts[:owner]),
         {:ok, model} <- resolve_model(opts[:provider], opts[:model]),
         {:ok, review} <- Norn.Reviewer.configure(opts, model),
         {:ok, inspection} <- Norn.Tools.Inspection.configure(opts[:inspection]),
         true <- is_integer(steps) and steps > 0,
         :ok <- check_environment(env),
         {:ok, opts} <- Norn.Access.defaults(opts),
         {:ok, skills} <- Norn.Skills.normalize(opts[:skills]),
         {:ok, catalog} <- Tool.catalog(Keyword.get(opts, :tools, [])) do
      config = %{
        model: model,
        review: review,
        inspection: inspection,
        owner: opts[:owner],
        environment: env,
        catalog: catalog,
        skills: skills,
        max_steps: steps,
        limits: limits,
        policy: policy,
        auto: auto,
        name: opts[:name],
        store: opts[:store],
        parent: nil,
        relation: nil,
        origin: nil,
        mode: opts[:mode],
        memory: opts[:memory],
        stream: opts[:stream],
        managed_environment: opts[:managed_environment],
        container_engine: engine,
        image: opts[:image]
      }

      {:ok, config}
    else
      false -> {:error, :invalid_max_steps}
      error -> error
    end
  end

  defp validate_auto(auto) when is_boolean(auto), do: :ok
  defp validate_auto(_), do: {:error, :invalid_auto}

  defp validate_text(system, name) do
    cond do
      not is_nil(system) and not (is_binary(system) and String.valid?(system)) ->
        {:error, :invalid_system_prompt}

      not is_nil(name) and not valid_name?(name) ->
        {:error, :invalid_session_name}

      true ->
        :ok
    end
  end

  defp valid_name?(name),
    do:
      is_binary(name) and String.valid?(name) and String.trim(name) != "" and
        String.length(name) <= 80 and not Regex.match?(~r/[\p{Cc}\p{Cf}]/u, name)

  defp check_owner(nil), do: :ok

  defp check_owner(pid) when is_pid(pid) and node(pid) == node(),
    do: if(Process.alive?(pid), do: :ok, else: {:error, :owner_down})

  defp check_owner(_), do: {:error, :invalid_owner}

  defp validate_limits(limits, policy) do
    cond do
      !valid_limits?(limits) ->
        {:error, :invalid_budget_or_timeout}

      !is_map(policy) or !Enum.all?(Map.values(policy), &(&1 in [:allow, :deny, :ask])) ->
        {:error, :invalid_policy}

      true ->
        :ok
    end
  end

  defp valid_limits?(l) do
    max_ms =
      System.convert_time_unit(
        :erlang.system_info(:end_time) - System.monotonic_time(),
        :native,
        :millisecond
      )

    Enum.all?([l.tokens, l.context], &(is_nil(&1) or (is_integer(&1) and &1 > 0))) and
      Enum.all?(
        [l.timeout, l.idle_timeout],
        &(is_nil(&1) or (is_integer(&1) and &1 > 0 and &1 < max_ms))
      ) and
      (is_nil(l.cost) or (is_number(l.cost) and l.cost > 0))
  end

  defp resolve_model(nil, nil), do: {:error, :missing_model}
  defp resolve_model(nil, m) when is_atom(m), do: Norn.Providers.adapter(m, [])

  defp resolve_model(nil, {m, args}) when is_atom(m) and is_list(args),
    do: Norn.Providers.adapter(m, args)

  defp resolve_model(provider, model), do: Norn.Providers.resolve(provider || "ollama", model)

  @doc "Run one prompt and wait for its final answer."
  def prompt(id, text) when is_binary(text), do: call(id, {:prompt, text, :sync, []})

  @doc """
  Start a prompt and return its run reference. Attach first to receive events.
  Pass indexed skill names in :skills and workspace paths in :files for one turn.
  """
  def submit(id, text, opts \\ []) when is_binary(text) and is_list(opts),
    do: call(id, {:prompt, text, :async, Keyword.validate!(opts, [:skills, :files])})

  @doc """
  Start one tool action with the session's existing grants and approval rules.
  Skips the main model. An explicitly configured reviewer can still assess
  a bounded action. Attach first to receive the request and final result.
  """
  def invoke(id, name, args) when is_binary(name) and is_map(args),
    do: call(id, {:invoke, name, args})

  @doc "List recent text edits made by this live session, newest first."
  def edits(id), do: call(id, :edits)

  @doc "Preview the recorded change without reading the current file or contacting a model."
  def edit(id, key) when is_binary(key), do: call(id, {:edit, key})

  @doc """
  Undo one recorded edit while idle. This explicit user action restores the
  previous text, or removes a file the session created. Requires current
  read and write grants and an exact match with the recorded result.
  """
  def undo(id, key) when is_binary(key) do
    if Norn.Journal.valid?(key), do: call(id, {:undo, key}), else: {:error, :unknown_edit}
  end

  @doc "List running and recent background jobs belonging to this session."
  def jobs(id), do: call(id, :jobs)

  @doc "Read a job's status and bounded output. Optionally wait up to ten seconds."
  def job(id, key, wait_ms \\ 0)
      when is_binary(key) and is_integer(wait_ms) and wait_ms in 0..10_000 do
    if wait_ms > 0 do
      case call(id, {:job_pid, key}) do
        pid when is_pid(pid) ->
          ref = Process.monitor(pid)

          receive do
            {:DOWN, ^ref, _, _, _} -> :ok
          after
            wait_ms -> Process.demonitor(ref, [:flush])
          end

        _ ->
          :ok
      end
    end

    call(id, {:job, key})
  end

  @doc "Stop a session job. Cancelling a model turn does not stop independent jobs."
  def stop_job(id, key) when is_binary(key), do: call(id, {:stop_job, key})

  @doc false
  def launch_job(id, run, args), do: call(id, {:launch_job, run, args})

  @doc """
  Schedule a separate turn and return its run ID. Starts when idle and unpaused.
  Follow-ups run in order and pause on failure, cancellation or journal recovery.
  Attachment paths and skill names are validated again before dispatch.
  """
  def enqueue(id, text, opts \\ []) when is_binary(text) and is_list(opts),
    do: call(id, {:enqueue, :follow_up, text, Keyword.validate!(opts, [:skills, :files]), nil})

  @doc """
  Correct an active run. Supply its ID to reject stale input from another client.
  If the model finishes first, the correction becomes the next queued turn.
  """
  def steer(id, text, run \\ nil) when is_binary(text),
    do: call(id, {:enqueue, :steer, text, [], run})

  @doc "Inspect pending input, its dispatch state and any validation error."
  def queue(id), do: call(id, :queue)

  @doc "Withdraw a pending message by ID. Delivered messages cannot be withdrawn."
  def dequeue(id, item) when is_binary(item), do: call(id, {:dequeue, item})

  @doc "Remove pending input without cancelling the active turn."
  def clear_queue(id), do: call(id, {:dequeue, :all})

  @doc "Hold current and future follow-ups until resumed or cleared. Steering stays available."
  def pause_queue(id), do: call(id, :pause_queue)

  @doc "Resume pending turns with the session's current permissions."
  def resume_queue(id), do: call(id, :resume_queue)

  @doc "Return a snapshot and subscribe the caller to {:norn, session_id, run_ref, event} messages."
  def attach(id, opts \\ []), do: snapshot(id, :attach, opts)

  @doc "Subscribe with a monitor for abrupt session exits. The observer owns the reference."
  def monitor(id, opts \\ []) do
    with {:ok, info, pid} <- snapshot(id, :monitor, opts), do: {:ok, info, Process.monitor(pid)}
  end

  @doc "Unsubscribe this caller without interrupting a run."
  def detach(id), do: call(id, :detach)

  @doc """
  Inspect the session's grants, completed history and active run. Pass
  history: :recent to get a bounded dialogue page or :none to skip history.
  The same options apply to attach/2 and monitor/2.
  """
  def info(id, opts \\ []), do: snapshot(id, :info, opts)

  defp snapshot(id, operation, opts) do
    case Keyword.get(opts, :history, :all) do
      mode when mode in [:all, :recent, :none] -> call(id, {operation, mode})
      _ -> {:error, :invalid_history_mode}
    end
  end

  @doc "Get a page of dialogue before a snapshot's history_window.before cursor."
  def transcript(id, before \\ nil, scope \\ :dialogue),
    do: call(id, {:transcript, before, scope})

  @doc "Give a session a searchable name. The name survives journal recovery."
  def rename(id, name) when is_binary(name) do
    name = String.trim(name)

    if valid_name?(name),
      do: call(id, {:rename, name}),
      else: {:error, :invalid_session_name}
  end

  @doc "Toggle automatic recall for a persistent, idle session."
  def memory(id, enabled) when is_boolean(enabled), do: call(id, {:memory, enabled})

  @doc false
  def settings(id), do: call(id, :settings)

  @doc "Change the tool grants of an idle local session, keeping its workspace and history."
  def permissions(id, opts) do
    with :ok <- check_environment(opts[:environment]),
         {:ok, opts} <- Norn.Access.defaults(opts),
         {:ok, catalog} <- Tool.catalog(Keyword.fetch!(opts, :tools)),
         do:
           call(
             id,
             {:permissions, opts[:environment], opts[:mode], opts[:memory], catalog,
              opts[:managed_environment]}
           )
  end

  @doc "Live direct workspace forks. Branches sharing a workspace are separate conversations."
  def children(id) do
    live_ids({:offspring, id, :"$1"}) |> Enum.sort()
  end

  @doc "Stop the model loop. Previously dispatched environment operations may finish."
  def cancel(id, run \\ nil), do: call(id, {:cancel, run})

  @doc "Live session IDs on this node."
  def sessions, do: live_ids({:session, :"$1"})

  @doc """
  Return the live session graph for one journal store (ephemeral by default).
  Parent and relation describe conversation ancestry. Equal non-nil workspace
  IDs mean the sessions share a live environment. Neither grants access.
  Names are explicit. Prompts, inferred titles, paths and requests are omitted.
  """
  def graph(opts \\ []) do
    opts = Keyword.validate!(opts, [:store])
    Norn.Directory.graph(opts[:store])
  end

  # Registry can still hold a dead process's keys just after GenServer.stop/1 returns.
  defp live_ids(key) do
    entries = Registry.select(Norn.Registry, [{{key, :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    for {id, pid} <- entries, Process.alive?(pid), do: id
  end

  @doc """
  Branch an idle session into a new directory. Copy regular files, including
  uncommitted edits. Skip .git, symlinks and special files. Preserve the parent
  backend unless :backend is set. Pass context: :empty to keep only system text.
  """
  def fork(id, opts) do
    opts = Keyword.validate!(opts, [:into, :backend, :context, :name])
    into = Keyword.fetch!(opts, :into)
    context = Keyword.get(opts, :context, :inherit)

    with :ok <- validate_text(nil, opts[:name]),
         true <- context in [:inherit, :empty],
         {:ok, config, history, backend, owner} <- call(id, {:fork, into}),
         {:ok, env} <- environment(into, backend: Keyword.get(opts, :backend, backend)) do
      :ok = Environment.track(env, config.environment, owner)

      messages =
        if context == :inherit, do: history, else: Enum.filter(history, &(&1.role == :system))

      # A workspace fork must not inherit access to host commands or the parent project files.
      catalog = Norn.Access.fork_catalog(config.catalog, Keyword.get(opts, :backend, backend))
      config = %{config | catalog: catalog, skills: Norn.Skills.without_project(config.skills)}

      case start(
             %{
               config
               | environment: env,
                 parent: id,
                 relation: "fork",
                 origin: id,
                 name: opts[:name],
                 image: nil
             },
             messages
           ) do
        {:error, _} = error ->
          close_environment(env)
          error

        result ->
          result
      end
    else
      false -> {:error, :invalid_context}
      error -> error
    end
  end

  @doc "Preview file changes in a live workspace fork."
  def diff(id), do: call(id, {:changes, nil, :all})

  @doc "Preview a direct child's changes from the given parent."
  def diff(parent, child), do: call(child, {:changes, parent, :all})

  @doc "Fast-forward explicitly selected changed text files in a live fork."
  def merge(id, paths) when is_list(paths), do: call(id, {:changes, nil, paths})

  @doc "Import a direct child's files under the live parent's current write grants."
  def merge(parent, child, paths) when is_list(paths), do: call(child, {:changes, parent, paths})

  @doc false
  def import_changes(parent, child, env, paths), do: call(parent, {:import, child, env, paths})

  @doc "Stop a session. Its workspace and other sessions remain available."
  def close(id) do
    GenServer.stop(via(id))
  catch
    :exit, {:noproc, _} -> {:error, :not_found}
  end

  @doc "Close an idle persistent conversation without interrupting a run, queue, job or live fork."
  def archive(id), do: call(id, :archive)

  @doc "Stop an environment and all sessions using it. Keep its files."
  def close_environment(env), do: Environment.close(env)

  defp check_environment(nil), do: :ok

  defp check_environment(pid) when is_pid(pid) do
    if Enum.any?(Registry.keys(Norn.Registry, pid), &match?({:environment, _}, &1)),
      do: :ok,
      else: {:error, :invalid_environment}
  end

  defp check_environment(_), do: {:error, :invalid_environment}

  defp start(config, history, recovery \\ nil)

  defp start(config, history, {:copy, source}),
    do: start(%{config | parent: source, relation: "continuation"}, history, nil)

  defp start(config, history, recovery) do
    {id, state} = recovery || {Norn.Journal.id(), nil}
    # Recover descriptive lineage only. A new process never acquires a live
    # fork's authority to import files by reading a journal.
    config =
      if state && Norn.Journal.valid?(state.header["parent"]) && state.header["parent"] != id do
        relation = state.header["relation"]
        known = if relation in ~w(branch handoff fork continuation), do: relation, else: "unknown"
        %{config | parent: state.header["parent"], relation: known}
      else
        config
      end

    case DynamicSupervisor.start_child(Norn.Sessions, {Session, {id, config, history, state}}) do
      {:ok, _} -> {:ok, id}
      error -> error
    end
  end

  defp via(id), do: {:via, Registry, {Norn.Registry, {:session, id}}}

  defp call(id, message) do
    GenServer.call(via(id), message, :infinity)
  catch
    :exit, {:noproc, _} -> {:error, :not_found}
    :exit, {:normal, _} -> {:error, :session_closed}
  end
end
