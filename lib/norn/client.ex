defmodule Norn.Client do
  @moduledoc """
  Client interface for a local runtime or a service at {:socket, root}.
  A single-run watch sends {:norn, id, subscription, event}. A session
  subscription sends {:norn, id, run_id, event}, including future turns.
  Dropping either kind of subscription never cancels work.
  """
  alias Norn.{Runtime, Server}
  alias Norn.Client.Legacy

  @doc "Endpoint of the same-user service for the current runtime directory."
  def service, do: {:socket, Norn.Journal.root()}

  @doc """
  A store-scoped graph of live conversations, in creation order.
  For :local, supply an anchor session in the desired store or omit it for
  ephemeral sessions. A service always uses its own journal store.
  """
  def graph(endpoint, anchor \\ nil), do: command(endpoint, anchor, "graph")

  @doc "Private workspace directory, including titles and paths. No session is created."
  def directory(endpoint, anchor \\ nil)
  def directory(:local, nil), do: {:ok, Norn.Directory.list_store(nil)}
  def directory(:local, id), do: command(:local, id, "sessions")

  def directory(endpoint, _anchor) do
    case command(endpoint, nil, "sessions") do
      {:error, "invalid_request"} -> Legacy.directory(endpoint)
      result -> result
    end
  end

  @doc "Browse saved sessions and standalone history from a service, even before opening a chat."
  def saved(:local, id), do: command(:local, id, "saved")

  def saved(endpoint, _id) do
    case command(endpoint, nil, "saved") do
      {:error, "invalid_request"} -> Legacy.saved(endpoint)
      result -> result
    end
  end

  @doc "Attach to a live session, recover a saved session or continue a local history copy."
  def resume(:local, id, target), do: command(:local, id, "resume", %{"target" => target})

  def resume(endpoint, _id, target) when is_binary(target) do
    case command(endpoint, nil, "resume", %{"target" => target}) do
      {:error, "invalid_request"} -> Legacy.resume(endpoint, target)
      result -> result
    end
  end

  @doc "Read trusted configuration on the launching machine."
  def defaults, do: Norn.Options.config(%{})

  @doc "Create a fresh session from resolved options, in the same scope as the client."
  def create(endpoint, flags, anchor \\ nil)

  def create(:local, flags, anchor) do
    store = if anchor, do: Norn.Directory.store(anchor), else: {:error, :ephemeral_history}

    opts =
      flags
      |> Map.put_new("stream", true)
      |> Map.put(:managed_environment, true)
      |> Map.put(:reuse_workspace, true)

    case store do
      {:ok, path} -> Norn.Options.open(opts, path)
      {:error, :ephemeral_history} -> Norn.Options.open(Map.put(opts, "ephemeral", true), nil)
      error -> error
    end
  end

  def create({:socket, _} = endpoint, flags, _anchor) do
    case command(endpoint, nil, "new", %{"options" => flags}) do
      {:error, "already_started"} when is_map_key(flags, "workspace") ->
        Legacy.share(endpoint, flags)

      result ->
        result
    end
  end

  @doc "Run a command without reviving a closed service session."
  def live(endpoint, id, op, args \\ %{}),
    do: command(endpoint, id, op, Map.put(args, "live_only", true))

  @doc """
  Lazily observe successive turns from any Elixir enumerable pipeline.

  The first element is {:snapshot, info}, then {:event, run_id, event}
  until :closed or {:error, reason}. Pass history: :recent or :all to
  include completed messages in the snapshot. The default is :none.
  Pass activity: true for directory invalidations. Halting enumeration
  detaches only this observer. A backlog beyond 512 events or 4 MiB
  ends this stream with {:error, :consumer_lag}. Resubscribe for a
  fresh snapshot. Live events can include prompts and tool outputs.
  """
  def events(endpoint, id, opts \\ []), do: Norn.EventStream.new(endpoint, id, opts)

  def prepare(flags) do
    store = unless flags["ephemeral"], do: Norn.Journal.history()
    opts = flags |> Map.put_new("stream", true) |> Map.put(:managed_environment, true)
    with {:ok, config, _} <- Norn.Options.build(opts, store), do: {:ok, config}
  end

  def open(config, resume, provider, model) do
    opts = Keyword.merge(config, provider: provider, model: model)
    if resume, do: Norn.resume(resume, Keyword.delete(opts, :system)), else: Norn.session(opts)
  end

  def command(endpoint, id, op, args \\ %{})

  def command(:local, id, "resume", args),
    do: Runtime.command(id, "resume", Map.put(args, "copy", true))

  def command(:local, id, op, args), do: Runtime.command(id, op, args)

  def command({:socket, root}, id, op, args) do
    case Server.request(Map.merge(args, %{"op" => op, "id" => id}), root) do
      {:ok, data} when op == "info" and not is_map_key(data, "skill_index") ->
        {:error, :incompatible_service}

      {:error, "invalid_request"} when op == "archive" ->
        {:error, :incompatible_service}

      {:ok, true} ->
        :ok

      {:ok, data} ->
        {:ok, decode(op, data)}

      err ->
        err
    end
  end

  @doc """
  Atomically subscribe and return a snapshot and handle. Keep one subscription
  per session per caller. Monitor handle.ref for disconnects. Use command/4
  for submit, enqueue and steering while subscribed. With activity: true,
  :sessions_changed events indicate a change to the live directory.
  Use history: :recent for a bounded dialogue page or :none to skip history.
  Use live_only: true to reject inactive IDs instead of recovering a session.
  """
  def subscribe(endpoint, id, opts \\ [])

  def subscribe(:local, id, opts) do
    with {:ok, info, ref} <- Norn.monitor(id, Keyword.take(opts, [:history])) do
      watch = if opts[:activity], do: Norn.Directory.watch(id)
      {:ok, Runtime.describe(info), %{id: id, ref: ref, task: nil, watch: watch}}
    end
  end

  def subscribe({:socket, root}, id, opts) do
    owner = self()
    key = make_ref()

    task =
      Task.Supervisor.async_nolink(Norn.Clients, fn ->
        on_event = fn
          %{"type" => "snapshot", "info" => info} -> send(owner, {key, decode("info", info)})
          %{"run" => run} = data -> send(owner, {:norn, id, run, decode_event(data)})
        end

        Server.request(
          %{
            "id" => id,
            "op" => "subscribe",
            "live_only" => opts[:live_only] == true,
            "activity" => opts[:activity] == true,
            "history" => opts[:history]
          },
          root,
          on_event,
          Process.monitor(owner)
        )
      end)

    ref = task.ref

    receive do
      {^key, info} ->
        {:ok, info, %{id: id, ref: ref, task: task}}

      {^ref, result} ->
        Process.demonitor(ref, [:flush])

        if result == {:error, "invalid_request"},
          do: {:error, :incompatible_service},
          else: result

      {:DOWN, ^ref, _, _, _} ->
        {:error, :disconnected}
    after
      10_000 ->
        Task.shutdown(task, :brutal_kill)
        {:error, :timeout}
    end
  end

  @doc "Detach and discard events already in flight for this session."
  def unsubscribe(%{id: id, ref: ref, task: task} = handle) do
    if task do
      Task.shutdown(task, :brutal_kill)
    else
      if match?({:ok, _}, handle.watch), do: Norn.Directory.unwatch(elem(handle.watch, 1))
      Norn.detach(id)
      Process.demonitor(ref, [:flush])
    end

    flush(id)
  end

  defp flush(id) do
    receive do
      {:norn, ^id, _, _} -> flush(id)
    after
      0 -> :ok
    end
  end

  def submit(:local, id, params) do
    with {:ok, _} <- Norn.attach(id, history: :none) do
      case Runtime.command(id, "submit", params) do
        {:ok, run} ->
          {:ok, run}

        err ->
          Norn.detach(id)
          err
      end
    end
  end

  def submit({:socket, root}, id, params), do: relay(root, id, Map.put(params, "op", "ask"))

  def watch(:local, id, run) do
    case Norn.attach(id, history: :none) do
      {:ok, %{active: %{id: ^run}, approval: approval}} ->
        if approval,
          do:
            send(
              self(),
              {:norn, id, run, {:approval, approval.id, approval.name, approval.arguments}}
            )

        {:ok, run}

      {:ok, _} ->
        Norn.detach(id)
        {:error, :stale_run}

      err ->
        err
    end
  end

  def watch({:socket, root}, id, run), do: relay(root, id, %{"op" => "watch", "run" => run})

  def detach(:local, id, _), do: Norn.detach(id)
  def detach({:socket, _}, _, pid) when is_pid(pid), do: Process.exit(pid, :shutdown)
  def detach(_, _, _), do: :ok

  defp relay(root, id, query) do
    owner = self()

    Task.Supervisor.start_child(Norn.Clients, fn ->
      notify = fn event -> send(owner, {:norn, id, self(), event}) end

      result =
        try do
          Server.request(
            Map.put(query, "id", id),
            root,
            fn data ->
              notify.(decode_event(data))
            end,
            Process.monitor(owner)
          )
        rescue
          _ -> {:error, :invalid_response}
        end

      notify.({:finished, result})
    end)
  end

  @usage_fields ~w(input_tokens output_tokens total_tokens cost_usd)a
  defp decode_event(%{"type" => "approval"} = e),
    do: {:approval, e["request"], e["name"], e["arguments"]}

  defp decode_event(%{"type" => "review_started"} = e),
    do: {:review_started, e["name"], e["mode"]}

  defp decode_event(%{"type" => "approval_resolved"} = e),
    do: {:approval_resolved, e["id"], e["choice"]}

  defp decode_event(%{"type" => "delta"} = e), do: {:delta, e["delta"]}
  defp decode_event(%{"type" => "started"} = e), do: {:started, e["prompt"]}
  defp decode_event(%{"type" => "sessions_changed"}), do: :sessions_changed
  defp decode_event(%{"type" => "settings_changed"}), do: :settings_changed
  defp decode_event(%{"type" => "renamed"} = e), do: {:renamed, e["name"]}
  defp decode_event(%{"type" => "edited"} = e), do: {:edited, decode("edit", e["edit"])}
  defp decode_event(%{"type" => "undone"} = e), do: {:undone, decode("edit", e["edit"])}
  defp decode_event(%{"type" => "action_started"} = e), do: {:action_started, e["name"]}
  defp decode_event(%{"type" => "job"} = e), do: {:job, decode("job", e["job"])}
  defp decode_event(%{"type" => "queue"} = e), do: {:queue, decode("queue", e["queue"])}
  defp decode_event(%{"type" => "steered"} = e), do: {:steered, e["item"], e["prompt"]}
  defp decode_event(%{"type" => "finished", "ok" => true} = e), do: {:finished, {:ok, e["text"]}}

  defp decode_event(%{"type" => "finished", "ok" => false} = e),
    do: {:finished, {:error, e["error"]}}

  defp decode_event(%{"type" => "model_started"}), do: :model_started

  defp decode_event(%{"type" => "permission", "name" => name, "action" => action}) do
    choice =
      case action do
        "allow" -> :allow
        "ask" -> :ask
        _ -> :deny
      end

    {:decision, name, choice}
  end

  defp decode_event(%{"type" => "progress"} = e), do: {:agent_progress, e["text"]}

  defp decode_event(%{"type" => "tool_started"} = e),
    do: {:tool_started, e["name"], e["arguments"]}

  defp decode_event(%{"type" => "tool_finished"} = e),
    do: {:tool_finished, e["name"], {if(e["ok"], do: :ok, else: :error), e["output"]}}

  defp decode_event(%{"type" => "files_selected"} = e), do: {:files_selected, e["paths"]}

  defp decode_event(%{"type" => "skills_selected"} = e),
    do: {:skills_selected, Enum.map(e["skills"], &fields(&1, [:name, :guide]))}

  defp decode_event(%{"type" => "memory_loaded"} = e), do: {:memory_loaded, e["count"]}
  defp decode_event(%{"type" => "compacted"} = e), do: {:compacted, e["omitted_messages"]}
  defp decode_event(%{"type" => "context"} = e), do: {:context, Norn.Context.decode(e["report"])}

  defp decode_event(%{"type" => "usage"} = e),
    do: {:usage, fields(e["report"], @usage_fields ++ [:limits])}

  defp decode_event(e), do: {:unknown, e}

  defp fields(nil, _), do: nil

  defp fields(map, keys) do
    for key <- keys, k = Atom.to_string(key), Map.has_key?(map, k), into: %{}, do: {key, map[k]}
  end

  defp activity(nil), do: Norn.Activity.new()

  defp activity(data) do
    fields(data, ~w(steps calls current progress partial clipped omitted)a)
    |> Map.put(:recent, Enum.map(data["recent"] || [], &fields(&1, [:name, :ok])))
  end

  defp active(nil), do: nil

  defp active(data) do
    fields(data, [:id, :prompt, :tool, :elapsed_ms])
    |> Map.put(:activity, activity(data["activity"]))
  end

  defp messages(list) do
    for m <- list,
        do:
          fields(m, [
            :role,
            :content,
            :name,
            :calls,
            :call_id,
            :failed,
            :steering,
            :turn,
            :clipped
          ])
  end

  defp decode("transcript", data) do
    fields(data, [:before, :total, :turns, :clipped])
    |> Map.put(:messages, messages(data["messages"]))
  end

  defp decode("context", data) do
    usage = data["usage"]

    %{
      context: Norn.Context.decode(data["context"]),
      limits: fields(data["limits"], ~w(context steps timeout idle_timeout cost tokens)a),
      selection: fields(data["selection"], [:provider, :model, :kind]),
      usage: %{
        reports: usage["reports"],
        totals: fields(usage["totals"], @usage_fields),
        coverage: fields(usage["coverage"], @usage_fields),
        limits: usage["limits"]
      }
    }
  end

  defp decode("info", data) do
    index = data["skill_index"]

    entries =
      for e <- index["entries"] do
        fields(e, [:name, :description, :manual])
        |> Map.put(:scope, if(e["scope"] == "project", do: :project, else: :user))
      end

    fields(
      data,
      ~w(id name parent relation origin mode container_engine memory auto remembered folder_grants persistent permissions tools skills error command_count reviewing)a
    )
    |> Map.merge(decode("context", data))
    |> Map.merge(%{
      environment: fields(data["environment"], [:id, :root, :backend, :container]),
      history: messages(data["history"]),
      history_window: fields(data["history_window"], [:before, :total, :turns, :clipped]),
      active: active(data["active"]),
      jobs: decode("jobs", data["jobs"] || []),
      queue: decode("queue", data["queue"]),
      approval: fields(data["approval"], [:id, :name, :arguments, :scope, :reason, :grant]),
      reviewer: fields(data["reviewer"], [:provider, :model, :mode, :kind]),
      decisions:
        Enum.map(
          data["decisions"] || [],
          &fields(&1, ~w(name action source scope reason recommendation mode request)a)
        ),
      skill_index: %{entries: entries, pinned: index["pinned"], automatic: index["automatic"]}
    })
  end

  defp decode("queue", nil), do: Norn.Inbox.new()

  defp decode("queue", data) do
    items =
      for item <- data["items"] do
        fields(item, [:id, :prompt, :files, :skills])
        |> Map.put(:kind, if(item["kind"] == "steer", do: :steer, else: :follow_up))
      end

    %{items: items, paused: data["paused"], error: data["error"]}
  end

  defp decode("notes", rows), do: Enum.map(rows, &fields(&1, [:key, :scope, :text]))

  defp decode("job", job),
    do:
      fields(
        job,
        ~w(id run command status backend started_at timeout_ms duration_ms bytes clipped exit_code output)a
      )

  defp decode("jobs", jobs), do: Enum.map(jobs, &decode("job", &1))
  defp decode("edits", edits), do: Enum.map(edits, &decode("edit", &1))
  defp decode("proposal", data), do: fields(data, [:path, :preview])
  defp decode("edit", data), do: fields(data, ~w(id run path tool created writable preview)a)
  defp decode("children", rows), do: Enum.map(rows, &fields(&1, [:name, :id, :backend, :status]))

  defp decode("graph", rows), do: Enum.map(rows, &fields(&1, Norn.Directory.graph_fields()))

  defp decode("timeline", data) do
    fields(data, [:cursor, :omitted])
    |> Map.put(
      :events,
      Enum.map(data["events"], &fields(&1, ~w(at type ok action count duration_ms)a))
    )
  end

  defp decode(op, rows) when op in ["sessions", "saved"],
    do:
      Enum.map(
        rows,
        &fields(
          &1,
          ~w(id name title source origin parent relation workspace root backend provider model mode auto memory turns queued jobs status delegating merged updated_at)a
        )
      )

  defp decode("diff", rows), do: Enum.map(rows, &fields(&1, [:path, :state, :preview]))
  defp decode(_, value), do: value
end
