defmodule Norn.Archive do
  @moduledoc false
  alias Norn.{Directory, Journal}

  # Only parse a bounded number of recent files. Fold one complete event
  # at a time so browsing history never builds every transcript in memory.
  def list(store, limit \\ 100) do
    live = MapSet.new(Norn.sessions())

    Journal.list(store)
    |> Stream.reject(&MapSet.member?(live, &1))
    |> Stream.map(fn id ->
      path = Path.join(store, id <> ".jsonl")

      case File.lstat(path, time: :posix) do
        {:ok, %{type: :regular, mtime: at}} -> {at, id, path}
        _ -> nil
      end
    end)
    |> Stream.reject(&is_nil/1)
    |> Enum.sort(:desc)
    |> Enum.take(limit)
    |> Enum.flat_map(fn {_, id, path} -> summary(id, path) end)
    |> Enum.sort_by(& &1.updated_at, :desc)
  end

  defp summary(id, path) do
    state =
      File.stream!(path, :line)
      |> Enum.reduce(nil, fn line, state ->
        if String.ends_with?(line, "\n") do
          event = JSON.decode!(line)
          row = apply_event(event, state)
          %{row | updated_at: event["at"] || row.updated_at}
        else
          state
        end
      end)

    status =
      cond do
        state.pending -> "interrupted"
        state.paused or MapSet.size(state.queued) > 0 -> "paused"
        true -> "saved"
      end

    row =
      state
      |> Map.drop([:pending, :paused])
      |> Map.merge(%{id: id, status: status, queued: MapSet.size(state.queued)})

    [row]
  rescue
    # A single unreadable or incompatible history entry should not prevent
    # opening the rest. Raw journals remain available by ID.
    _ -> []
  end

  defp apply_event(%{"type" => "opened", "version" => 1} = header, nil) do
    %{
      name: header["name"],
      title: nil,
      provider: header["provider"],
      model: header["model"],
      turns: 0,
      pending: false,
      paused: false,
      queued: MapSet.new(),
      updated_at: 0
    }
    |> add_turns(header["messages"])
  end

  defp apply_event(%{"type" => "started", "run" => run}, row),
    do: %{row | pending: true, queued: MapSet.delete(row.queued, run)}

  defp apply_event(%{"type" => "finished", "messages" => messages}, row),
    do: add_turns(%{row | pending: false}, messages)

  defp apply_event(%{"type" => "renamed", "name" => name}, row), do: %{row | name: name}

  defp apply_event(%{"type" => "queued", "item" => %{"id" => id}}, row),
    do: %{row | queued: MapSet.put(row.queued, id)}

  defp apply_event(%{"type" => type, "item" => id}, row) when type in ["steered", "dequeued"],
    do: %{row | queued: MapSet.delete(row.queued, id)}

  defp apply_event(%{"type" => "queue_cleared"}, row),
    do: %{row | queued: MapSet.new(), paused: false}

  defp apply_event(%{"type" => "queue_paused"}, row), do: %{row | paused: true}
  defp apply_event(%{"type" => "queue_resumed"}, row), do: %{row | paused: false}
  defp apply_event(_, row), do: row

  defp add_turns(row, messages) do
    Enum.reduce(messages, row, fn
      %{"role" => "user", "content" => text} = m, acc when not is_map_key(m, "steering") ->
        %{acc | turns: acc.turns + 1, title: acc.title || Directory.title([], text)}

      _, acc ->
        acc
    end)
  end
end
