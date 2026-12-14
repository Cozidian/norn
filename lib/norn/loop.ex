defmodule Norn.Loop do
  @moduledoc false

  def run(config, history, prompt, emit) do
    specs = config.catalog |> Enum.sort() |> Enum.map(fn {_, {_, spec}} -> spec end)
    messages = history ++ [%{role: :user, content: prompt}]
    step(config, messages, specs, emit, config.max_steps)
  end

  defp step(_, _, _, _, 0), do: {:error, :step_limit}

  defp step(config, messages, specs, emit, remaining) do
    {provider, opts} = config.model
    emit.(:model_started)

    case provider.chat(messages, specs, opts) do
      {:ok, text} when is_binary(text) ->
        if String.trim(text) == "" do
          {:error, :empty_answer}
        else
          {:ok, text, messages ++ [%{role: :assistant, content: text}]}
        end

      {:tools, [_ | _] = calls} when is_list(calls) ->
        if length(calls) <= 16 and Enum.all?(calls, &valid_call?/1) do
          request = %{role: :assistant, content: "", calls: calls}
          results = Enum.map(calls, &execute(config, &1, emit))
          step(config, messages ++ [request | results], specs, emit, remaining - 1)
        else
          {:error, :invalid_tool_calls}
        end

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_response}
    end
  end

  defp valid_call?(%{name: name, arguments: args}), do: is_binary(name) and is_map(args)
  defp valid_call?(_), do: false

  defp execute(config, %{name: name, arguments: args}, emit) do
    emit.({:tool_started, name, args})
    result = Norn.Tool.invoke(config.catalog, config.environment, name, args)
    emit.({:tool_finished, name, result})

    content =
      case result do
        {:ok, text} when is_binary(text) -> text
        {:error, reason} -> "Error: " <> inspect(reason, limit: 20)
      end

    %{role: :tool, name: name, content: content}
  end
end
