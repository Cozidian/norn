defmodule Norn.TUI.Menu do
  @moduledoc false

  @commands [
    {"model", "Choose a model · new session"},
    {"provider", "Switch providers · new session"},
    {"skills", "Select instructions for this turn   $"},
    {"files", "Attach workspace text for this turn   @"},
    {"clear", "Remove next-turn selections"},
    {"sessions", "Switch conversations"},
    {"new", "Fresh conversation · same workspace"},
    {"branch", "Copy conversation · share workspace"},
    {"fork", "Copy conversation and files to DIR"},
    {"save", "Save conversation to FILE"},
    {"usage", "Token counts, costs and limits"},
    {"help", "Show keyboard shortcuts"},
    {"quit", "Exit Norn"}
  ]

  @providers %{
    "codex" => "ChatGPT · Codex CLI login",
    "anthropic" => "Claude · API key",
    "google" => "Gemini · API key or Google OAuth",
    "ollama" => "Local models · Ollama",
    "openai" => "OpenAI API · separate billing",
    "openrouter" => "OpenRouter · API key"
  }

  def commands, do: new(:commands, "Commands", @commands)

  def providers do
    rows =
      Norn.Providers.list()
      |> Enum.sort_by(&{&1 != "codex", &1})
      |> Enum.map(&{&1, Map.get(@providers, &1, "Custom provider")})

    new(:providers, "Choose a provider", rows)
  end

  def skills(skills) do
    rows =
      for item <- Norn.Skills.list(skills) do
        label = if item.scope == :project, do: "project · ", else: ""
        {item.name, label <> item.description}
      end

    new(:skills, "Skills · next turn", rows)
  end

  def files(root) do
    rows =
      root
      |> Norn.Workspace.paths(skip: ~w(node_modules _build deps .venv .cache))
      |> Stream.reject(&String.match?(&1, ~r/[\p{Cc}\p{Cf}]/u))
      |> Enum.take(5_000)
      |> Enum.sort()
      |> Enum.map(&{&1, ""})

    new(:files, "Workspace files · UTF-8 text", rows)
  end

  def sessions(ids, current) do
    rows =
      for id <- ids, %{selection: s, history: h} <- [Norn.info(id)] do
        count = Enum.count(h, &(&1.role == :user))

        {id,
         "#{s.provider} / #{s.model} · #{count} turns" <>
           if(id == current, do: " · current", else: "")}
      end

    new(:sessions, "Conversations", rows)
  end

  def new(kind, title, rows) do
    %{kind: kind, title: title, all: rows, rows: rows, query: "", at: 0, error: nil}
  end

  def move(%{rows: []} = m, _), do: m
  def move(m, n), do: %{m | at: Integer.mod(m.at + n, length(m.rows))}

  def filter(m, query) do
    key = String.downcase(query)

    rows =
      if key == "" do
        m.all
      else
        m.all
        |> Enum.group_by(fn {label, detail} ->
          name = String.downcase(label)

          cond do
            name == key -> :exact
            String.starts_with?(name, key) -> :prefix
            String.contains?(name, key) -> :contains
            m.kind == :skills and String.contains?(String.downcase(detail), key) -> :description
            true -> :skip
          end
        end)
        |> then(fn groups ->
          Enum.flat_map([:exact, :prefix, :contains, :description], &Map.get(groups, &1, []))
        end)
      end

    %{m | query: query, at: 0, rows: rows}
  end
end
