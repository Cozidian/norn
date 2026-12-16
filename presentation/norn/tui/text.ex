defmodule Norn.TUI.Text do
  @moduledoc false
  alias Norn.TUI.Input

  # One logical line takes at least one screen row. Find the visible tail
  # before cleaning or wrapping e.g. many thousands of lines of build output.
  def tail(_, n) when n <= 0, do: ""

  def tail(text, n) do
    offset = start(text, byte_size(text), n)
    binary_part(text, offset, byte_size(text) - offset)
  end

  defp start(_, 0, _), do: 0

  defp start(text, stop, n) do
    offset = max(0, stop - 4096)
    matches = :binary.matches(text, "\n", scope: {offset, stop - offset})

    case length(matches) do
      count when count >= n -> elem(Enum.at(matches, count - n), 0) + 1
      count -> start(text, offset, n - count)
    end
  end

  def single(text), do: text |> Input.clean() |> String.replace("\n", "↵")

  def split(left, right, w) do
    gap = w - width(left) - width(right)
    if gap > 1, do: left <> String.duplicate(" ", gap) <> right, else: left
  end

  def wrap(text, w), do: String.split(text, "\n") |> Enum.flat_map(&chunks(&1, w))

  # Only prose may move a word to the next line. Editors, code, diffs and
  # approval requests must keep every cell of the original text.
  def prose(line, w), do: flow(line, min(w, 96), [])

  defp flow(line, w, rows) do
    case cut(line, w) do
      {_, ""} ->
        Enum.reverse([line | rows])

      {"", _} ->
        Enum.reverse(rows, wrap(line, w))

      {part, rest} ->
        case List.last(:binary.matches(part, " ")) do
          {at, _} when at > 0 ->
            next = binary_part(line, at + 1, byte_size(line) - at - 1)
            flow(next, w, [binary_part(part, 0, at) | rows])

          _ ->
            flow(rest, w, [part | rows])
        end
    end
  end

  defp chunks(text, w) when byte_size(text) <= w, do: [text]

  defp chunks(text, w) do
    if Regex.match?(~r/\A[ -~]+\z/, text) do
      # Printable ASCII has one cell per byte, including very long lines.
      for i <- 0..(byte_size(text) - 1)//w,
          do: binary_part(text, i, min(w, byte_size(text) - i))
    else
      chunks(text, w, [])
    end
  end

  defp chunks(text, w, acc) do
    {line, rest} = cut(text, w)

    cond do
      rest == "" ->
        Enum.reverse([line | acc])

      line != "" ->
        chunks(rest, w, [line | acc])

      # A wide glyph in a single-cell terminal must still advance.
      true ->
        {_, tail} = String.next_grapheme(rest)
        if tail == "", do: Enum.reverse(["…" | acc]), else: chunks(tail, w, ["…" | acc])
    end
  end

  def width(text), do: text |> String.graphemes() |> Enum.sum_by(&cells/1)
  defp cells(<<cp::utf8, _::binary>>) when cp < 128, do: 1
  defp cells(<<cp::utf8, _::binary>>), do: max(0, :prim_tty.npwcwidth(cp))

  def clip(text, w) when byte_size(text) <= w, do: text
  def clip(text, w), do: elem(cut(text, w), 0)

  defp cut(text, w) do
    rest = skip(text, w)
    {binary_part(text, 0, byte_size(text) - byte_size(rest)), rest}
  end

  defp skip("", _), do: ""
  defp skip(text, n) when n <= 0, do: text

  defp skip(<<cp, next, _::binary>> = text, n) when cp < 128 and next < 128,
    do: skip(binary_part(text, 1, byte_size(text) - 1), n - 1)

  defp skip(text, n) do
    {char, rest} = String.next_grapheme(text)
    size = cells(char)
    if size > n, do: text, else: skip(rest, n - size)
  end
end
