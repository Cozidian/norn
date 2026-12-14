defmodule Norn.Transcript do
  @moduledoc """
  A bounded dialogue window over completed messages. Cursors count source
  messages from the start, so appending a turn leaves older cursors valid.
  The original transcript and the model's context are independent of paging.
  """
  @max_messages 160
  @max_bytes 256 * 1024
  @max_message 128 * 1024

  def mode(nil), do: {:ok, :all}
  def mode("all"), do: {:ok, :all}
  def mode("recent"), do: {:ok, :recent}
  def mode("none"), do: {:ok, :none}
  def mode(_), do: {:error, :invalid_history_mode}

  def window(history, :all), do: {history, nil}
  def window(_history, :none), do: {[], nil}

  def window(history, :recent) do
    {:ok, page} = page(history, nil)
    {page.messages, Map.delete(page, :messages)}
  end

  @doc "Copy only conversational text, excluding instructions, tool calls and tool evidence."
  def dialogue(history) do
    for %{role: role, content: text} = message <- history,
        role in [:user, :assistant] and text != "" do
      message |> Map.take([:role, :steering]) |> Map.put(:content, Norn.Journal.dialogue(message))
    end
  end

  def page(history, before, scope \\ :dialogue)

  def page(history, before, scope) when scope in [:dialogue, :prompts] do
    total = length(history)
    cursor = if is_nil(before), do: total, else: before

    if is_integer(cursor) and cursor >= 0 and cursor <= total do
      history = if cursor == total, do: history, else: Enum.take(history, cursor)
      turns = Norn.Context.turns(history)
      page = %{before: cursor, total: total, turns: turns, messages: [], clipped: 0}

      {page, _, _} =
        history
        |> Enum.reverse()
        |> Enum.reduce_while({page, 0, turns}, &take(&1, &2, scope))

      {:ok, if(page.before == 0, do: %{page | before: nil}, else: page)}
    else
      {:error, :invalid_cursor}
    end
  end

  def page(_, _, _), do: {:error, :invalid_scope}

  defp take(%{role: role, content: text} = message, {page, bytes, turn} = state, scope)
       when role in [:user, :assistant] and text != "" and
              (scope == :dialogue or (role == :user and not is_map_key(message, :steering))) do
    text = Norn.Journal.dialogue(message)
    size = min(byte_size(text), @max_message)

    if length(page.messages) >= @max_messages or bytes + size > @max_bytes do
      {:halt, state}
    else
      msg =
        message
        |> Map.take([:role, :steering])
        |> Map.merge(%{content: excerpt(text), turn: turn, clipped: byte_size(text) > size})

      clipped = if size == byte_size(text), do: page.clipped, else: page.clipped + 1
      page = %{page | before: page.before - 1, messages: [msg | page.messages], clipped: clipped}
      previous = if role == :user and message[:steering] != true, do: turn - 1, else: turn
      {:cont, {page, bytes + size, previous}}
    end
  end

  defp take(message, {page, bytes, turn}, _) do
    previous = if message.role == :user and message[:steering] != true, do: turn - 1, else: turn
    {:cont, {%{page | before: page.before - 1}, bytes, previous}}
  end

  def excerpt(text) when byte_size(text) <= @max_message, do: text

  def excerpt(text) do
    n = div(@max_message, 2) - 16
    first = binary_part(text, 0, n) |> String.replace_invalid("")
    last = binary_part(text, byte_size(text) - n, n) |> String.replace_invalid("")
    first <> "\n[message clipped]\n" <> last
  end
end
