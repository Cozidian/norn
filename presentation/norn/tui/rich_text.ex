defmodule Norn.TUI.RichText do
  @moduledoc false
  alias Norn.TUI.{Input, Text}
  alias Norn.TUI.JSON, as: Json

  @fence ~r/^ {0,3}(`{3,}|~{3,})\s*(.*)$/u
  @inline ~r/`[^`]+`|\*\*[^*]+\*\*/u
  @tokens ~r/"(?:[^"\\]++|\\.)*+"\s*:?|'(?:[^'\\]++|\\.)*+'|\b(?:defmodule|defp?|do|end|fn|case|when|if|else|for|in|with|return|import|from|class|function|const|let|var|async|await|true|false|null|nil|None|True|False|\d+(?:\.\d+)?)\b/u
  @preview 8

  # Return text and trusted style names only. The terminal renderer applies
  # ANSI codes after wrapping. Never interpret terminal escapes in a reply.
  def message(text, width, expanded, room) do
    if byte_size(text) > 65_536 do
      text |> Text.tail(room) |> Input.clean() |> Text.wrap(width) |> Enum.map(&{:normal, &1})
    else
      clean = Input.clean(text)

      case json(clean) do
        nil ->
          # Bound work on every streaming redraw. A fence may start above
          # the viewport, so only skip unseen lines for ordinary prose.
          visible =
            if String.contains?(clean, ["```", "~~~"]), do: clean, else: Text.tail(clean, room)

          blocks(String.split(visible, "\n"), width, expanded, room)

        pretty ->
          block("json", pretty, width, expanded, room)
      end
    end
  end

  def output(text, width, expanded, room) do
    case json(text) do
      nil -> nil
      pretty -> block("json", pretty, width, expanded, room)
    end
  end

  def field(line), do: {:spans, highlight("json", line)}

  defp json(text) do
    if String.starts_with?(String.trim_leading(text), ["{", "["]), do: Json.pretty(text)
  end

  defp blocks([], _, _, _), do: []

  defp blocks([line | rest], w, expanded, room) do
    case Regex.run(@fence, line) do
      [_, fence, info] ->
        {code, rest} = Enum.split_while(rest, &(not closes?(&1, fence)))
        rest = if rest == [], do: [], else: tl(rest)
        text = Enum.join(code, "\n")
        kind = String.trim(info)
        pretty = if kind in ["", "json", "JSON"], do: json(text)
        label = if pretty, do: "json", else: kind
        block(label, pretty || text, w, expanded, room) ++ blocks(rest, w, expanded, room)

      nil ->
        paragraph(line, w) ++ blocks(rest, w, expanded, room)
    end
  end

  defp closes?(line, fence) do
    end_marker = String.trim(line)
    String.starts_with?(end_marker, fence) and String.trim(end_marker, String.first(fence)) == ""
  end

  defp paragraph(line, w) do
    case Regex.run(~r/^\#{1,6}\s+(.+)$/u, line) do
      [_, title] ->
        Enum.map(Text.prose(title, w), &{:title, &1})

      nil ->
        line
        |> String.replace(~r/^(\s*)[-*] /u, "\\1• ")
        |> Text.prose(w)
        |> Enum.map(fn part ->
          {:spans, spans(@inline, part, &inline/1)}
        end)
    end
  end

  defp inline("`" <> text), do: {:code, String.trim_trailing(text, "`")}
  defp inline("**" <> text), do: {:title, String.trim_trailing(text, "**")}

  defp block(kind, text, w, expanded, room) do
    gutter = if w >= 8, do: "│ ", else: ""
    width = w - Text.width(gutter)
    lines = Text.wrap(text, width)
    fold = not expanded and length(lines) > @preview + 4
    visible = if fold, do: Enum.take(lines, @preview), else: Enum.take(lines, -room)
    title = if kind == "", do: "code", else: kind
    header = {:assistant, if(gutter == "", do: title, else: "╭─ " <> title)}

    rows =
      for line <- visible do
        {:spans, [{:dim, gutter} | highlight(kind, line)]}
      end

    if fold do
      [header | rows] ++ [{:assistant, "╰─ #{length(lines) - @preview} more · Ctrl+O expand"}]
    else
      [header | rows]
    end
  end

  defp highlight(kind, line) when kind in ["diff", "patch"] do
    style =
      case line do
        "+" <> _ -> :inserted
        "-" <> _ -> :removed
        "@@" <> _ -> :brand
        _ -> :normal
      end

    [{style, line}]
  end

  defp highlight(kind, line) when kind in ["text", "plain", "plaintext"], do: [{:normal, line}]
  defp highlight(_, line) when byte_size(line) > 2048, do: [{:normal, line}]
  defp highlight(_, line), do: spans(@tokens, line, &token/1)

  defp token(<<"\"", _::binary>> = string) do
    if String.ends_with?(string, ":"), do: {:code, string}, else: {:inserted, string}
  end

  defp token("'" <> _ = string), do: {:inserted, string}
  defp token(<<digit, _::binary>> = number) when digit in ?0..?9, do: {:literal, number}
  defp token(word) when word in ~w(true false null nil None True False), do: {:literal, word}
  defp token(word), do: {:keyword, word}

  defp spans(pattern, line, format) do
    pattern
    |> Regex.split(line, include_captures: true)
    |> Enum.with_index()
    |> Enum.map(fn {piece, i} ->
      if rem(i, 2) == 0, do: {:normal, piece}, else: format.(piece)
    end)
    |> Enum.reject(fn {_, text} -> text == "" end)
  end
end
