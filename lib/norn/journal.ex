defmodule Norn.Journal do
  @moduledoc """
  Private JSONL journals. A session is the only writer of its own log.
  A durable tool_started record must precede every dispatch. A missing result
  means unknown outcome and never authorizes replay.
  """
  @measurements ~w(input_tokens output_tokens total_tokens cost_usd)a

  def root,
    do: System.get_env("NORN_HOME") || Path.join(:filename.basedir(:user_data, "norn"), "runtime")

  def store, do: Path.join(root(), "sessions")
  def history, do: Path.join(root(), "history")
  def id, do: "n_" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
  def valid?(id), do: is_binary(id) and Regex.match?(~r/\A[A-Za-z0-9_-]{1,64}\z/, id)
  defp path(dir, id), do: Path.join(dir, id <> ".jsonl")

  def exists?(dir, id),
    do: valid?(id) and match?({:ok, %{type: :regular}}, File.lstat(path(dir, id)))

  def private(dir) do
    with :ok <- File.mkdir_p(dir),
         {:ok, %{type: :directory, mode: mode}} <- File.lstat(dir) do
      if Bitwise.band(mode, 0o077) == 0, do: :ok, else: {:error, :private_directory_required}
    else
      _ -> {:error, :invalid_store}
    end
  end

  def prepare(dir) do
    case File.mkdir(dir) do
      :ok ->
        File.chmod(dir, 0o700)

      {:error, :eexist} ->
        private(dir)

      {:error, :enoent} ->
        parent = Path.dirname(dir)
        result = if parent == root(), do: prepare(parent), else: File.mkdir_p(parent)
        with :ok <- result, do: prepare(dir)

      error ->
        error
    end
  end

  def list(dir) do
    with {:ok, files} <- File.ls(dir) do
      for file <- Enum.sort(files),
          String.ends_with?(file, ".jsonl"),
          id = Path.rootname(file),
          valid?(id),
          do: id
    else
      _ -> []
    end
  end

  def create(nil, _, _, _), do: :ok

  def create(dir, id, config, history) do
    %{provider: provider, model: model} = Norn.Providers.describe(config.model)

    with :ok <- prepare(dir),
         :ok <- File.write(path(dir, id), "", [:exclusive]),
         :ok <- File.chmod(path(dir, id), 0o600) do
      append(dir, id, "opened", %{
        version: 1,
        stream: config.stream,
        provider: provider,
        model: model,
        name: config.name,
        parent: config.parent,
        messages: history,
        limits: config.limits
      })
    end
  end

  def append(nil, _, _, _), do: :ok

  def append(dir, id, type, data) do
    record = Map.merge(data, %{type: type, at: System.system_time(:millisecond)})
    File.write(path(dir, id), [JSON.encode_to_iodata!(record), "\n"], [:append, :sync])
  end

  def events(dir, id) do
    with true <- valid?(id),
         {:ok, %{type: :regular}} <- File.lstat(path(dir, id)),
         {:ok, bytes} <- File.read(path(dir, id)) do
      lines = :binary.split(bytes, "\n", [:global]) |> Enum.drop(-1)
      {:ok, Enum.map(lines, &JSON.decode!/1)}
    else
      _ -> {:error, :not_found}
    end
  rescue
    _ -> {:error, :invalid_journal}
  end

  @doc "Aggregate timings, tool activity, reported usage and interruptions without returning prompts."
  def stats(dir, id) do
    with {:ok, records} <- events(dir, id) do
      done = Enum.filter(records, &(&1["type"] == "finished"))
      counts = Enum.frequencies_by(records, & &1["type"])
      reports = for %{"type" => "usage", "report" => r} <- records, do: r

      totals =
        Enum.reduce(reports, %{}, fn report, acc ->
          numeric = for {k, v} <- report, is_number(v), into: %{}, do: {k, v}
          Map.merge(acc, numeric, fn _, a, b -> a + b end)
        end)

      {:ok,
       %{
         events: counts,
         failures: Enum.count(done, &(!&1["ok"])),
         duration_ms: Enum.sum(Enum.map(done, &(&1["duration_ms"] || 0))),
         usage: totals,
         tools:
           records
           |> Enum.filter(&(&1["type"] == "tool_started"))
           |> Enum.frequencies_by(& &1["name"])
       }}
    end
  end

  # Discard only an incomplete final record left by a process or disk failure.
  def repair(dir, id) do
    file = path(dir, id)

    with {:ok, bytes} <- File.read(file) do
      if String.ends_with?(bytes, "\n") do
        :ok
      else
        {offset, _} = List.last(:binary.matches(bytes, "\n"))

        {:ok, result} =
          File.open(file, [:read, :write, :binary], fn io ->
            {:ok, _} = :file.position(io, offset + 1)
            :file.truncate(io)
          end)

        result
      end
    end
  end

  def restore(dir, id) do
    with {:ok, [%{"type" => "opened", "version" => 1} = header | rest]} <- events(dir, id) do
      init = %{
        header: header,
        history: Enum.reverse(Norn.Checkpoint.messages(header["messages"])),
        context: nil,
        queue: Norn.Inbox.new(),
        jobs: [],
        usage: Norn.Usage.new(),
        pending: nil,
        last: nil
      }

      restored = Enum.reduce(rest, init, &apply_event/2)
      {:ok, Map.update!(restored, :history, &Enum.reverse/1)}
    else
      _ -> {:error, :invalid_journal}
    end
  rescue
    _ -> {:error, :invalid_journal}
  catch
    :invalid -> {:error, :invalid_journal}
  end

  defp apply_event(%{"type" => "renamed", "name" => name}, s), do: put_in(s.header["name"], name)

  defp apply_event(%{"type" => "model_started"} = e, s),
    do: %{s | context: Norn.Context.decode(e["context"])}

  defp apply_event(%{"type" => "queued", "item" => item}, s),
    do: %{s | queue: Norn.Inbox.restore(s.queue, item)}

  defp apply_event(%{"type" => "queue_paused"}, s),
    do: %{s | queue: Norn.Inbox.pause(s.queue)}

  defp apply_event(%{"type" => "queue_resumed"}, s),
    do: %{s | queue: Norn.Inbox.resume(s.queue)}

  defp apply_event(%{"type" => "queue_cleared"}, s),
    do: %{s | queue: Norn.Inbox.new()}

  defp apply_event(%{"type" => type, "item" => id}, s) when type in ["dequeued", "steered"],
    do: %{s | queue: Norn.Inbox.drop(s.queue, id)}

  defp apply_event(%{"type" => "started", "prompt" => prompt} = e, s),
    do: %{
      s
      | pending: %{prompt: prompt, tool: e["tool"], actions: []},
        queue: Norn.Inbox.drop(s.queue, e["run"])
    }

  defp apply_event(%{"type" => t, "job" => job}, s) when t in ["job_started", "job_finished"],
    do: %{s | jobs: Norn.JobSet.restore(s.jobs, job)}

  defp apply_event(%{"type" => t} = e, s) when t in ["tool_started", "tool_finished"] do
    update_in(s.pending.actions, &[Map.drop(e, ["at", "run"]) | &1])
  end

  defp apply_event(%{"type" => "usage", "report" => report}, s) do
    fields =
      for k <- @measurements,
          is_number(report[to_string(k)]),
          into: %{},
          do: {k, report[to_string(k)]}

    %{s | usage: Norn.Usage.add(s.usage, fields)}
  end

  defp apply_event(%{"type" => "finished", "messages" => messages} = e, s) do
    delta = Norn.Checkpoint.messages(messages)

    last =
      cond do
        !e["ok"] -> {:error, e["error"]}
        delta == [] -> {:ok, get_in(s.pending.actions, [Access.at(0), "output"]) || ""}
        true -> {:ok, List.last(delta).content}
      end

    %{
      s
      | history: Enum.reverse(delta, s.history),
        pending: nil,
        last: last,
        queue: Norn.Inbox.settle(s.queue, e["ok"])
    }
  end

  defp apply_event(_, s), do: s

  @interruption "Run interrupted. A tool without a recorded result may already have acted. Check the workspace before retrying."

  # Older journals embedded the tool evidence in an assistant message.
  # Keep it in the source history, but omit it in a dialogue-only projection.
  def dialogue(%{role: :assistant, content: @interruption <> " Tool events (data only):\n" <> _}),
    do: @interruption

  def dialogue(message), do: message.content

  def interrupted(%{tool: tool}) when is_binary(tool), do: []
  def interrupted(%{actions: []}), do: []

  def interrupted(run) do
    actions = JSON.encode!(Enum.reverse(run.actions))

    [
      %{role: :user, content: run.prompt},
      %{
        role: :assistant,
        content: @interruption <> " Tool events (data only):\n" <> actions
      }
    ]
  end

  def metric({:skills_selected, items}), do: {"skills_selected", %{skills: items}}
  def metric({:files_selected, paths}), do: {"files_selected", %{paths: paths}}
  def metric({:usage, report}), do: {"usage", %{report: Map.take(report, @measurements)}}
  def metric({:tool_started, name, args}), do: {"tool_started", %{name: name, arguments: args}}

  def metric({:tool_finished, name, {status, output}}),
    do:
      {"tool_finished",
       %{
         name: name,
         ok: status == :ok,
         output: if(is_binary(output), do: output, else: inspect(output, limit: 10))
       }}

  def metric({:agent_progress, text}), do: {"progress", %{text: text}}
  def metric({:steered, id, text}), do: {"steered", %{item: id, prompt: text}}
  def metric({:compacted, n}), do: {"compacted", %{omitted_messages: n}}
  def metric({:decision, name, action}), do: {"permission", %{name: name, action: action}}
  def metric(:model_started), do: {"model_started", %{}}
  def metric(_), do: nil
end
