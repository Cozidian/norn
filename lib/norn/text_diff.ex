defmodule Norn.TextDiff do
  @moduledoc """
  Bounded, human-readable change previews for UTF-8 workspace files.
  Strip unchanged edges before comparing so edits near the end of a large
  document are visible. Previews are never used as input to a write.
  """
  @context 2
  @max_lines 600

  def preview(before, updated, limit \\ 48 * 1024)
  def preview(same, same, _), do: ""
  def preview(nil, "", _), do: "[empty file created]"
  def preview("", nil, _), do: "[empty file removed]"

  def preview(before, updated, limit) when is_integer(limit) and limit >= 512 do
    {prefix, left, right} = skip(lines(before), lines(updated), [])
    {suffix, left, right} = skip(Enum.reverse(left), Enum.reverse(right), [])
    top = prefix |> Enum.take(@context) |> Enum.reverse()
    bottom = Enum.take(suffix, @context)
    start = length(prefix) - length(top) + 1
    changes = compare(Enum.reverse(left), Enum.reverse(right), limit)

    ([{:eq, top} | changes] ++ [{:eq, bottom}])
    |> Enum.flat_map(fn
      {:skip, text} -> [text]
      {:eq, rows} -> Enum.map(rows, &("  " <> clip(&1, div(limit, 16))))
      {op, rows} -> Enum.map(rows, &(marker(op) <> &1))
    end)
    |> then(&["@@ line #{start} @@" | &1])
    |> Enum.join("\n")
    |> clip(limit)
  end

  defp lines(nil), do: []
  defp lines(""), do: []

  defp lines(text) do
    case List.pop_at(String.split(text, "\n"), -1) do
      {"", rows} -> rows
      {last, rows} -> rows ++ [last <> "\n\\ No newline at end of file"]
    end
  end

  defp skip([line | a], [line | b], acc), do: skip(a, b, [line | acc])
  defp skip(a, b, acc), do: {acc, a, b}

  # For long paragraphs or single-line data, center the two excerpts on
  # the first changed byte instead of showing only unchanged text.
  defp compare([a], [b], limit) when byte_size(a) + byte_size(b) > div(limit, 2) do
    offset = max(0, :binary.longest_common_prefix([a, b]) - 80)
    [{:del, [window(a, offset, limit)]}, {:ins, [window(b, offset, limit)]}]
  end

  # Bound the worst case of Myers on unrelated files. Show both sides
  # explicitly as a changed range when a fine-grained comparison is costly.
  defp compare(a, b, limit) when length(a) + length(b) > @max_lines do
    [{:skip, "[large changed range]"}] ++
      excerpt(:del, a, limit) ++ excerpt(:ins, b, limit)
  end

  defp compare(a, b, _limit) do
    List.myers_difference(a, b)
    |> Enum.flat_map(fn
      {:eq, rows} when length(rows) > 2 * @context + 1 ->
        [
          {:eq, Enum.take(rows, @context)},
          {:skip, "… #{length(rows) - 2 * @context} unchanged lines …"},
          {:eq, Enum.take(rows, -@context)}
        ]

      chunk ->
        [chunk]
    end)
  end

  defp window(text, 0, limit), do: clip(text, div(limit, 3))

  defp window(text, offset, limit) do
    tail = binary_part(text, offset, byte_size(text) - offset) |> String.replace_invalid("")
    "… " <> clip(tail, div(limit, 3))
  end

  defp excerpt(_, [], _), do: []

  defp excerpt(op, rows, limit) do
    count = length(rows)
    selected = Enum.take(rows, div(@max_lines, 2))
    part = selected |> Enum.join("\n") |> clip(div(limit, 3)) |> String.split("\n")
    clipped = if count > length(selected), do: [{:skip, "[preview clipped]"}], else: []
    [{op, part} | clipped]
  end

  defp marker(:ins), do: "+ "
  defp marker(:del), do: "- "

  defp clip(text, limit) when byte_size(text) <= limit, do: text

  defp clip(text, limit) do
    head = binary_part(text, 0, limit - 20) |> String.replace_invalid("")
    head <> "\n[preview clipped]"
  end
end
