defmodule Norn.Protocol do
  @moduledoc """
  Wire representation of session events and errors. Keep original delta,
  request and tool fields for existing clients. The final response carries
  the result of the run. Never create atoms from incoming JSON.
  """

  def error(s) when is_binary(s), do: if(String.valid?(s), do: s, else: "invalid_response")
  def error(reason) when is_atom(reason), do: Atom.to_string(reason)
  def error({:run_crashed, _}), do: "run_crashed"
  def error({:attachment, path, reason}), do: "attachment #{inspect(path)} #{error(reason)}"
  def error({:conflict, path}), do: "conflict #{inspect(path)}"
  def error({:missing_key, name}) when is_binary(name), do: "missing_key " <> name

  def error({:connection_failed, provider}) when is_binary(provider),
    do: "connection_failed " <> provider

  def error({:http, provider, status, _}) when is_binary(provider) and is_integer(status),
    do: "http #{status} #{provider}"

  def error({reason, field})
      when reason in [:budget_exhausted, :unreported_usage] and field in [:tokens, :cost],
      do: "#{reason} #{field}"

  def error(reason) when is_tuple(reason) and tuple_size(reason) > 0, do: error(elem(reason, 0))
  def error(_), do: "failed"

  def event({:started, text}), do: %{type: "started", prompt: text}
  def event(:sessions_changed), do: %{type: "sessions_changed"}
  def event(:settings_changed), do: %{type: "settings_changed"}
  def event({:renamed, name}), do: %{type: "renamed", name: name}
  def event({:edited, edit}), do: %{type: "edited", edit: edit}
  def event({:undone, edit}), do: %{type: "undone", edit: edit}
  def event({:action_started, name}), do: %{type: "action_started", name: name}
  def event({:job, job}), do: %{type: "job", job: job}
  def event({:queue, queue}), do: %{type: "queue", queue: queue}
  def event({:finished, {:ok, text}}), do: %{type: "finished", ok: true, text: text}

  def event({:finished, {:error, reason}}),
    do: %{type: "finished", ok: false, error: error(reason)}

  def event({:delta, text}), do: %{type: "delta", delta: text}

  def event({:approval, key, name, args}),
    do: %{type: "approval", request: key, name: name, arguments: args}

  def event({:review_started, name, mode}), do: %{type: "review_started", name: name, mode: mode}

  def event({:approval_resolved, key, choice}),
    do: %{type: "approval_resolved", id: key, choice: choice}

  def event({:memory_loaded, count}), do: %{type: "memory_loaded", count: count}

  def event({:tool_started, name, args}),
    do: %{type: "tool_started", tool: name, name: name, arguments: args}

  def event({:tool_finished, name, {:error, reason}}),
    do: %{type: "tool_finished", name: name, ok: false, output: error(reason)}

  def event({:usage, report}), do: %{type: "usage", report: report}
  def event({:context, report}), do: %{type: "context", report: report}

  def event(event) do
    case Norn.Journal.metric(event) do
      {type, fields} -> Map.put(fields, :type, type)
      nil -> %{type: "unknown"}
    end
  end
end
