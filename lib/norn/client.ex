defmodule Norn.Client do
  @moduledoc """
  Client interface for a local runtime or a service at {:socket, root}.
  Subscriptions send {:norn, id, subscription, event} to the calling process.
  Dropping a subscription never cancels work.
  """
  alias Norn.{Runtime, Server}

  def prepare(flags) do
    store = unless flags["ephemeral"], do: Path.join(Norn.Journal.root(), "history")
    opts = flags |> Map.put_new("stream", true) |> Map.put(:managed_environment, true)
    with {:ok, config, _} <- Norn.Options.build(opts, store), do: {:ok, config}
  end

  def open(config, resume, provider, model) do
    opts = Keyword.merge(config, provider: provider, model: model)
    if resume, do: Norn.resume(resume, Keyword.delete(opts, :system)), else: Norn.session(opts)
  end

  def command(endpoint, id, op, args \\ %{})
  def command(:local, id, op, args), do: Runtime.command(id, op, args)

  def command({:socket, root}, id, op, args) do
    case Server.request(Map.merge(args, %{"op" => op, "id" => id}), root) do
      {:ok, data} when op == "info" and not is_map_key(data, "skill_index") ->
        {:error, :incompatible_service}

      {:ok, true} ->
        :ok

      {:ok, data} ->
        {:ok, decode(op, data)}

      err ->
        err
    end
  end

  def submit(:local, id, params) do
    with {:ok, _} <- Norn.attach(id) do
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
    case Norn.attach(id) do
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
          Server.request(Map.put(query, "id", id), root, fn data ->
            notify.(decode_event(data))
          end)
        rescue
          _ -> {:error, :invalid_response}
        end

      notify.({:finished, result})
    end)
  end

  @usage_fields ~w(input_tokens output_tokens total_tokens cost_usd)a
  defp decode_event(%{"type" => "approval"} = e),
    do: {:approval, e["request"], e["name"], e["arguments"]}

  defp decode_event(%{"type" => "approval_resolved"} = e),
    do: {:approval_resolved, e["id"], e["choice"]}

  defp decode_event(%{"type" => "delta"} = e), do: {:delta, e["delta"]}
  defp decode_event(%{"type" => "started"} = e), do: {:started, e["prompt"]}
  defp decode_event(%{"type" => "model_started"}), do: :model_started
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

  defp decode_event(%{"type" => "usage"} = e),
    do: {:usage, fields(e["report"], @usage_fields ++ [:limits])}

  defp decode_event(e), do: {:unknown, e}

  defp fields(nil, _), do: nil

  defp fields(map, keys) do
    for key <- keys, k = Atom.to_string(key), Map.has_key?(map, k), into: %{}, do: {key, map[k]}
  end

  defp decode("info", data) do
    usage = data["usage"]
    index = data["skill_index"]

    entries =
      for e <- index["entries"] do
        fields(e, [:name, :description, :manual])
        |> Map.put(:scope, if(e["scope"] == "project", do: :project, else: :user))
      end

    history =
      for m <- data["history"], do: fields(m, [:role, :content, :name, :calls, :call_id, :failed])

    fields(
      data,
      ~w(id name origin mode memory persistent permissions tools skills error command_count)a
    )
    |> Map.merge(%{
      environment: fields(data["environment"], [:root, :backend]),
      selection: fields(data["selection"], [:provider, :model, :kind]),
      history: history,
      active: fields(data["active"], [:id, :prompt]),
      approval: fields(data["approval"], [:id, :name, :arguments]),
      skill_index: %{entries: entries, pinned: index["pinned"], automatic: index["automatic"]},
      usage: %{
        reports: usage["reports"],
        totals: fields(usage["totals"], @usage_fields),
        coverage: fields(usage["coverage"], @usage_fields),
        limits: usage["limits"]
      }
    })
  end

  defp decode("notes", rows), do: Enum.map(rows, &fields(&1, [:key, :scope, :text]))
  defp decode("children", rows), do: Enum.map(rows, &fields(&1, [:name, :id, :backend, :status]))
  defp decode("sessions", rows), do: Enum.map(rows, &fields(&1, [:id, :provider, :model, :turns]))
  defp decode("diff", rows), do: Enum.map(rows, &fields(&1, [:path, :state, :preview]))
  defp decode(_, value), do: value
end
