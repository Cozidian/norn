defmodule Norn.Tools.ShellWords do
  @moduledoc false

  # A literal subset of shell notation. Unmatched bytes, adjacent quoted
  # fragments, substitutions and unsupported operators invalidate the plan.
  # The resulting words are data for workspace operations, never shell input.
  @token ~r/\G(?:[ \t]+|&&|\|\||[|;\n]|>>?|'[^'\n]*'|"(?:\$[A-Z_][A-Z_0-9]*)?(?:[^"\x24\x60\\\n]|\\[nt])*"|\$[A-Z_][A-Z_0-9]*(?:\/[\p{L}\p{N}_.,:\/@%+=-]+)?|(?:~\/)?[\p{L}\p{N}_.,:\/@%+=-]+)/u
  @path ~S"[\w.\/@+-]+"
  @document Regex.compile!(
              "\\Acat\\s+(?:>\\s*(#{@path})\\s+<<\\s*'([A-Za-z_]\\w*)'|<<\\s*'([A-Za-z_]\\w*)'\\s*>\\s*(#{@path}))[ \\t]*\\n(.*)\\z",
              "us"
            )

  def parse(command) do
    command = String.trim(command, " ") |> String.trim_trailing("\n")

    case Regex.run(@document, command) do
      [_, left, first, second, right, rest] ->
        delimiter = first <> second
        lines = String.split(rest, "\n")

        case Enum.split_while(lines, &(&1 != delimiter)) do
          {body, [^delimiter]} ->
            [{:start, [:document, left <> right, Enum.map_join(body, &(&1 <> "\n"))]}]

          _ ->
            nil
        end

      nil ->
        tokens = Regex.scan(@token, command) |> List.flatten()
        if Enum.join(tokens) == command, do: collect(tokens, [], :start, [], true)
    end
  end

  defp collect([], [], _, _, _), do: nil
  defp collect([], current, op, acc, _), do: Enum.reverse([{op, Enum.reverse(current)} | acc])

  defp collect([token | tokens], current, op, acc, separated) do
    cond do
      String.starts_with?(token, [" ", "\t"]) ->
        collect(tokens, current, op, acc, true)

      token == "\n" and current == [] ->
        collect(tokens, current, op, acc, true)

      token in [";", "\n", "&&", "||"] ->
        if current != [] do
          next = if token in [";", "\n"], do: :next, else: token
          collect(tokens, [], next, [{op, Enum.reverse(current)} | acc], true)
        end

      token == "|" ->
        collect(tokens, [:pipe | current], op, acc, true)

      token in [">", ">>"] ->
        redirect = if token == ">", do: :write, else: :append
        collect(tokens, [redirect | current], op, acc, true)

      separated ->
        collect(tokens, [unquote_word(token) | current], op, acc, false)

      true ->
        nil
    end
  end

  defp unquote_word(<<?', rest::binary>>), do: binary_part(rest, 0, byte_size(rest) - 1)
  defp unquote_word(<<?", rest::binary>>), do: variable(binary_part(rest, 0, byte_size(rest) - 1))
  defp unquote_word("~/" <> suffix), do: {:home, suffix}
  defp unquote_word(token), do: variable(token)

  defp variable("$HOME/" <> suffix), do: {:home, suffix}
  defp variable("$PWD/" <> suffix), do: {:pwd, suffix}

  defp variable("$" <> var) do
    case String.split(var, "/", parts: 2) do
      [key] -> {:variable, key, nil}
      [key, tail] -> {:variable, key, tail}
    end
  end

  defp variable(token), do: token
end
