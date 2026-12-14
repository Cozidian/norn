defmodule Norn.Activity do
  @moduledoc """
  Transient run progress shared by late subscribers. Never journal streaming
  text or replay tool arguments and results through the activity snapshot.
  """
  @max_bytes 64 * 1024

  def new do
    %{
      steps: 0,
      calls: 0,
      current: nil,
      recent: [],
      progress: nil,
      partial: "",
      clipped: false,
      omitted: 0
    }
  end

  def observe(a, :model_started),
    do: %{a | steps: a.steps + 1, current: nil, partial: "", clipped: false}

  def observe(a, {:delta, chunk}) when is_binary(chunk) do
    text = a.partial <> chunk

    if byte_size(text) > @max_bytes do
      # Leave space for the next group of deltas rather than copying 64 KiB
      # on every token. Detach from any much larger underlying binary.
      n = div(@max_bytes * 3, 4)

      tail =
        binary_part(text, byte_size(text) - n, n) |> String.replace_invalid("") |> :binary.copy()

      %{a | partial: tail, clipped: true}
    else
      %{a | partial: text}
    end
  end

  def observe(a, {:agent_progress, text}),
    do: %{a | progress: clip(text), partial: "", clipped: false}

  def observe(a, {:compacted, count}), do: %{a | omitted: count}

  def observe(a, {:tool_started, name, _}) do
    %{a | calls: a.calls + 1, current: clip(name), partial: "", clipped: false}
  end

  def observe(a, {:tool_finished, name, {outcome, _}}) do
    row = %{name: clip(name), ok: outcome == :ok}
    %{a | current: nil, recent: Enum.take([row | a.recent], 8)}
  end

  def observe(a, _), do: a

  defp clip(text) when byte_size(text) <= 1024, do: text
  defp clip(text), do: (binary_part(text, 0, 1020) |> String.replace_invalid("")) <> "…"
end
