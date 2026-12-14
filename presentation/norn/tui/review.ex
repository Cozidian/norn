defmodule Norn.TUI.Review do
  @moduledoc false
  alias Norn.{Client, ProviderCLI}
  alias Norn.TUI.Menu

  def list(s) do
    case Client.command(s.endpoint, s.id, "edits") do
      {:ok, []} ->
        close(
          s,
          "No text edits to review in this session. Shell and document changes are separate."
        )

      {:ok, edits} ->
        rows =
          for e <- edits do
            op = if e.created, do: "Created", else: "Updated"
            {e.id, "#{op}   #{e.path}"}
          end

        menu = Menu.new(:edits, "Session changes · newest first", rows)
        menu = if match?(%{kind: :edits}, s.menu), do: Menu.refresh(s.menu, menu), else: menu
        %{s | menu: menu, scroll: 0, notice: nil}

      {:error, reason} ->
        close(s, ProviderCLI.error(reason))
    end
  end

  def open(s, id) do
    case Client.command(s.endpoint, s.id, "edit", %{"edit" => id}) do
      {:ok, edit} ->
        menu = Menu.new({:edit, id}, "Review change", []) |> Map.put(:detail, edit)
        %{s | menu: menu, scroll: 0, notice: nil}

      {:error, reason} ->
        close(s, ProviderCLI.error(reason))
    end
  end

  def key(s, _, key) when key in [:escape, :left, :interrupt], do: list(s)
  def key(s, _, :up), do: %{s | scroll: max(s.scroll - 1, 0)}
  def key(s, _, :down), do: %{s | scroll: s.scroll + 1}
  def key(s, _, :home), do: %{s | scroll: 0}

  def key(%{run: nil, menu: %{detail: %{writable: true} = edit}} = s, id, "u") do
    title = if edit.created, do: "Remove the created file?", else: "Restore the previous text?"
    action = if edit.created, do: "Remove file", else: "Restore text"

    menu =
      Menu.new({:undo, id}, title, [
        {"Keep", "Leave this file unchanged"},
        {"Undo", action <> " if it still matches"}
      ])
      |> Map.put(:path, edit.path)

    %{s | menu: menu, scroll: 0}
  end

  def key(s, _, _), do: s

  def confirm(s, id, key) when key in [:escape, :interrupt, :left], do: open(s, id)
  def confirm(s, _, key) when key in [:up, :down], do: %{s | menu: Menu.move(s.menu, 1)}

  def confirm(%{menu: %{at: 1}} = s, id, :enter) do
    case Client.command(s.endpoint, s.id, "undo", %{"edit" => id}) do
      :ok -> close(s, "Change undone · /changes for earlier edits")
      {:error, reason} -> close(s, ProviderCLI.error(reason))
    end
  end

  def confirm(s, id, :enter), do: open(s, id)
  def confirm(s, _, _), do: s

  defp close(s, message), do: %{s | menu: nil, scroll: 0, notice: message}
end
