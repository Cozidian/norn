defmodule Norn.Loop do
  @moduledoc false

  def run(config, _history, {:tool, name, args}, emit) do
    with {:ok, text} <- summary(invoke(config, name, args, emit)), do: {:ok, text, []}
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

        case mod.run(messages, specs, opts, emit, invoke) do
          {:ok, text, actions} when is_list(actions) ->
            complete([input | Enum.map(actions, &portable_action/1)], text)

          {:error, _} = error ->
            error

          _ ->
            {:error, :invalid_response}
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
    corrections =
      for item <- emit.(:take_steering),
          do: %{role: :user, content: item.prompt, steering: true}

    current = current ++ corrections
    messages = fit(history ++ current, config.limits.context, emit)
    emit.(:model_started)

    response =
      Norn.Providers.chat(config.model, messages, specs, config.stream, fn chunk ->
        emit.({:delta, chunk})
      end)

    case report(response, emit) do
      {:ok, text} when is_binary(text) ->
        complete(current, text)

      {:tools, [_ | _] = calls, replay} when is_list(calls) ->
        if valid_calls?(calls) do
          calls = Enum.map(calls, &Map.take(&1, [:id, :name, :arguments]))
          request = %{role: :assistant, content: "", calls: calls}
          request = if replay, do: Map.put(request, :replay, replay), else: request
          results = Enum.map(calls, invoke)
          # Only the next inference needs the pixels. Preserve the summaries
          # and the user's own attachment for the remainder of this turn.
          current =
            Enum.map(current, fn
              %{role: :tool} = item -> Map.delete(item, :image)
              item -> item
            end)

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
    cond do
      not valid_text?(text) ->
        {:error, :invalid_response}

      String.trim(text) == "" ->
        {:error, :empty_answer}

      true ->
        history = Enum.map(messages, &Map.drop(&1, [:replay, :image]))
        {:ok, text, history ++ [%{role: :assistant, content: text}]}
    end
  end

  defp portable_action(%{role: :assistant, content: "", calls: [_ | _] = calls}) do
    if valid_calls?(calls) do
      %{
        role: :assistant,
        content: "",
        calls: Enum.map(calls, &Map.take(&1, [:id, :name, :arguments]))
      }
    else
      throw({:halt_run, :invalid_tool_calls})
    end
  end

  defp portable_action(%{role: :tool, content: text, name: name} = m) do
    if valid_text?(text) and valid_text?(name) and valid_id?(Map.get(m, :call_id)) do
      msg = Map.take(m, [:role, :name, :content, :call_id])
      if m[:failed] == true, do: Map.put(msg, :failed, true), else: msg
    else
      throw({:halt_run, :invalid_response})
    end
  end

  defp portable_action(%{role: role, content: text} = m) when role in [:user, :assistant] do
    unless valid_text?(text), do: throw({:halt_run, :invalid_response})
    msg = Map.take(m, [:role, :content])
    if role == :user and m[:steering] == true, do: Map.put(msg, :steering, true), else: msg
  end

  defp portable_action(_), do: throw({:halt_run, :invalid_response})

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

  defp report({:error, _} = error, _), do: error
  defp report(_, _), do: {:error, :invalid_response}

  defp valid_text?(text), do: is_binary(text) and String.valid?(text)
  defp valid_id?(nil), do: true
  defp valid_id?(id), do: valid_text?(id) and id != ""

  defp valid_calls?(calls) do
    ids = for %{id: id} <- calls, not is_nil(id), do: id
    length(calls) <= 16 and ids == Enum.uniq(ids) and Enum.all?(calls, &valid_call?/1)
  end

  defp valid_call?(%{name: name, arguments: args} = call),
    do:
      valid_text?(name) and name != "" and valid_id?(Map.get(call, :id)) and
        Norn.Tool.arguments?(args)

  defp valid_call?(_), do: false

  defp invoke(config, name, args, emit) do
    result =
      with :ok <- Norn.Tool.validate(config.catalog, name, args),
           artifact = Norn.Tools.Artifacts.plan(config, name, args),
           :ok <- valid_plan(artifact),
           plan =
             artifact || Norn.Tools.ShellPlan.plan(config, name, args) ||
               Norn.Edits.prepare(config, name, args),
           :allow <- emit.({:authorize, name, args, plan}) do
        emit.({:tool_started, name, args})

        case plan do
          {:preview, _, _} ->
            Norn.Environment.execute(config.environment, :sandbox, plan)

          {:export, _, dst} ->
            digest = emit.({:export_digest, dst})

            with {:exported, text, updated} <-
                   Norn.Environment.execute(config.environment, :export, {plan, digest}) do
              emit.({:exported, dst, updated})
              {:ok, text}
            end

          {:probe, operations} ->
            Norn.Tools.Probe.execute(config, operations)

          {:sandbox, :query, spec} ->
            Norn.Environment.execute(config.environment, :sandbox, {:query, spec})

          {:output_directory, _, _} ->
            Norn.Environment.execute(config.environment, :output_directory, plan)

          {:sandbox, _, argv} ->
            Norn.Environment.execute(config.environment, :sandbox, {:copy, argv})

          _ ->
            Norn.Edits.execute(plan, config, name, args)
        end
        |> tool_result(plan)
      else
        :deny -> {:error, :denied}
        :superseded -> {:error, :superseded_by_steering}
        error -> error
      end

    emit.({:tool_finished, name, summary(result)})
    result
  end

  defp valid_plan({:error, _} = error), do: error
  defp valid_plan(_), do: :ok

  defp summary({:image, text, _}), do: {:ok, text}
  defp summary(result), do: result

  defp tool_result({:image, _, _} = result, {:preview, _, _}), do: result
  defp tool_result(result, _), do: tool_result(result)

  defp tool_result({:ok, text} = result),
    do: if(valid_text?(text), do: result, else: {:error, :invalid_tool_result})

  defp tool_result({:error, reason} = result),
    do:
      if(is_binary(reason) and not String.valid?(reason),
        do: {:error, :invalid_tool_result},
        else: result
      )

  defp tool_result(_), do: {:error, :invalid_tool_result}

  defp execute(config, %{name: name, arguments: args} = call, emit) do
    unless valid_call?(call), do: throw({:halt_run, :invalid_tool_calls})

    msg =
      case invoke(config, name, args, emit) do
        {:image, text, url} ->
          %{role: :tool, name: name, content: text, image: url}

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
