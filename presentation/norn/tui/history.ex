defmodule Norn.TUI.History do
  @moduledoc false
  alias Norn.{Client, ProviderCLI}
  alias Norn.TUI.{Input, Menu}

  def open(s, cursors \\ [nil]) do
    case page(s, hd(cursors)) do
      {:ok, %{messages: []}} ->
        fail(s, "No completed prompts in this conversation.")

      {:ok, data} ->
        items = Enum.reverse(data.messages)
        rows = for m <- items, do: {"Turn #{m.turn}", m.content}
        prev = if data.before, do: [{"Earlier", "Find older prompts"}], else: []
        next = if tl(cursors) == [], do: [], else: [{"Newer", "Go forward a page"}]

        nav = %{
          cursors: cursors,
          before: data.before,
          items: Map.new(items, &{"Turn #{&1.turn}", &1})
        }

        menu = Menu.new({:history, nav}, "Prompt history · newest first", rows ++ prev ++ next)
        %{s | menu: menu, scroll: 0, notice: nil}

      {:error, reason} ->
        fail(s, reason)
    end
  end

  defp page(s, cursor) do
    Client.command(s.endpoint, s.id, "transcript", %{"scope" => "prompts", "before" => cursor})
  end

  def select(s, nav, "Earlier"), do: open(s, [nav.before | nav.cursors])
  def select(s, nav, "Newer"), do: open(s, tl(nav.cursors))

  def select(s, nav, key) do
    item = Map.fetch!(nav.items, key)
    label = if s.draft == {"", ""}, do: "Recall", else: "Insert"

    actions =
      unless item.clipped do
        [
          {label, "Copy prompt text to the editor"},
          {"Revise", "Branch before this turn and edit its prompt"}
        ]
      else
        []
      end

    rows =
      actions ++
        [
          {"Branch", "Through this turn · share workspace and grants"},
          {"Handoff", "Through this turn · choose another model"},
          {"Back", "Return to prompts"}
        ]

    %{s | menu: Menu.new({:past_prompt, item, nav.cursors}, key, rows)}
  end

  # A recalled user message from another client can begin with '/'. Keep it
  # a model prompt even when the command editor receives it as the first word.
  def literal(text) do
    case String.trim_leading(text) do
      "/" <> _ = prompt -> "/" <> prompt
      _ -> text
    end
  end

  def recall(s, item) do
    text = if String.trim(elem(s.draft, 0)) == "", do: literal(item.content), else: item.content

    %{
      s
      | draft: Input.edit(s.draft, {:paste, text}),
        recall: nil,
        notice: "Prompt text only · check attachments before sending"
    }
  end

  def handoff(s) do
    case page(s, nil) do
      {:ok, %{turns: 0}} -> fail(s, :empty_transcript)
      {:ok, %{turns: n}} -> providers(s, n)
      {:error, reason} -> fail(s, reason)
    end
  end

  def providers(%{run: run} = s, _) when not is_nil(run), do: fail(s, :busy)

  def providers(s, n) do
    menu = %{
      Menu.providers(s.providers)
      | kind: {:handoff, n},
        title: "Handoff through turn #{n} · Choose a provider"
    }

    %{s | menu: menu, scroll: 0, notice: nil}
  end

  def confirm(s, provider, model, turn) do
    kind = {:copy_dialogue, provider, model, turn}

    menu =
      Menu.new(kind, "Copy dialogue through turn #{turn}?", [
        {"Cancel", "Stay in this conversation"},
        {"Continue", "New chat without workspace access"}
      ])

    %{s | menu: menu, notice: nil}
  end

  defp fail(s, reason), do: %{s | notice: ProviderCLI.error(reason), menu: nil}
end
