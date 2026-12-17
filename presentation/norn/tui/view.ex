defmodule Norn.TUI.View do
  @moduledoc false
  alias Norn.TUI.{Approval, Conversation, Input, Jobs, RichText, Text}
  import Norn.TUI.Text, only: [single: 1, split: 3, clip: 2, width: 1, wrap: 2]

  @styles %{
    brand: "1;36",
    title: "1",
    dim: "90",
    user: "1;35",
    assistant: "36",
    code: "36",
    literal: "35",
    keyword: "1;34",
    event: "0",
    error: "1;31",
    inserted: "32",
    removed: "31",
    warn: "33",
    active: "1;7;36",
    normal: "0"
  }

  def frame(s, {cols, rows}, tick, color?) do
    {top, bottom, w, height, offset, cursor} = layout(s, {cols, rows}, tick)
    body = body(s, w, height)
    lines = Enum.take(top ++ body ++ bottom, -rows)

    rendered = for row <- lines, do: "  " <> render(row, w, color?)

    {rendered, {max(1, rows - length(bottom) + 2 + offset), min(cols, cursor + 5)}}
  end

  defp render({:spans, spans}, w, color?) do
    {fragments, _} =
      Enum.map_reduce(spans, w, fn {style, value}, left ->
        text = clip(single(value), left)
        {paint(style, text, color?), left - width(text)}
      end)

    IO.iodata_to_binary(fragments)
  end

  defp render({style, text}, w, color?), do: paint(style, clip(single(text), w), color?)
  defp paint(:normal, text, _), do: text
  defp paint(style, text, true), do: "\e[#{Map.fetch!(@styles, style)}m" <> text <> "\e[0m"
  defp paint(_, text, false), do: text

  defp layout(s, {cols, rows}, tick) do
    w = max(1, cols - 4)

    {input, offset, cursor} =
      if s.approval && !s.menu,
        do: Approval.controls(s, w, rows),
        else: editor(s, max(1, w - 2), min(5, max(1, rows - 11)))

    {top, bottom} = chrome(s, w, tick)
    bottom = [{:dim, rule(w)} | input] ++ [{:dim, rule(w)} | bottom]
    height = max(0, rows - length(top) - length(bottom))
    {top, bottom, w, height, offset, cursor}
  end

  def review_offset(s, size, key) do
    {_, _, w, height, _, _} = layout(s, size, 0)
    count = length(review_lines(s, w))
    room = max(1, height - 1)
    last = if count <= height, do: 0, else: count - room
    step = if key in [:wheel_up, :wheel_down], do: min(3, room), else: room
    delta = if key in [:page_up, :wheel_up], do: -step, else: step

    min(last, max(0, min(s.scroll, last) + delta))
  end

  # Count wrapped rows rather than messages. Stop once the requested window
  # is full, and clamp at the first visible row so reversing is immediate.
  def transcript_offset(s, size, target) do
    {_, _, w, height, _, _} = layout(s, size, 0)
    room = max(0, height - length(context_rows(s, w, height)))
    count = length(transcript_rows(s, w, room + target))
    max(0, count - room)
  end

  defp chrome(s, w, tick) do
    model =
      if s.selection,
        do: "#{s.selection.provider}  /  #{s.selection.model}",
        else: "choose a model"

    tokens = s.usage && s.usage.totals[:total_tokens]
    stats = if tokens, do: "#{tokens} tokens", else: ""

    stats =
      case s.model_context do
        %{bytes: used, limit: cap} when is_integer(cap) and cap > 0 and used * 5 >= cap * 4 ->
          "#{div(100 * used, cap)}% context  ·  " <> stats

        _ ->
          stats
      end

    brand =
      cond do
        s.endpoint != :local -> "◈ NORN · service"
        s.config[:persistent] == false -> "◈ NORN · History off"
        true -> "◈ NORN"
      end

    active = Enum.count(s.jobs, &Jobs.running?/1)
    identity = if s.name, do: "  ·  " <> s.name, else: ""
    heading = "#{brand}   #{model}#{identity}"

    stats =
      if active == 0 do
        stats
      else
        jobs = "#{active} running · /jobs"
        full = jobs <> "  ·  " <> stats
        if width(heading) + width(full) + 2 <= w, do: full, else: jobs
      end

    review =
      case s.config[:auto] do
        true -> "Auto  ·  "
        false -> "Ask  ·  "
        _ -> ""
      end

    exceptions = Enum.sum(Map.values(s.remembered))
    saved = if exceptions > 0, do: "  ·  #{exceptions} saved · /auto", else: ""

    access = review <> s.access <> if(s.config[:memory], do: "  ·  Memory on", else: "")
    access = if width(access <> saved) <= w, do: access <> saved, else: access

    top = [
      {:brand, split(heading, stats, w)},
      {:normal, workspace(access, s.root, w)},
      {:dim, rule(w)}
    ]

    hint =
      cond do
        s.approval && !s.menu ->
          Approval.hint(s, w)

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

        s.endpoint != :local and is_nil(s.id) and match?(%{kind: :providers}, s.menu) ->
          "Ctrl-S sessions   / commands   ↑↓ select   Enter choose   ^D quit"

        s.endpoint != :local and is_nil(s.id) and not is_nil(s.menu) ->
          "Ctrl-S live sessions   ↑↓ select   Enter choose   Esc back   ^D quit"

        s.menu && match?({:models, _, _}, s.menu.kind) ->
          "↑↓ select   Enter choose   ← providers   Esc back   ^D quit"

        s.menu ->
          "↑↓ select   Enter choose   Esc back   ^D quit"

        s.entry ->
          "Enter run command   Esc return to draft"

        s.run && w < 34 ->
          "↵ queue  Tab steer  Esc stop"

        s.run ->
          "Enter queue  Tab steer  Esc cancel"

        s.queue.paused ->
          "/queue to review or resume    Enter adds a follow-up"

        s.scroll > 0 ->
          "PgUp/PgDn scroll   ·   Esc latest"

        w < 50 ->
          "/ menu  $ skill  @ file"

        true ->
          "/ commands   $ skill   @ file   ^S sessions"
      end

    hint =
      cond do
        s.menu || s.approval || s.entry -> hint
        s.expanded_output -> detail_hint(hint, "compact", w)
        Enum.any?(Enum.take(s.log, 32), &folded?/1) -> detail_hint(hint, "details", w)
        true -> hint
      end

    status =
      cond do
        s.approval && !s.menu && s.notice ->
          {:error, s.notice}

        s.approval && !s.menu && Approval.decision(s) == :grant ->
          {:warn, "Folder scope · this session only"}

        s.approval && !s.menu && Approval.decision(s) == :always ->
          {:warn,
           if(w >= 33, do: "Exact request · this session only", else: "Exact call · session only")}

        s.approval && !s.menu ->
          name = elem(s.approval, 0)
          label = "Approval required  ·  " <> name
          {:warn, if(width(label) <= w, do: label, else: "Review · " <> name)}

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

    lines =
      case status do
        {_, {:viewer_link, url}} ->
          [
            {:warn, "Private Yggdrasil link · Esc to hide"}
            | Enum.map(wrap(url, w), &{:event, &1})
          ]

        _ ->
          [status]
      end

    {top, Enum.reject([attention, queue] ++ lines ++ [{:normal, hint}], &is_nil/1)}
  end

  defp folded?({{:group, 1, 0}, _}), do: false
  defp folded?({{:group, _, _}, _}), do: true
  defp folded?({{:change, _}, _}), do: true
  defp folded?(_), do: false

  defp detail_hint(hint, label, w) do
    if width(hint) + 9 + byte_size(label) <= w,
      do: split(hint, "Ctrl+O " <> label, w),
      else: split(hint, "^O", w)
  end

  defp workspace(access, root, w) do
    path =
      if root,
        do: String.replace_prefix(root, System.user_home!() <> "/", "~/"),
        else: "@ to open here"

    short = if root, do: "…/" <> Path.basename(root), else: "@ open"
    Enum.find([access <> "  ·  " <> path, access <> "  ·  " <> short], access, &(width(&1) <= w))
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

        m.kind == :approvals ->
          [{:normal, "Choosing a mode clears remembered approvals. Tools stay the same."}]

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

        m.kind == :saved && s.endpoint != :local ->
          [{:dim, "Live chats keep access · earlier chats reopen without workspace grants"}]

        m.kind == :sessions ->
          [{:dim, "Search by workspace, title or ID · /resume for earlier chats"}]

        m.kind == :saved ->
          [{:dim, "Reopen with no workspace grants · choose /permissions after opening"}]

        true ->
          []
      end

    note =
      with %{roots: roots} <- m,
           {id, _} <- Enum.at(m.rows, m.at),
           path when is_binary(path) <- roots[id] do
        location = path |> Input.clean() |> wrap(w) |> Enum.take(-2)
        note ++ Enum.map(location, &{:brand, &1})
      else
        _ -> note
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

        m.kind == :sessions ->
          [{:dim, "No live conversations found. Esc to go back."}]

        m.kind == :saved ->
          [{:dim, "No saved conversations here. Choose a live session with Ctrl-S."}]

        true ->
          [{:dim, "No files found in this workspace."}]
      end

    pad(head ++ items, height)
  end

  # Pin the current request to the choices, even in a tall terminal. A long
  # request starts at its first line and scrolls independently of the draft.
  defp body(%{approval: {_, _, _}} = s, w, height) do
    request = review_lines(s, w)
    count = length(request)

    cond do
      count < height ->
        transcript(%{s | scroll: 0}, w, height - count - 1) ++ [{:normal, ""} | request]

      count == height ->
        request

      true ->
        room = max(1, height - 1)
        offset = min(s.scroll, max(0, count - room))
        range = "#{offset + 1}–#{offset + room} of #{count}"
        note = {:dim, "#{range}  ·  PgUp/Dn to review"}
        Enum.take(Enum.slice(request, offset, room) ++ [note], height)
    end
  end

  defp body(s, w, height) do
    context = context_rows(s, w, height)
    room = max(0, height - length(context))

    rows =
      if s.log == [] and s.activity.partial == "" and is_nil(s.approval),
        do: welcome(w, room),
        else: transcript(s, w, room)

    Enum.take(rows ++ context, height)
  end

  defp context_rows(s, w, height) do
    pinned = Enum.map(s.skills.pinned, &("$" <> &1 <> " · pinned"))

    selected =
      Enum.map(s.context, fn {k, name} -> if(k == :files, do: "@", else: "$") <> name end)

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
          {:brand, "  ╱╲ ╱╲      N O R N"},
          {:brand, "  ╲ ╳ ╱"},
          {:dim, "  ╱╱ ╲╲      Ask a question or bring in context."},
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

  defp review_lines(%{approval: {name, _, question}} = s, w) do
    [title | rest] = String.split(s.preview || question, "\n", parts: 2)
    heading = for line <- Text.prose(title, w), do: {:warn, line}

    lines =
      for text <- rest,
          line <- String.split(text, "\n"),
          part <- wrap(line, w) do
        cond do
          name in ["apply_patch", "replace_text", "create_file"] -> {change_style(line), part}
          name in ["bash", "start_job", "run_command", "start_container_job"] -> {:normal, part}
          true -> RichText.field(part)
        end
      end

    heading ++ lines
  end

  defp change_style("+ " <> _), do: :inserted
  defp change_style("- " <> _), do: :removed
  defp change_style("@@" <> _), do: :brand
  defp change_style("[preview" <> _), do: :warn
  defp change_style(_), do: :normal

  defp transcript(s, w, room) do
    s
    |> transcript_rows(w, room + s.scroll)
    |> Enum.take(-room)
    |> Enum.reverse()
    |> pad(room)
  end

  defp transcript_rows(s, w, limit) do
    entries =
      cond do
        s.activity.partial == "" ->
          s.log

        s.activity.clipped ->
          [{:assistant, "[earlier streaming text clipped]\n" <> s.activity.partial} | s.log]

        true ->
          [{:assistant, s.activity.partial} | s.log]
      end

    entries
    |> Stream.flat_map(&Conversation.display(&1, s))
    |> Stream.flat_map(fn entry ->
      entry |> entry_rows(w, limit, s.expanded_output) |> Enum.reverse()
    end)
    |> Enum.take(limit)
  end

  defp entry_rows({:assistant, text}, w, room, expanded) do
    [{:normal, ""}, {:assistant, "Norn"} | RichText.message(text, w, expanded, room)]
  end

  defp entry_rows({:result, {text, status}}, w, room, expanded) do
    case RichText.output(Input.clean(text), w, expanded, room) do
      nil ->
        entry_rows({:event, Conversation.with_status(text, status)}, w, room, expanded)

      rows ->
        rows ++ if(status == "", do: [], else: [{:dim, status}])
    end
  end

  defp entry_rows({:summary, text}, w, _, _), do: [{:assistant, clip(text, w)}]

  defp entry_rows({:diff, text}, w, _, _) do
    for line <- String.split(Input.clean(text), "\n"),
        part <- wrap(line, w),
        do: {change_style(line), part}
  end

  defp entry_rows({role, text}, w, room, _) do
    {header, style, prefix} =
      case role do
        :user ->
          {[{:normal, ""}, {:user, "You"}], :normal, ""}

        :event ->
          if String.starts_with?(text, "✓ "), do: {[], :inserted, ""}, else: {[], :event, "· "}

        :warn ->
          {[{:normal, ""}, {:warn, "Review action"}], :warn, ""}

        :error ->
          {[{:normal, ""}, {:error, "Failed"}], :error, ""}
      end

    visible = Text.tail(text, room)
    visible = if byte_size(visible) == byte_size(text), do: prefix <> visible, else: visible
    header ++ Enum.map(wrap(Input.clean(visible), w), &{style, &1})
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
