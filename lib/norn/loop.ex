defmodule Norn.Loop do
  @moduledoc false

  def run(config, _history, {:tool, name, args}, emit) do
    with {:ok, text} <- invoke(config, name, args, emit), do: {:ok, text, []}
  end

  def run(config, history, prompt, emit) do
    {config, history} = Norn.Skills.prepare(config, history, prompt, emit)
    text = Norn.Turn.attach(config, prompt, emit)
    text = Norn.Memory.attach(config, text, emit)

    # Attachments are input to this turn only. Keep their paths for context.
    with {:ok, answer, [input | rest]} <- respond(config, history, text, emit) do
      saved = Norn.Turn.reference(prompt, config.files)
      {:ok, answer, [%{input | content: saved} | rest]}
    end
  end

  defp respond(config, history, prompt, emit) do
    specs = config.catalog |> Enum.sort() |> Enum.map(fn {_, {_, spec}} -> spec end)
    input = %{role: :user, content: prompt}
    input = if config.image, do: Map.put(input, :image, config.image), else: input

    messages = history ++ [input]
    {mod, opts} = config.model
    invoke = fn call -> execute(config, call, emit) end

    case Norn.Providers.describe(config.model).kind do
      :agent ->
        messages = fit(messages, config.limits.context, emit)
        emit.(:model_started)

        with {:ok, text, actions} <- mod.run(messages, specs, opts, emit, invoke) do
          complete([input | actions], text)
        end

      :model ->
        step(config, history, [input], specs, emit, invoke, config.max_steps)
    end
  end

  defp fit(messages, limit, emit) do
    case Norn.Context.project(messages, limit) do
      {:ok, context, report} ->
        emit.({:context, report})
        if report.omitted > 0, do: emit.({:compacted, report.omitted})
        context

      {:error, reason} ->
        throw({:halt_run, reason})
    end
  end

  defp step(_, _, _, _, _, _, 0), do: {:error, :step_limit}

  defp step(config, history, current, specs, emit, invoke, remaining) do
    {provider, opts} = config.model

    corrections =
      for item <- emit.(:take_steering),
          do: %{role: :user, content: item.prompt, steering: true}

    current = current ++ corrections
    messages = fit(history ++ current, config.limits.context, emit)
    emit.(:model_started)

    opts =
      if config.stream &&
           provider in [
             Norn.Models.Ollama,
             Norn.Models.OpenAI,
             Norn.Models.OpenRouter,
             Norn.Models.Anthropic,
             Norn.Models.Gemini
           ], do: Keyword.put(opts, :on_delta, fn chunk -> emit.({:delta, chunk}) end), else: opts

    response =
      if function_exported?(provider, :chat_stream, 4) do
        provider.chat_stream(messages, specs, opts, fn chunk -> emit.({:delta, chunk}) end)
      else
        provider.chat(messages, specs, opts)
      end

    case report(response, emit) do
      {:ok, text} when is_binary(text) ->
        complete(current, text)

      {:tools, [_ | _] = calls, replay} when is_list(calls) ->
        ids = for %{id: id} <- calls, do: id

        if length(calls) <= 16 and Enum.all?(calls, &valid_call?/1) and ids == Enum.uniq(ids) do
          request = %{role: :assistant, content: "", calls: calls}
          request = if replay, do: Map.put(request, :replay, replay), else: request
          results = Enum.map(calls, invoke)

          step(
            config,
            history,
            current ++ [request | results],
            specs,
            emit,
            invoke,
            remaining - 1
          )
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
      history = Enum.map(messages, &Map.drop(&1, [:replay, :image]))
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

  defp report({:tools, calls}, emit) do
    emit.({:usage, %{}})
    {:tools, calls, nil}
  end

  defp report({:ok, _} = result, emit) do
    emit.({:usage, %{}})
    result
  end

  defp report(reply, _), do: reply

  defp valid_call?(%{name: name, arguments: args}), do: is_binary(name) and is_map(args)
  defp valid_call?(_), do: false

  defp invoke(config, name, args, emit) do
    result =
      with :ok <- Norn.Tool.validate(config.catalog, name, args),
           plan = Norn.Edits.prepare(config, name, args),
           :allow <- emit.({:authorize, name, args, plan}) do
        emit.({:tool_started, name, args})
        Norn.Edits.execute(plan, config, name, args)
      else
        :deny -> {:error, :denied}
        :superseded -> {:error, :superseded_by_steering}
        error -> error
      end

    emit.({:tool_finished, name, result})
    result
  end

  defp execute(config, %{name: name, arguments: args} = call, emit) do
    msg =
      case invoke(config, name, args, emit) do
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
