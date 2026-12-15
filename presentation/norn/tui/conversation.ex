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

  def page_up(%{menu: nil, older: before} = s)
      when is_integer(before) and s.scroll + 6 >= length(s.log) do
    earlier(%{s | scroll: s.scroll + 6})
  end

  def page_up(s), do: %{s | scroll: s.scroll + 6}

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

    cond do
      text == "" and status == "" ->
        s

      lines <= 4 and byte_size(text) <= 320 ->
        %{s | log: [{:event, with_status(text, status)} | s.log]}

      true ->
        # Retain only the last twelve large results in this view.
        ref = make_ref()
        count = if lines == 1, do: "#{byte_size(text)} bytes", else: "#{lines} lines"

        entry = {{:output, ref}, with_status("Output · " <> count, status)}
        %{s | outputs: [{ref, text} | Enum.take(s.outputs, 11)], log: [entry | s.log]}
    end
  end

  defp with_status("", status), do: status
  defp with_status(text, ""), do: text
  defp with_status(text, status), do: text <> " · " <> status

  def display({{:output, ref}, summary}, s) do
    case List.keyfind(s.outputs, ref, 0) do
      nil ->
        {:event, summary}

      {_, text} when s.expanded_output ->
        {:event, text <> "\n" <> summary <> " · Ctrl+O collapse"}

      _ ->
        {:event, summary <> " · Ctrl+O expand"}
    end
  end

  def display(entry, _), do: entry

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
