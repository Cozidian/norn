defmodule Norn.TUI.Conversation do
  @moduledoc false
  alias Norn.{Activity, Client, ProviderCLI}

  def start(s, run, action \\ nil) do
    %{
      s
      | run: run,
        action: action,
        commands: 0,
        activity: Activity.new(),
        started: now(),
        notice: nil
    }
  end

  def restore(s, info) do
    {log, history} = dialogue(info.history)
    older = info.history_window && info.history_window.before
    s = %{s | log: log, history: history, older: older, outputs: [], expanded_output: false}

    case info.active do
      nil ->
        %{s | run: nil, action: nil, activity: Activity.new(), started: nil}

      active ->
        activity = active.activity
        prefix = if active.tool, do: [], else: [{:user, active.prompt}]

        recent =
          for item <- Enum.reverse(activity.recent),
              do:
                {if(item.ok, do: :event, else: :error),
                 item.name <> if(item.ok, do: " · done", else: " · failed")}

        progress = if activity.progress, do: [{:event, activity.progress}], else: []

        %{
          s
          | run: active.id,
            action: active.tool,
            activity: activity,
            log: Enum.reverse(prefix ++ recent ++ progress) ++ log,
            started: now() - (active[:elapsed_ms] || 0)
        }
    end
  end

  defp dialogue(messages) do
    items =
      for %{role: role, content: text} = row <- Enum.reverse(messages),
          role in [:user, :assistant, "user", "assistant"],
          text != "" do
        {if(role in [:user, "user"], do: :user, else: :assistant), text, row[:clipped]}
      end

    log = for {role, text, _} <- items, do: {role, text}
    history = for {:user, text, clipped} <- items, !clipped, do: {text, []}
    {log, history}
  end

  def scroll(s, size, delta) do
    target = max(0, s.scroll + delta)
    offset = Norn.TUI.View.transcript_offset(s, size, target)

    if delta > 0 and offset < target and is_integer(s.older) do
      loaded = earlier(s)
      %{loaded | scroll: Norn.TUI.View.transcript_offset(loaded, size, target)}
    else
      %{s | scroll: offset}
    end
  end

  def earlier(%{older: nil} = s), do: %{s | notice: "At the start of this conversation."}

  def earlier(s) do
    case Client.command(s.endpoint, s.id, "transcript", %{"before" => s.older}) do
      {:ok, page} ->
        {log, history} = dialogue(page.messages)

        %{
          s
          | log: s.log ++ log,
            history: s.history ++ history,
            older: page.before,
            notice: "Loaded #{length(log)} earlier messages · PgUp to read"
        }

      {:error, reason} ->
        %{s | notice: ProviderCLI.error(reason)}
    end
  end

  def observe(s, event), do: %{s | activity: Activity.observe(s.activity, event)}

  @reads ~w(list_files glob search read_lines read_file read_skill_resource read_document)
  @shell ~w(bash run_command run_host_command)
  @edits ~w(create_file replace_text apply_patch copy_skill_asset create_document)

  def started(s, name, args) do
    detail =
      case {name, args} do
        {"glob", %{"pattern" => pattern}} -> "glob  " <> inspect(pattern)
        {"search", %{"text" => query}} -> "search  " <> inspect(query)
        _ -> Norn.Feedback.started(name, args)
      end

    kind = if s.action == nil, do: {:tool, name}, else: :event
    %{s | log: [{kind, detail} | s.log]}
  end

  # Only coalesce a finished call with its own adjacent start. A failure,
  # intervening message, approval or direct user command stays in context.
  def read(%{log: [{{:tool, name}, text} | rest]} = s, name) when name in @reads,
    do: group(%{s | log: rest}, 1, 0, [{:event, text}])

  def read(s, _), do: s

  def changed(s, name, result) do
    label = "✓ " <> Norn.Feedback.clip(result)

    case s.log do
      [{{:tool, ^name}, detail} | rest] when name in @edits ->
        %{s | log: [{{:change, label}, detail} | rest]}

      _ ->
        %{s | log: [{:event, label} | s.log]}
    end
  end

  defp group(s, reads, commands, entries) do
    {item, tail} =
      case s.log do
        [{{:group, r, c}, previous} | rest] ->
          {{{:group, reads + r, commands + c}, entries ++ previous}, rest}

        _ ->
          {{{:group, reads, commands}, entries}, s.log}
      end

    %{s | log: [item | tail]}
  end

  def output(s, {:error, reason}) do
    text = if is_binary(reason), do: reason, else: ProviderCLI.error(reason)
    %{s | log: [{:error, Norn.Feedback.clip(text)} | s.log]}
  end

  def output(s, {:ok, result}) do
    {body, status} =
      case Regex.run(~r/\n(exit status \d+)\n?\z/, result) do
        [suffix, code] -> {String.replace_suffix(result, suffix, ""), code}
        nil -> {result, ""}
      end

    text = String.trim_trailing(body, "\n")
    lines = length(:binary.matches(text, "\n")) + 1

    {entry, s} =
      if lines <= 4 and byte_size(text) <= 320 do
        {{{:result, status}, text}, s}
      else
        # Retain only the last twelve large results in this view.
        ref = make_ref()
        count = if lines == 1, do: "#{byte_size(text)} bytes", else: "#{lines} lines"
        entry = {{:output, ref}, with_status("Output · " <> count, status)}
        {entry, %{s | outputs: [{ref, text} | Enum.take(s.outputs, 11)]}}
      end

    case s.log do
      [{{:tool, name}, command} | rest] when name in @shell and status == "exit status 0" ->
        group(%{s | log: rest}, 0, 1, [entry, {:event, command}])

      _ when status == "" and text == "" ->
        s

      _ ->
        %{s | log: [entry | s.log]}
    end
  end

  def with_status("", status), do: status
  def with_status(text, ""), do: text
  def with_status(text, status), do: text <> " · " <> status

  # Newest first, like the transcript. Only visit details when requested.
  def display({{:group, _, _}, entries}, %{expanded_output: true} = s),
    do: Stream.flat_map(entries, &display(&1, s))

  def display({{:group, 1, 0}, entries}, _), do: entries

  def display({{:group, reads, commands}, _}, _) do
    counts = [count(reads, "lookup"), count(commands, "command")] |> Enum.reject(&is_nil/1)
    [{:summary, "› " <> Enum.join(counts, " · ")}]
  end

  def display({{:change, label}, detail}, s) do
    if s.expanded_output,
      do: [{:event, label}, {:diff, detail}],
      else: [{:event, label}]
  end

  def display({{:tool, name}, text}, s) when name in @edits do
    if s.expanded_output,
      do: [{:diff, text}],
      else: [{:event, hd(String.split(text, "\n", parts: 2))}]
  end

  def display({{:tool, _}, text}, _), do: [{:event, text}]

  def display({{:result, status}, text}, _), do: [{:result, {text, status}}]

  def display({{:output, ref}, summary}, s) do
    case List.keyfind(s.outputs, ref, 0) do
      nil ->
        [{:event, summary <> " · preview expired"}]

      {_, text} when s.expanded_output ->
        [{:result, {text, summary <> " · Ctrl+O collapse"}}]

      _ ->
        [{:event, summary <> " · Ctrl+O expand"}]
    end
  end

  def display(entry, _), do: [entry]

  defp count(0, _), do: nil
  defp count(1, noun), do: "1 " <> noun
  defp count(n, noun), do: "#{n} #{noun}s"

  def status(s) do
    a = s.activity

    phase =
      cond do
        a.current -> a.current
        s.action -> s.action
        a.partial != "" -> "Responding"
        a.steps == 0 -> "Preparing"
        true -> "Thinking"
      end

    step = if a.steps > 0, do: "step #{a.steps}"
    calls = if a.calls > 0, do: "#{a.calls} " <> if(a.calls == 1, do: "tool", else: "tools")
    [phase, duration(s), step, calls] |> Enum.reject(&is_nil/1) |> Enum.join(" · ")
  end

  def duration(%{started: nil}), do: nil

  def duration(s) do
    seconds = max(0, div(now() - s.started, 1000))
    if seconds < 60, do: "#{seconds}s", else: "#{div(seconds, 60)}m #{rem(seconds, 60)}s"
  end

  defp now, do: System.monotonic_time(:millisecond)
end
