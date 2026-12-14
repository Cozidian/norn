defmodule Norn.TUI.Composer do
  @moduledoc false
  alias Norn.TUI.{History, Input}

  # The prompt and its attachments stay in place while the command palette
  # takes arguments. Only a command selected in the palette enters this mode.
  def begin_command(s, name, value \\ "", notice \\ nil) do
    %{s | entry: {name, {value, ""}}, menu: nil, notice: notice, scroll: 0}
  end

  def edit_command(s, key) when key in [:escape, :interrupt],
    do: %{s | entry: nil, notice: nil}

  def edit_command(%{entry: {_, {"", ""}}} = s, :backspace),
    do: edit_command(s, :escape)

  def edit_command(%{entry: {name, {left, right}}} = s, :enter) do
    case String.trim(left <> right) do
      "" -> %{s | notice: "Enter a value or press Esc to return to your draft."}
      args -> {:command, %{s | entry: nil, notice: nil}, name, args}
    end
  end

  def edit_command(%{entry: {name, pair}} = s, key) do
    pair =
      if key in [:up, :down] do
        case Input.vertical(pair, key) do
          :single -> pair
          next -> next
        end
      else
        Input.edit(pair, key)
      end

    %{s | entry: {name, pair}, notice: nil}
  end

  def insert(%{draft: {left, _}} = s, {:paste, text}) do
    text = if String.trim(left) == "", do: History.literal(text), else: text
    insert(s, text)
  end

  def insert(s, key),
    do: %{s | draft: Input.edit(s.draft, key), notice: nil, recall: nil, scroll: 0}

  def prompt(%{draft: {left, right}}) do
    case String.trim(left <> right) do
      "//" <> literal -> "/" <> literal
      text -> text
    end
  end

  def move(s, key) do
    case if(s.recall, do: :single, else: Input.vertical(s.draft, key)) do
      :single -> recall(s, if(key == :up, do: 1, else: -1))
      draft -> %{s | draft: draft}
    end
  end

  defp recall(s, direction) do
    {index, draft, context} = s.recall || {-1, s.draft, s.context}
    next = index + direction

    cond do
      next < 0 ->
        %{s | draft: draft, context: context, recall: nil}

      next >= length(s.history) ->
        s

      true ->
        {prompt, selected} = Enum.at(s.history, next)

        %{
          s
          | draft: {History.literal(prompt), ""},
            context: selected,
            recall: {next, draft, context},
            notice: nil
        }
    end
  end

  def sent(s, prompt) do
    %{
      s
      | draft: {"", ""},
        context: [],
        notice: nil,
        scroll: 0,
        recall: nil,
        history: [{prompt, s.context} | s.history]
    }
  end
end
