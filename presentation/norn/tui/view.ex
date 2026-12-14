defmodule Norn.TUI.View do
  @moduledoc false
  alias Norn.TUI.{Conversation, Input, Jobs, Text}
  import Norn.TUI.Text, only: [single: 1, split: 3, clip: 2, width: 1, wrap: 2]

  @styles %{
    brand: "1;36",
    title: "1",
    dim: "90",
    user: "1;35",
    assistant: "36",
    event: "0",
    error: "1;31",
    inserted: "32",
    removed: "31",
    warn: "33",
    active: "1;7;36",
    normal: "0"
  }

  def frame(s, {cols, rows}, tick, color?) do
    w = max(1, cols - 4)
    {input, offset, cursor} = editor(s, max(1, w - 2), min(5, max(1, rows - 11)))
    {top, bottom} = chrome(s, w, tick)
    bottom = [{:dim, rule(w)} | input] ++ [{:dim, rule(w)} | bottom]
    height = max(0, rows - length(top) - length(bottom))
    body = body(s, w, height)
    lines = Enum.take(top ++ body ++ bottom, -rows)

    rendered =
      for {style, text} <- lines do
        text = "  " <> clip(single(text), w)
        if color?, do: "\e[#{Map.fetch!(@styles, style)}m" <> text <> "\e[0m", else: text
      end

    {rendered, {max(1, rows - length(bottom) + 2 + offset), min(cols, cursor + 5)}}
  end

  defp chrome(s, w, tick) do
    model =
      if s.selection,
        do: "#{s.selection.provider}  /  #{s.selection.model}",
        else: "choose a model"

    tokens = s.usage && s.usage.totals[:total_tokens]
    stats = if tokens, do: "#{tokens} tokens", else: s.id || "new session"

    stats =
      case s.model_context do
        %{bytes: used, limit: cap} when is_integer(cap) and cap > 0 and used * 5 >= cap * 4 ->
          "#{div(100 * used, cap)}% context  ·  " <> stats

        _ ->
          stats
      end

    workspace =
      if s.root,
        do: "  ·  " <> String.replace_prefix(s.root, System.user_home!() <> "/", "~/"),
        else: "  ·  @ to open here"

    brand = if s.endpoint == :local, do: "◈ NORN", else: "◈ NORN · service"
    active = Enum.count(s.jobs, &Jobs.running?/1)
    stats = if active == 0, do: stats, else: "#{active} running · /jobs  ·  #{stats}"
    identity = if s.name, do: "  ·  " <> s.name, else: ""

    top = [
      {:brand, split("#{brand}   #{model}#{identity}", stats, w)},
      {:normal, s.access <> if(s.config[:memory], do: "  ·  Memory on", else: "") <> workspace},
      {:dim, rule(w)}
    ]

    hint =
      cond do
        s.approval && !s.menu ->
          preview =
            cond do
              s.preview -> "Tab exact request   "
              elem(s.approval, 0) in ["replace_text", "apply_patch"] -> "Tab diff   "
              true -> ""
            end

          preview <> "Empty Enter denies   Esc cancel   PgUp review   ^S sessions"

        match?(%{kind: {:job, _}}, s.menu) ->
          "Esc jobs   r refresh   PgUp/PgDn scroll" <>
            if(s.menu.detail.status == "running", do: "   x stop", else: "")

        match?(%{kind: {:edit, _}}, s.menu) ->
          "Esc changes   ↑↓ / PgUp/PgDn scroll" <>
            if(s.menu.detail.writable && !s.run, do: "   u undo…", else: "")

        match?(%{kind: {:undo, _}}, s.menu) ->
          "↑↓ select   Enter confirm   Esc back"

        match?(%{kind: {:copy_dialogue, _, _, _}}, s.menu) ->
          "↑↓ select   Enter confirm   Esc cancel"

        s.menu && match?({:models, _, _}, s.menu.kind) ->
          "↑↓ select   Enter choose   ← providers   Esc back   ^D quit"

        s.menu ->
          "↑↓ select   Enter choose   Esc back   ^D quit"

        s.entry ->
          "Enter run command   Esc return to draft"

        s.run && w < 54 ->
          "Enter queue  Tab steer  Esc cancel"

        s.run ->
          "Enter queue   Tab steer   Esc cancel   /queue review   PgUp/PgDn scroll"

        s.queue.paused ->
          "/queue to review or resume    Enter adds a follow-up"

        s.scroll > 0 ->
          "PgUp/PgDn scroll   ·   Esc latest"

        w < 54 ->
          "/ menu  $ skill  @ file  ^D quit"

        true ->
          "/ commands   $ skill   @ file   ^P model   ^S sessions   ^D quit"
      end

    status =
      cond do
        s.approval && !s.menu ->
          {:warn, "Approval required  ·  " <> elem(s.approval, 0)}

        s.notice && !s.menu ->
          {:warn, s.notice}

        s.run || s.job ->
          spinner = Enum.at(~w(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦ ⠧ ⠇ ⠏), rem(tick, 10))

          {:brand,
           spinner <> if(s.job, do: " Loading choices…", else: " " <> Conversation.status(s))}

        true ->
          nil
      end

    queue =
      if s.queue.items != [] && !s.approval && !s.menu do
        item = hd(s.queue.items)

        label =
          cond do
            item.kind == :steer -> "Steering"
            s.queue.paused -> "Paused"
            true -> "Queued"
          end

        preview = s.queue.error || item.prompt

        {if(s.queue.paused, do: :warn, else: :brand),
         "#{label} · #{length(s.queue.items)}   #{preview}"}
      end

    attention =
      cond do
        s.menu ->
          nil

        s.attention == 1 ->
          {:warn, "1 other session needs approval · Ctrl-S to switch"}

        s.attention > 1 ->
          {:warn, "#{s.attention} other sessions need approval · Ctrl-S to switch"}

        s.other_runs > 0 ->
          {:dim, "#{s.other_runs} running elsewhere · Ctrl-S to switch"}

        true ->
          nil
      end

    {top, Enum.reject([attention, queue, status, {:normal, hint}], &is_nil/1)}
  end

  defp body(%{menu: %{kind: {:edit, _}, detail: edit}} = s, w, height) do
    label = if edit.created, do: "Created", else: "Updated"
    head = [{:title, split(label <> "   " <> inspect(edit.path), edit.id, w)}, {:dim, rule(w)}]
    room = max(0, height - length(head))

    rows =
      for line <- String.split(Input.clean(edit.preview), "\n"),
          part <- wrap(line, w),
          do: {change_style(line), part}

    offset = min(s.scroll, max(0, length(rows) - room))
    pad(head ++ Enum.slice(rows, offset, room), height)
  end

  defp body(%{menu: %{kind: {:job, _}, detail: job}} = s, w, height) do
    code = if is_integer(job.exit_code), do: " · exit #{job.exit_code}", else: ""
    label = "Job #{job.status}#{code} · #{job.duration_ms} ms · #{job.bytes} bytes"
    style = if job.status in ["failed", "interrupted", "timed_out"], do: :error, else: :brand
    head = [{style, split(label, job.id, w)}, {:title, "$ " <> job.command}, {:dim, rule(w)}]

    header =
      if job.clipped, do: head ++ [{:warn, "Earlier output clipped · last 64 KiB"}], else: head

    output =
      case job[:output] do
        nil -> "Only the job summary is available after recovery."
        "" -> if Jobs.running?(job), do: "Waiting for output…", else: "No output"
        text -> Input.clean(text)
      end

    room = max(0, height - length(header))
    lines = wrap(output, w)
    start = max(0, length(lines) - room - s.scroll)
    body = for line <- Enum.slice(lines, start, room), do: {:normal, line}
    pad(header ++ body, height)
  end

  defp body(%{menu: %{} = m} = s, w, height) do
    count = length(m.rows)
    title = if count == 0, do: m.title, else: split(m.title, "#{m.at + 1} / #{count}", w)

    note =
      cond do
        match?({:copy_dialogue, _, _, _}, m.kind) ->
          {:copy_dialogue, provider, model, _} = m.kind
          target = "To #{provider} / #{model}"
          warning = "The next prompt shares these messages. They may contain private text."
          details = "Excludes system instructions, tool records, memory and skills."

          Enum.map(wrap(target, w), &{:title, &1}) ++
            Enum.map(wrap(warning, w), &{:warn, &1}) ++ Enum.map(wrap(details, w), &{:normal, &1})

        match?({:past_prompt, _, _}, m.kind) ->
          {:past_prompt, item, _} = m.kind
          note = if item.clipped, do: "Long prompt · preview only\n", else: ""

          wrap(note <> Input.clean(item.content), w)
          |> Enum.take(max(1, height - 8))
          |> Enum.map(&{:assistant, &1})

        match?({:models, _, {:handoff, _}}, m.kind) and !m.error ->
          [{:normal, "Choose the destination model · confirm before copying messages"}]

        match?({:undo, _}, m.kind) ->
          Enum.map(wrap(inspect(m.path), w), &{:warn, &1})

        match?({:permissions, _}, m.kind) ->
          Enum.map(wrap(m.path, w), &{:brand, &1}) ++
            [{:warn, "Enter confirms access · Esc keeps current grants"}]

        match?({:queued, _}, m.kind) ->
          {_, item} = m.kind
          details = Enum.map(item.files, &("@" <> &1)) ++ Enum.map(item.skills, &("$" <> &1))

          wrap(Enum.join([item.prompt | details], "  "), w)
          |> Enum.take(max(1, height - 5))
          |> Enum.map(&{:brand, &1})

        m.error ->
          Enum.map(wrap(m.error, w), &{:warn, &1})

        s.id && match?({:models, _, _}, m.kind) ->
          [{:dim, "New conversation · previous chats stay in /sessions"}]

        m.kind == :workspace ->
          [{:warn, "Enter allows this directory. Esc keeps files private."}]

        m.kind == :saved ->
          [{:dim, "Reopen with no workspace grants · choose /permissions after opening"}]

        true ->
          []
      end

    head = Enum.take([{:title, title}] ++ note ++ [{:normal, ""}], max(0, height - 1))
    size = max(1, height - length(head))
    start = max(0, min(m.at - div(size, 2), count - size))

    items =
      m.rows
      |> Enum.slice(start, size)
      |> Enum.with_index(start)
      |> Enum.map(fn {{label, detail}, i} ->
        active = i == m.at
        marker = if active, do: "› ", else: "  "
        checked = if {m.kind, label} in s.context, do: "✓ ", else: ""

        text =
          cond do
            m.kind in [:sessions, :saved, :edits] -> detail <> "   " <> label
            detail == "" -> label
            true -> label <> "   " <> detail
          end

        style =
          cond do
            active -> :active
            m.kind == :sessions and String.starts_with?(detail, "approval") -> :warn
            true -> :normal
          end

        {style, marker <> checked <> text}
      end)

    items =
      cond do
        s.job || (m.error && count == 0) ->
          []

        count > 0 ->
          items

        m.all != [] ->
          [{:dim, "No matches. Backspace to edit or Esc to go back."}]

        m.kind == :skills ->
          [{:dim, "No indexed skills. Check norn skills list and --no-skills."}]

        m.kind == :saved ->
          [{:dim, "No saved conversations here. Choose a live session with Ctrl-S."}]

        true ->
          [{:dim, "No files found in this workspace."}]
      end

    pad(head ++ items, height)
  end

  defp body(s, w, height) do
    pinned = Enum.map(s.skills.pinned, &("$" <> &1 <> " · pinned"))

    selected =
      Enum.map(s.context, fn {k, name} -> if(k == :files, do: "@", else: "$") <> name end)

    context =
      case pinned ++ selected ++ preview(s) do
        [] ->
          []

        names ->
          lines = wrap("◆ " <> Enum.join(names, "   "), w)
          limit = max(1, min(4, div(height, 3)))

          lines =
            if length(lines) > limit,
              do: ["◆ #{length(names)} selections · showing last" | Enum.take(lines, 1 - limit)],
              else: lines

          Enum.map(lines, &{:brand, &1})
      end

    room = max(0, height - length(context))

    rows =
      if s.log == [] and s.activity.partial == "" and is_nil(s.approval),
        do: welcome(w, room),
        else: transcript(s, w, room)

    Enum.take(rows ++ context, height)
  end

  # Use the runtime's selector, including its exclusions and precedence.
  defp preview(%{draft: {left, right}} = s) do
    if s.approval || s.entry || s.skills.pinned != [] || Keyword.has_key?(s.context, :skills) ||
         left <> right == "" || String.starts_with?(left, "/") do
      []
    else
      for item <- Norn.Skills.select(s.skills, left <> right), do: "$#{item.name} · auto"
    end
  end

  defp welcome(w, height) do
    lines =
      if w >= 48 and height >= 8 do
        [
          {:brand, "  ╱╲  ╱╲     N O R N"},
          {:brand, "  ╲ ╳ ╱      "},
          {:dim, "  ╱╲╱╲╲      Ask a question or bring in context."},
          {:normal, ""},
          {:normal, "  $   Select a skill for this turn"},
          {:normal, "  @   Attach a file from the workspace"},
          {:normal, "  /   Permissions, tools, memory and environments"}
        ]
      else
        [{:dim, "Type a prompt or / for commands"}]
      end

    pad(List.duplicate({:normal, ""}, div(max(0, height - length(lines)), 3)) ++ lines, height)
  end

  defp change_style("+ " <> _), do: :inserted
  defp change_style("- " <> _), do: :removed
  defp change_style("@@" <> _), do: :brand
  defp change_style("[preview" <> _), do: :warn
  defp change_style(_), do: :normal

  defp transcript(s, w, room) do
    entries =
      cond do
        s.activity.partial == "" ->
          s.log

        s.activity.clipped ->
          [{:assistant, "[earlier streaming text clipped]\n" <> s.activity.partial} | s.log]

        true ->
          [{:assistant, s.activity.partial} | s.log]
      end

    entries =
      if s.approval, do: [{:warn, s.preview || elem(s.approval, 2)} | entries], else: entries

    lines =
      entries
      |> Stream.flat_map(fn {role, text} ->
        {label, prefix} =
          case role do
            :user -> {"You", ""}
            :assistant -> {"Norn", ""}
            :event -> {nil, "· "}
            :warn -> {"Review action", ""}
            :error -> {"Failed", ""}
          end

        header = if label, do: [{:normal, ""}, {role, label}], else: []
        style = if label == nil or role in [:warn, :error], do: role, else: :normal

        visible = Text.tail(text, room + s.scroll)
        visible = if byte_size(visible) == byte_size(text), do: prefix <> visible, else: visible

        rows =
          for line <- wrap(Input.clean(visible), w) do
            cond do
              role == :warn and change_style(line) in [:inserted, :removed] ->
                {change_style(line), line}

              role == :assistant and String.starts_with?(line, ["# ", "## ", "### "]) ->
                {:title, line}

              role == :assistant and String.starts_with?(line, ["~~~", "```"]) ->
                {:assistant, line}

              role == :event and String.starts_with?(line, "· ✓") ->
                {:inserted, line}

              true ->
                {style, line}
            end
          end

        Enum.reverse(header ++ rows)
      end)
      |> Enum.take(room + s.scroll)
      |> Enum.take(-room)
      |> Enum.reverse()

    pad(lines, room)
  end

  defp editor(s, w, limit) do
    {prefix, left, right, hint} =
      cond do
        match?(%{kind: {:edit, _}}, s.menu) ->
          hint =
            cond do
              s.run -> "Finish this turn before undoing an edit"
              !s.menu.detail.writable -> "Read-only · /permissions to change access"
              true -> "Recorded change · undo checks the current file"
            end

          {"· ", "", "", hint}

        match?(%{kind: {:copy_dialogue, _, _, _}}, s.menu) ->
          {"· ", "", "", "No prompt sent until you write one"}

        match?(%{kind: {:undo, _}}, s.menu) ->
          {"· ", "", "", "Only this edit · all other files are left alone"}

        match?(%{kind: {:job, _}}, s.menu) ->
          live = Jobs.running?(s.menu.detail) && s.scroll == 0
          {"· ", "", "", if(live, do: "Following output…", else: "Output snapshot")}

        s.menu ->
          {"⌕ ", s.menu.query, "", "Type to filter"}

        s.approval ->
          {l, r} = s.decision
          {"› ", l, r, "Type your decision"}

        s.entry ->
          {name, {l, r}} = s.entry
          {"› ", "/" <> name <> " " <> l, r, ""}

        s.run && s.draft == {"", ""} ->
          {"› ", "", "", "Queue a follow-up or steer this run…"}

        true ->
          {l, r} = s.draft
          {"› ", l, r, "Message Norn…"}
      end

    if left == "" and right == "" do
      {[{:dim, prefix <> hint}], 0, 0}
    else
      # Wrap the text on both sides of the cursor. Include a blank cell
      # for the cursor when it falls exactly on the right edge.
      before = wrap(Input.clean(left), w)
      {last, previous} = List.pop_at(before, -1)
      col = width(last)
      after_cursor = wrap(last <> Input.clean(right), w)
      edge = col == w
      lines = previous ++ after_cursor
      lines = if edge and length(after_cursor) == 1, do: lines ++ [""], else: lines
      row = length(previous) + if(edge, do: 1, else: 0)
      start = max(0, row - limit + 1)
      visible = lines |> Enum.slice(start, limit) |> Enum.with_index(start)
      rows = for {line, i} <- visible, do: {:title, if(i == 0, do: prefix, else: "  ") <> line}
      {rows, row - start, if(edge, do: 0, else: col)}
    end
  end

  defp rule(w), do: String.duplicate("─", w)

  defp pad(lines, n),
    do: Enum.take(lines, n) ++ List.duplicate({:normal, ""}, max(0, n - length(lines)))
end
