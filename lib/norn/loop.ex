defmodule Norn.Loop do
  @moduledoc false

  def run(config, history, prompt, emit) do
    specs = config.catalog |> Enum.sort() |> Enum.map(fn {_, {_, spec}} -> spec end)
    messages = history ++ [%{role: :user, content: prompt}]
    {mod, opts} = config.model
    invoke = fn call -> execute(config, call, emit) end

    case Norn.Providers.describe(config.model).kind do
      :agent ->
        emit.(:model_started)

        with {:ok, text, actions} <- mod.run(messages, specs, opts, emit, invoke) do
          complete(messages ++ actions, text)
        end

      :model ->
        step(config.model, messages, specs, emit, invoke, config.max_steps)
    end
  end

  defp step(_, _, _, _, _, 0), do: {:error, :step_limit}

  defp step({provider, opts} = model, messages, specs, emit, invoke, remaining) do
    emit.(:model_started)

    case report(provider.chat(messages, specs, opts), emit) do
      {:ok, text} when is_binary(text) ->
        complete(messages, text)

      {:tools, [_ | _] = calls, replay} when is_list(calls) ->
        ids = for %{id: id} <- calls, do: id

        if length(calls) <= 16 and Enum.all?(calls, &valid_call?/1) and ids == Enum.uniq(ids) do
          request = %{role: :assistant, content: "", calls: calls}
          request = if replay, do: Map.put(request, :replay, replay), else: request
          results = Enum.map(calls, invoke)
          step(model, messages ++ [request | results], specs, emit, invoke, remaining - 1)
        else
          {:error, :invalid_tool_calls}
        end

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_response}
    end
  end

  # Provider-specific signatures and response blocks are needed inside a
  # turn. Keep the durable transcript portable between providers.
  defp complete(messages, text) do
    if String.trim(text) == "" do
      {:error, :empty_answer}
    else
      history = Enum.map(messages, &Map.delete(&1, :replay))
      {:ok, text, history ++ [%{role: :assistant, content: text}]}
    end
  end

  defp report({:ok, text, usage}, emit) do
    emit.({:usage, usage})
    {:ok, text}
  end

  defp report({:tools, calls, usage, replay}, emit) do
    emit.({:usage, usage})
    {:tools, calls, replay}
  end

  defp report({:tools, calls}, _), do: {:tools, calls, nil}
  defp report(reply, _), do: reply

  defp valid_call?(%{name: name, arguments: args}), do: is_binary(name) and is_map(args)
  defp valid_call?(_), do: false

  defp execute(config, %{name: name, arguments: args} = call, emit) do
    emit.({:tool_started, name, args})
    result = Norn.Tool.invoke(config.catalog, config.environment, name, args)
    emit.({:tool_finished, name, result})

    msg =
      case result do
        {:ok, text} when is_binary(text) ->
          %{role: :tool, name: name, content: text}

        {:error, reason} ->
          %{
            role: :tool,
            name: name,
            failed: true,
            content: "Error: " <> inspect(reason, limit: 20)
          }
      end

    if call[:id], do: Map.put(msg, :call_id, call.id), else: msg
  end
end
