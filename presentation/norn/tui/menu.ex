defmodule Norn.TUI.Menu do
  @moduledoc false

  @commands [
    {"model", "Choose a model · new session"},
    {"provider", "Switch providers · new session"},
    {"handoff", "Copy dialogue to another model"},
    {"permissions", "Chat, Read, Agent or Isolated"},
    {"auto", "Review risky actions or ask every time · clear exceptions"},
    {"workspace", "Open a directory and select permissions"},
    {"tools", "Inspect tools and approval rules"},
    {"decisions", "See recent permissions and reviewer decisions"},
    {"doctor", "Check this runtime and session offline"},
    {"run", "Propose a background command"},
    {"jobs", "Watch output or stop background jobs"},
    {"changes", "Review or undo text edits in this session"},
    {"details", "Toggle tool calls, output and full code blocks   Ctrl-O"},
    {"memory", "View, enable or edit global and project notes"},
    {"remember", "Save a named Markdown note"},
    {"forget", "Remove a named note"},
    {"environments", "View parent and child workspaces"},
    {"diff", "Preview a child workspace"},
    {"merge", "Import one reviewed file from a child"},
    {"skills", "Select instructions for this turn   $"},
    {"files", "Attach workspace text for this turn   @"},
    {"clear", "Remove next-turn selections"},
    {"queue", "Review, edit or pause follow-ups"},
    {"steer", "Correct an active run   Tab"},
    {"cancel", "Stop the active run   Esc"},
    {"sessions", "Switch live conversations   Ctrl-S"},
    {"tree", "Open Yggdrasil in a browser"},
    {"history", "Find, revise or branch from a prompt   Ctrl-R"},
    {"earlier", "Load older messages in this conversation"},
    {"resume", "Open a saved conversation"},
    {"archive", "Close an idle chat · keep its saved conversation"},
    {"rename", "Name this conversation"},
    {"new", "Fresh conversation · same workspace"},
    {"branch", "Copy conversation · share workspace"},
    {"fork", "Copy conversation and files to DIR"},
    {"save", "Save conversation to FILE"},
    {"usage", "Token counts, costs and limits"},
    {"context", "Message budget, clipped results and session limits"},
    {"help", "Show keyboard shortcuts"},
    {"quit", "Leave terminal · service sessions continue"}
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

  def start_commands do
    entries =
      Enum.filter(@commands, fn {name, _} ->
        name in ~w(provider sessions resume tree help quit)
      end)

    new(:commands, "Start a conversation", entries)
  end

  def permissions(dir, container?, copying?, engine) do
    path = if File.dir?(dir), do: dir, else: "Create " <> dir

    engines = if container?, do: [engine], else: [engine | ["docker", "podman"] -- [engine]]

    isolated =
      for name <- engines do
        detail =
          if copying?,
            do: "Fork into a temporary copy",
            else: "Can change files in this directory"

        {"isolated · " <> String.capitalize(name), detail}
      end

    modes =
      [
        {"agent", "Workspace edits and host Bash · /auto for reviews"},
        {"read", "Read, search and inspect files"}
      ] ++
        isolated ++
        [
          {"chat", "Conversation only · disable workspace tools"},
          {"directory", "Choose another directory…"}
        ]

    modes = if container?, do: List.keydelete(modes, "agent", 0), else: modes
    new({:permissions, dir}, "Workspace permissions", modes) |> Map.put(:path, path)
  end

  def approvals(auto, remembered) do
    current = if auto, do: "Auto", else: "Ask"
    count = Enum.sum(Map.values(remembered))

    new(:approvals, "Tool approvals · #{current} · this session", [
      {"Auto", "Review risky actions and unknown commands"},
      {"Ask", "Review every tool request"},
      {"Reset", "Forget all remembered approvals (#{count})"}
    ])
    |> Map.put(:at, if(auto, do: 0, else: 1))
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

  def providers(names) do
    rows =
      names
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

  def files(paths), do: new(:files, "Workspace files · UTF-8 text", Enum.map(paths, &{&1, ""}))

  def queue(queue) do
    items =
      for item <- queue.items do
        label = if item.kind == :steer, do: "Steer", else: "Next"
        {item.id, label <> " · " <> item.prompt}
      end

    action =
      if queue.paused,
        do: {"Resume", "Continue with current permissions"},
        else: {"Pause", "Hold follow-ups after the current turn"}

    note = if queue.paused, do: "paused", else: "in order"
    new(:queue, "Queue · " <> note, items ++ [action, {"Clear all", "Review before clearing"}])
  end

  def item(item) do
    new({:queued, item}, "Queued message", [
      {"Keep", "Leave in queue"},
      {"Edit", "Move to the editor"},
      {"Remove", "Withdraw this message"}
    ])
  end

  def sessions(items, current) do
    here = File.cwd!()

    items =
      Enum.sort_by(items, fn item ->
        {item.id != current, item.status != "approval", item[:root] != here,
         item.status not in ["running", "background"], -(item[:updated_at] || 0)}
      end)

    conversations(:sessions, "Live conversations · all workspaces", items, current)
  end

  def saved(items, local?) do
    title =
      if local?,
        do: "Saved conversations · continue in a new journal",
        else: "Saved conversations · live and earlier"

    conversations(:saved, title, items, nil)
  end

  defp conversations(kind, title, items, current) do
    new(kind, title, conversation_rows(items, current))
    |> Map.put(:roots, Map.new(items, &{&1.id, &1[:root]}))
  end

  defp conversation_rows(items, current) do
    for item <- items do
      label = item.name || item.title || "Untitled"
      state = if current == item.id, do: "current · #{item.status}", else: item.status
      pending = if item.queued > 0, do: " · #{item.queued} queued", else: ""
      jobs = if (item[:jobs] || 0) > 0, do: " · #{item.jobs} jobs", else: ""
      workspace = if item[:root], do: "   " <> item.root, else: ""
      source = if item[:source] == "history", do: "   local copy", else: ""

      {item.id,
       "#{state}   #{label}#{pending}#{jobs}#{workspace}#{source}   #{item.provider} / #{item.model} · #{item.turns} turns"}
    end
  end

  def refresh(m, replacement) do
    selected = Enum.at(m.rows, m.at)
    next = filter(replacement, m.query)
    at = Enum.find_index(next.rows, &(selected && elem(&1, 0) == elem(selected, 0))) || 0
    %{next | at: at}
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
            name == key ->
              :exact

            String.starts_with?(name, key) ->
              :prefix

            String.contains?(name, key) ->
              :contains

            (m.kind in [:commands, :skills, :queue, :sessions, :saved, :jobs, :edits] or
               match?({:history, _}, m.kind)) and
                String.contains?(String.downcase(detail), key) ->
              :description

            true ->
              :skip
          end
        end)
        |> then(fn groups ->
          Enum.flat_map([:exact, :prefix, :contains, :description], &Map.get(groups, &1, []))
        end)
      end

    %{m | query: query, at: 0, rows: rows}
  end
end
