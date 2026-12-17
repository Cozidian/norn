defmodule Norn.Timeline do
  @moduledoc """
  Read the latest 160 activity records from a private journal without
  disclosing messages, filenames, tool arguments, evidence or decisions'
  request IDs. The byte cursor follows only complete records. Replaying this
  projection never runs tools or repairs history.
  """
  alias Norn.Journal

  @limit 160
  @events ~w(opened renamed started model_started tool_started tool_finished
    approval_requested permission review_started finished queued dequeued steered
    queue_cleared queue_paused queue_resumed edited undone files_merged
    job_started job_finished compacted skills_selected files_selected approvals_changed)

  def read(store, id, cursor \\ 0) do
    with {:ok, {events, total}, next} <-
           Journal.reduce(store, id, {:queue.new(), 0}, &record/2, cursor) do
      {:ok, %{cursor: next, events: :queue.to_list(events), omitted: max(0, total - @limit)}}
    end
  end

  defp record(%{"type" => type, "at" => at} = e, {events, count})
       when type in @events and is_integer(at) do
    kind =
      case {type, e["name"]} do
        {"tool_started", "delegate"} -> "delegate_started"
        {"tool_finished", "delegate"} -> "delegate_finished"
        _ -> type
      end

    item = Map.merge(%{type: kind, at: at}, details(type, e))
    tail = if count >= @limit, do: :queue.drop(events), else: events
    {:queue.in(item, tail), count + 1}
  end

  defp record(_, acc), do: acc

  defp details("permission", %{"action" => action}) when action in ~w(allow deny ask),
    do: %{action: action}

  defp details("files_merged", %{"count" => count}) when is_integer(count),
    do: %{count: count}

  defp details(type, %{"ok" => ok} = e)
       when type in ~w(tool_finished finished) and is_boolean(ok) do
    if is_integer(e["duration_ms"]),
      do: %{ok: ok, duration_ms: e["duration_ms"]},
      else: %{ok: ok}
  end

  defp details(_, _), do: %{}
end
