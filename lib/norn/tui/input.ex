defmodule Norn.TUI.Input do
  @moduledoc false

  @keys %{
    "\e[A" => :up,
    "\e[B" => :down,
    "\e[C" => :right,
    "\e[D" => :left,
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
    <<5>> => :end,
    <<21>> => :clear,
    <<23>> => :word,
    <<16>> => :models,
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

  defp decode("\e" <> _ = bytes, keys) do
    case Regex.run(~r/^\e(?:\[[0-?]*[ -\/]*[@-~]|O.|[^O\[])/s, bytes) do
      [code] ->
        tail = binary_part(bytes, byte_size(code), byte_size(bytes) - byte_size(code))

        case Map.fetch(@keys, code) do
          {:ok, key} -> decode(tail, [key | keys])
          :error -> decode(tail, keys)
        end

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

  defp decode(<<_, rest::binary>>, keys), do: decode(rest, keys)

  # Strip terminal controls, including C1 and bidi overrides, before display.
  def clean(text) do
    text
    |> String.replace_invalid()
    |> String.replace("\t", "  ")
    |> String.replace(~r/[\x00-\x09\x0B-\x1F\x7F-\x9F\x{202A}-\x{202E}\x{2066}-\x{2069}]/u, "")
  end

  # The cursor sits between the two strings. Move by grapheme, not byte.
  def edit({left, right}, :left) do
    {head, last} = pop(left)
    {head, last <> right}
  end

  def edit({left, right}, :right) do
    {char, tail} = String.next_grapheme(right) || {"", ""}
    {left <> char, tail}
  end

  def edit({left, right}, :backspace), do: {elem(pop(left), 0), right}
  def edit({left, right}, :delete), do: {left, elem(String.next_grapheme(right) || {"", ""}, 1)}
  def edit({left, right}, :home), do: {"", left <> right}
  def edit({left, right}, :end), do: {left <> right, ""}
  def edit({left, right}, :word), do: {String.replace(left, ~r/\S+\s*$/u, ""), right}
  def edit(_, :clear), do: {"", ""}
  def edit(pair, :newline), do: edit(pair, "\n")
  def edit(pair, {:paste, text}), do: edit(pair, text)
  def edit({left, right}, text) when is_binary(text), do: {left <> text, right}
  def edit(pair, _), do: pair

  defp pop(""), do: {"", ""}

  defp pop(text) do
    last = String.last(text)
    {binary_part(text, 0, byte_size(text) - byte_size(last)), last}
  end
end
