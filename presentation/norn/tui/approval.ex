defmodule Norn.TUI.Approval do
  @moduledoc false
  alias Norn.Feedback
  alias Norn.TUI.Text

  # Exact arguments are always readable by paging, regardless of the
  # transcript's detail setting. Escape invisible characters in keys too.
  def fields(args) do
    raw =
      args
      |> JSON.encode!()
      |> String.replace(~r/[\p{Cc}\p{Cf}]/u, fn char ->
        char |> :json.encode_binary_escape_all() |> IO.iodata_to_binary() |> String.trim("\"")
      end)

    Norn.TUI.JSON.pretty(raw) || raw
  end

  @choices [{"y", "Yes"}, {"n", "No"}, {"a", "Always allow"}]
  defp choices(%{folder_grant: true}), do: @choices ++ [{"s", "Allow folder"}]
  defp choices(_), do: @choices

  def decision(%{decision: :grant, folder_grant: true}), do: :grant

  def decision(%{decision: choice}) when choice in [:allow, :deny, :always], do: choice

  def decision(%{approval: {name, key, _}, decision: input} = s),
    do: Feedback.decision(name, key, input, Map.get(s, :folder_grant, false))

  def select(s, direction) when direction in [:left, :right, :up, :down] do
    step = if direction in [:left, :up], do: -1, else: 1

    choice =
      Enum.at([:allow, :deny, :always, :grant], Integer.mod(index(s) + step, length(choices(s))))

    %{s | decision: choice}
  end

  # Only a deliberate, complete answer selects Yes or Always. In particular
  # a paste cannot confirm a request or leave an affirmative choice armed.
  def select(s, {:paste, _}), do: %{s | decision: ""}
  def select(s, key) when key in [:backspace, :clear, :delete], do: %{s | decision: ""}

  def select(s, key) when is_binary(key) do
    key = String.downcase(key)

    input = if is_atom(s.decision), do: "", else: s.decision
    input = if byte_size(input) < 13, do: input <> key, else: input

    %{s | decision: input}
  end

  def select(s, _), do: s

  defp index(s), do: %{allow: 0, deny: 1, always: 2, grant: 3}[decision(s)]

  def hint(s, w) do
    preview =
      cond do
        s.preview -> "Tab exact request   "
        elem(s.approval, 0) in ["replace_text", "apply_patch"] -> "Tab diff   "
        true -> ""
      end

    short = if preview == "", do: "", else: "Tab view  "

    [
      preview <> "↑↓ select   Enter confirm   Esc cancel   PgUp/Dn scroll   ^S sessions",
      preview <> "↑↓ select   Enter confirm   Esc cancel   PgUp/Dn scroll",
      preview <> "↑↓ choose  Enter confirm  Esc stop",
      short <> "↑↓  Enter confirm  Esc stop",
      short <> "Enter confirm  Esc stop",
      "Enter confirm  Esc stop",
      "Enter confirm"
    ]
    |> Enum.find("Enter", &(Text.width(&1) <= w))
  end

  def controls(s, w, height) do
    selected = index(s)

    command? =
      elem(s.approval, 0) in ~w(bash run_command start_job start_container_job run_host_command)

    what = if command?, do: "command", else: "request"

    details =
      cond do
        w >= 55 -> ["Run once", "Skip this action", "This exact #{what} for this session"]
        w >= 42 -> ["Once", "Skip", "Exact #{what} · session"]
        w >= 31 -> ["Once", "Skip", "This session"]
        true -> ["", "", ""]
      end

    details = details ++ [if(w >= 42, do: "Shown scope · this session", else: "Session")]

    if height < 16 do
      options =
        if length(choices(s)) == 4 and w < 48,
          do: [{"y", "Yes"}, {"n", "No"}, {"a", "Exact"}, {"s", "Folder"}],
          else: choices(s)

      line =
        options
        |> Enum.with_index()
        |> Enum.map_join("  ", fn {{key, label}, i} ->
          if i == selected, do: "› #{key} #{label}", else: "#{key} #{label}"
        end)

      {[{:title, line}], 0, 0}
    else
      rows =
        for {{key, label}, i} <- Enum.with_index(choices(s)) do
          marker = if selected == i, do: "› ", else: "  "
          line = marker <> key <> "  " <> String.pad_trailing(label, 14) <> Enum.at(details, i)
          {if(selected == i, do: :active, else: :normal), line}
        end

      {rows, selected, 0}
    end
  end
end
