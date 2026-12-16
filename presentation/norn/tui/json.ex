defmodule Norn.TUI.JSON do
  @moduledoc false

  # Validate first, then indent the original tokens. Decoding to a map and
  # encoding again would silently reorder fields, drop duplicate keys and
  # change number literals. Bound the work even for adversarial nesting.
  @tokens ~r/"(?:[^"\\]++|\\.)*+"|\{\s*\}|\[\s*\]|[{}\[\],:]|[^\s"{}\[\],:]+/u

  def pretty(text) when byte_size(text) <= 65_536 do
    case Elixir.JSON.decode(text) do
      {:ok, data} when is_map(data) or is_list(data) ->
        @tokens
        |> Regex.scan(text)
        |> Enum.reduce_while({0, 0, []}, &indent/2)
        |> case do
          {0, _, parts} -> parts |> Enum.reverse() |> IO.iodata_to_binary()
          _ -> nil
        end

      _ ->
        nil
    end
  end

  def pretty(_), do: nil

  defp indent(_, {depth, lines, _}) when depth > 32 or lines > 2048, do: {:halt, nil}

  defp indent([token], {depth, lines, parts}) do
    {level, extra, part} =
      case token do
        open when open in ["{", "["] -> {depth + 1, 1, [open, newline(depth + 1)]}
        close when close in ["}", "]"] -> {depth - 1, 1, [newline(depth - 1), close]}
        "," -> {depth, 1, [",", newline(depth)]}
        ":" -> {depth, 0, ": "}
        "{" <> _ -> {depth, 0, "{}"}
        "[" <> _ -> {depth, 0, "[]"}
        value -> {depth, 0, value}
      end

    {:cont, {level, lines + extra, [part | parts]}}
  end

  defp newline(depth), do: ["\n", String.duplicate("  ", depth)]
end
