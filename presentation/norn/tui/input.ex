defmodule Norn.TUI.Input do
  @moduledoc false

  @keys %{
    "\e[A" => :up,
    "\e[B" => :down,
    "\e[C" => :right,
    "\e[D" => :left,
    "\e[1;5D" => :word_left,
    "\e[1;5C" => :word_right,
    "\e[1;3D" => :word_left,
    "\e[1;3C" => :word_right,
    "\eb" => :word_left,
    "\ef" => :word_right,
    "\e\x7f" => :word,
    "\ed" => :delete_word,
    "\eOA" => :up,
    "\eOB" => :down,
    "\eOC" => :right,
    "\eOD" => :left,
    "\e[H" => :home,
    "\e[F" => :end,
    "\eOH" => :home,
    "\eOF" => :end,
    "\e[1~" => :home,
    "\e[4~" => :end,
    "\e[3~" => :delete,
    "\e[5~" => :page_up,
    "\e[6~" => :page_down,
    "\e\r" => :newline,
    "\e[13;2u" => :newline,
    "\r" => :enter,
    "\n" => :enter,
    "\t" => :tab,
    <<127>> => :backspace,
    <<8>> => :backspace,
    <<3>> => :interrupt,
    <<4>> => :quit,
    <<1>> => :home,
    <<2>> => :left,
    <<6>> => :right,
    <<5>> => :end,
    <<21>> => :clear,
    <<23>> => :word,
    <<15>> => :output,
    <<16>> => :models,
    <<18>> => :history,
    <<19>> => :sessions,
    <<11>> => :commands,
    <<12>> => :redraw
  }

  # A single OTP I/O request returns the available chunk, not a whole line.
  def chunk(_, data), do: {:done, data, []}

  def read(owner) do
    case :io.request(:standard_io, {:get_until, :unicode, "", __MODULE__, :chunk, []}) do
      bytes when is_binary(bytes) and byte_size(bytes) > 0 ->
        send(owner, {:input, bytes})
        read(owner)

      _ ->
        send(owner, :eof)
    end
  end

  def decode(bytes), do: decode(bytes, [])
  defp decode("", keys), do: {Enum.reverse(keys), ""}

  # Bracketed pastes are always literal editor input. Never execute a newline
  # or a slash command just because it was in the clipboard.
  defp decode("\e[200~" <> rest = bytes, keys) do
    case :binary.split(rest, "\e[201~") do
      [text, tail] ->
        text = text |> String.replace(~r/\r\n?/, "\n") |> clean()
        decode(tail, [{:paste, text} | keys])

      [_] ->
        {Enum.reverse(keys), bytes}
    end
  end

  # Terminals without SGR support can still send classic mouse reports.
  # Consume all three bytes, including clicks, so none reach the composer.
  defp decode(<<"\e[M", button, _x, _y, tail::binary>>, keys),
    do: decode(tail, mouse(button - 32, keys))

  defp decode("\e[M" <> _ = bytes, keys), do: {Enum.reverse(keys), bytes}

  defp decode("\e" <> _ = bytes, keys) do
    case Regex.run(~r/^\e(?:\[[0-?]*[ -\/]*[@-~]|O.|[^O\[])/s, bytes) do
      [code] ->
        tail = binary_part(bytes, byte_size(code), byte_size(bytes) - byte_size(code))

        decode(tail, sequence(code, keys))

      nil ->
        {Enum.reverse(keys), bytes}
    end
  end

  defp decode(<<cp::utf8, rest::binary>>, keys) do
    char = <<cp::utf8>>

    case Map.fetch(@keys, char) do
      {:ok, key} -> decode(rest, [key | keys])
      :error when cp >= 32 and cp not in 127..159 -> decode(rest, [char | keys])
      _ -> decode(rest, keys)
    end
  end

  defp decode(<<_, rest::binary>> = bytes, keys) when byte_size(bytes) < 4 do
    case :unicode.characters_to_binary(bytes, :utf8, :utf8) do
      {:incomplete, "", _} -> {Enum.reverse(keys), bytes}
      _ -> decode(rest, keys)
    end
  end

  defp decode(<<_, rest::binary>>, keys), do: decode(rest, keys)

  defp sequence("\e[<" <> report, keys) do
    case Regex.run(~r/\A(\d{1,3});\d+;\d+M\z/, report) do
      [_, button] -> mouse(String.to_integer(button), keys)
      _ -> keys
    end
  end

  defp sequence(code, keys) do
    case Map.fetch(@keys, code) do
      {:ok, key} -> [key | keys]
      :error -> keys
    end
  end

  # The lower two bits indicate direction, bits 2–4 are modifiers.
  defp mouse(button, keys) when button in 64..95 and rem(button, 4) == 0, do: [:wheel_up | keys]
  defp mouse(button, keys) when button in 64..95 and rem(button, 4) == 1, do: [:wheel_down | keys]
  defp mouse(_, keys), do: keys

  defdelegate clean(text), to: Norn.Feedback

  # The cursor sits between the two strings. Move by grapheme, not byte.
  def edit({left, right}, :left) do
    {head, last} = pop(left)
    {head, last <> right}
  end

  def edit({left, right}, :right) do
    {char, tail} = String.next_grapheme(right) || {"", ""}
    {left <> char, tail}
  end

  def edit({left, right}, :word_left) do
    keep = left |> String.reverse() |> String.replace(~r/^\s*\S*/u, "") |> String.reverse()
    {keep, binary_part(left, byte_size(keep), byte_size(left) - byte_size(keep)) <> right}
  end

  def edit({left, right}, :word_right) do
    tail = String.replace(right, ~r/^\s*\S*/u, "")
    {left <> binary_part(right, 0, byte_size(right) - byte_size(tail)), tail}
  end

  def edit({left, right}, :word), do: {elem(edit({left, right}, :word_left), 0), right}
  def edit({left, right}, :delete_word), do: {left, elem(edit({left, right}, :word_right), 1)}

  def edit({left, right}, :backspace), do: {elem(pop(left), 0), right}
  def edit({left, right}, :delete), do: {left, elem(String.next_grapheme(right) || {"", ""}, 1)}
  def edit({left, right}, :home), do: {"", left <> right}
  def edit({left, right}, :end), do: {left <> right, ""}
  def edit(_, :clear), do: {"", ""}
  def edit(pair, :newline), do: edit(pair, "\n")
  def edit(pair, {:paste, text}), do: edit(pair, text)
  def edit({left, right}, text) when is_binary(text), do: {left <> text, right}
  def edit(pair, _), do: pair

  # Move across logical lines while composing. Single-line drafts still
  # use the arrow keys for prompt recall, including the original unsent text.
  def vertical({left, right} = draft, direction) do
    {head, before} = List.pop_at(String.split(left, "\n"), -1)
    [tail | after_lines] = String.split(right, "\n")
    column = String.length(head)

    case {direction, before, after_lines} do
      {:up, [_ | _], _} ->
        {line, earlier} = List.pop_at(before, -1)
        {a, b} = String.split_at(line, column)
        {Enum.join(earlier ++ [a], "\n"), b <> "\n" <> head <> right}

      {:down, _, [line | later]} ->
        {a, b} = String.split_at(line, column)
        {left <> tail <> "\n" <> a, Enum.join([b | later], "\n")}

      {_, [], []} ->
        :single

      _ ->
        draft
    end
  end

  defp pop(""), do: {"", ""}

  defp pop(text) do
    last = String.last(text)
    {binary_part(text, 0, byte_size(text) - byte_size(last)), last}
  end
end
