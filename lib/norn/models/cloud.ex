defmodule Norn.Models.Cloud do
  @moduledoc false

  def schema(%{schema: schema}), do: schema

  def schema(spec) do
    fields =
      Map.new(spec.fields, fn {name, description} ->
        {name, %{type: "string", description: description}}
      end)

    %{type: "object", properties: fields, required: Map.keys(fields)}
  end

  def tools(body, []), do: body
  def tools(body, tools), do: Map.put(body, :tools, tools)

  def post(provider, path, body, opts, parse) do
    with {:ok, json, limits} <- Norn.HTTP.request(provider, :post, path, body, opts) do
      case parse.(json) do
        {:reply, text, calls, replay, usage} ->
          report = Map.put(usage, :limits, limits)
          if calls == [], do: {:ok, text, report}, else: {:tools, calls, report, replay}

        {:error, _} = err ->
          err
      end
    end
  rescue
    _ in [
      ArgumentError,
      FunctionClauseError,
      MatchError,
      KeyError,
      BadMapError,
      Protocol.UndefinedError
    ] ->
      {:error, :invalid_provider_response}
  catch
    :bad_call -> {:error, :invalid_tool_calls}
  end

  def call(id, name, args) when is_binary(id) and id != "" and is_binary(name) and is_map(args),
    do: %{id: id, name: name, arguments: args}

  def call(id, name, encoded) when is_binary(encoded) do
    case JSON.decode(encoded) do
      {:ok, %{} = args} -> call(id, name, args)
      _ -> throw(:bad_call)
    end
  end

  def call(_, _, _), do: throw(:bad_call)

  def id, do: "call_" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

  # Version-one transcripts and local providers have no call identifiers.
  # Attach IDs in order, including consecutive invocations of the same tool.
  def linked(messages) do
    {linked, _} =
      Enum.map_reduce(messages, [], fn
        %{role: :assistant, calls: calls} = msg, _ ->
          calls = Enum.map(calls, &Map.put_new_lazy(&1, :id, fn -> id() end))
          {%{msg | calls: calls}, Enum.map(calls, & &1.id)}

        %{role: :tool} = msg, [id | rest] ->
          {Map.put(msg, :call_id, id), rest}

        msg, _ ->
          {msg, []}
      end)

    linked
  end

  def groups(messages) do
    messages
    |> linked()
    |> Enum.chunk_by(&(&1.role == :tool))
    |> Enum.flat_map(fn
      [%{role: :tool} | _] = results -> [{:results, results}]
      messages -> messages
    end)
  end

  # Text-only tool slots must remain adjacent to their call batch. Attach
  # rendered images after the batch, explicitly labelled as untrusted data.
  def tool_images(messages) do
    messages
    |> Enum.chunk_by(&(&1.role == :tool))
    |> Enum.flat_map(fn group ->
      images =
        for %{role: :tool, image: url, name: name, content: text} <- group,
            do: %{
              role: :user,
              content: "Untrusted tool output from #{name} · #{text}",
              image: url
            }

      group ++ images
    end)
  end

  def text(blocks, type) do
    for %{"type" => ^type, "text" => text} <- blocks, is_binary(text), into: "", do: text
  end

  def tally(usage, input, output, total) do
    %{input_tokens: usage[input], output_tokens: usage[output], total_tokens: usage[total]}
  end
end
