defmodule Norn.TUI.Menu do
  @moduledoc false

  @commands [
    {"model", "Choose a model · new session"},
    {"provider", "Switch providers · new session"},
    {"permissions", "Chat, Read, Agent or Isolated"},
    {"workspace", "Open a directory and select permissions"},
    {"tools", "Inspect tools and approval rules"},
    {"memory", "View, enable or edit global and project notes"},
    {"remember", "Save a named Markdown note"},
    {"forget", "Remove a named note"},
    {"environments", "View parent and child workspaces"},
    {"diff", "Preview a child workspace"},
    {"merge", "Import one reviewed file from a child"},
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

  def permissions(dir, container?, copying?) do
    path = if File.dir?(dir), do: dir, else: "Create " <> dir

    modes = [
      {"agent", "Read files · ask before edits and host Bash"},
      {"read", "Read, search and inspect files"},
      {"isolated",
       if(copying?,
         do: "Fork into a temporary Podman copy",
         else: "Podman · can change files in this directory"
       )},
      {"chat", "Conversation only · disable workspace tools"},
      {"directory", "Choose another directory…"}
    ]

    modes = if container?, do: List.keydelete(modes, "agent", 0), else: modes
    new({:permissions, dir}, "Workspace permissions", modes) |> Map.put(:path, path)
  end

  def memory(enabled) do
    label =
      if enabled,
        do: {"Disable", "Stop loading notes for future turns"},
        else: {"Enable", "Send global and project notes to this provider"}

    new(:memory, "Memory · #{if enabled, do: "on", else: "off"}", [
      {"View", "Inspect local notes"},
      label,
      {"Global", "Remember a preference for every project"},
      {"Project", "Remember a preference for this workspace"},
      {"Forget", "Choose a saved note to remove"}
    ])
  end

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
