defmodule Norn.Streaming do
  @moduledoc false
  # Provisional text goes straight to observers. Reconstruct one complete
  # response for the existing provider validators before dispatching any tools.
  @max 16 * 1024 * 1024
  def request(provider, req, options, emit) do
    with {:ok, id} <-
           :httpc.request(:post, req, options, sync: false, stream: :self, body_format: :binary) do
      try do
        collect(
          id,
          provider,
          emit,
          [],
          new(),
          System.monotonic_time(:millisecond) + options[:timeout]
        )
      after
        :httpc.cancel_request(id)
      end
    end
  end

  defp collect(id, provider, emit, headers, state, until) do
    left = max(0, until - System.monotonic_time(:millisecond))

    receive do
      {:http, {^id, :stream_start, headers}} ->
        collect(id, provider, emit, headers, state, until)

      {:http, {^id, :stream, bytes}} ->
        with {:ok, next} <- push(state, provider, bytes, emit),
             do: collect(id, provider, emit, headers, next, until)

      {:http, {^id, :stream_end, trailers}} ->
        with {:ok, response} <- finish(state, provider, emit),
             do: {:ok, {{~c"HTTP/1.1", 200, ~c"OK"}, headers ++ trailers, JSON.encode!(response)}}

      {:http, {^id, result}} ->
        case result do
          {:error, _} = err -> err
          {{_, _, _}, _, _} -> {:ok, result}
          _ -> {:error, :invalid_stream}
        end
    after
      left -> {:error, :timeout}
    end
  end

  def new, do: %{rest: "", events: [], size: 0}

  def push(state, provider, bytes, emit) when byte_size(bytes) + state.size <= @max do
    [rest | lines] = :binary.split(state.rest <> bytes, "\n", [:global]) |> Enum.reverse()

    events =
      Enum.reduce(Enum.reverse(lines), state.events, fn line, acc ->
        case line(provider, line) do
          nil ->
            acc

          :done ->
            [:done | acc]

          %{"error" => _} ->
            throw(:invalid_stream)

          %{} = item ->
            for text <- deltas(provider, item), is_binary(text) and text != "", do: emit.(text)
            [item | acc]
        end
      end)

    {:ok, %{rest: rest, events: events, size: state.size + byte_size(bytes)}}
  rescue
    _ -> {:error, :invalid_stream}
  catch
    :invalid_stream -> {:error, :invalid_stream}
  end

  def push(_, _, _, _), do: {:error, :stream_too_large}

  def finish(state, provider, emit) do
    with {:ok, state} <- push(state, provider, "\n", emit) do
      assemble(provider, Enum.reverse(state.events))
    end
  rescue
    _ -> {:error, :invalid_stream}
  end

  defp line("ollama", line) when line != "", do: JSON.decode!(line)

  defp line(_, "data:" <> json) do
    case String.trim(json) do
      "[DONE]" -> :done
      "" -> nil
      data -> JSON.decode!(data)
    end
  end

  defp line(_, _), do: nil

  defp deltas("openai", %{"type" => "response.output_text.delta", "delta" => s}), do: [s]
  defp deltas("anthropic", %{"type" => "content_block_delta", "delta" => %{"text" => s}}), do: [s]

  defp deltas("google", %{"candidates" => [c | _]}),
    do: for(%{"text" => s} = p <- c["content"]["parts"] || [], p["thought"] != true, do: s)

  defp deltas("openrouter", %{"choices" => [c | _]}), do: [c["delta"]["content"]]
  defp deltas("ollama", e), do: [e["message"]["content"]]
  defp deltas(_, _), do: []

  defp assemble("openai", events) do
    case List.last(events) do
      %{"type" => "response.completed", "response" => complete} -> {:ok, complete}
      _ -> {:error, :incomplete_response}
    end
  end

  defp assemble("ollama", events) do
    %{"done" => true} = last = List.last(events)
    texts = for %{"message" => %{"content" => t}} <- events, into: "", do: t
    calls = Enum.flat_map(events, &(&1["message"]["tool_calls"] || []))
    {:ok, Map.put(last, "message", %{"content" => texts, "tool_calls" => calls})}
  end

  defp assemble("google", events) do
    candidates = for %{"candidates" => [c | _]} <- events, do: c
    parts = Enum.flat_map(candidates, &(&1["content"]["parts"] || []))
    candidate = Map.put(List.last(candidates), "content", %{"role" => "model", "parts" => parts})
    {:ok, %{"candidates" => [candidate], "usageMetadata" => List.last(events)["usageMetadata"]}}
  end

  defp assemble("openrouter", events) do
    :done = List.last(events)
    choices = for %{"choices" => [c | _]} <- events, do: c
    usage = for %{"usage" => %{} = u} <- events, do: u
    deltas = Enum.map(choices, &(&1["delta"] || %{}))
    text = for %{"content" => s} <- deltas, is_binary(s), into: "", do: s

    calls =
      deltas
      |> Enum.flat_map(&(&1["tool_calls"] || []))
      |> Enum.group_by(&Map.fetch!(&1, "index"))
      |> Enum.sort()

    tools =
      for {_, chunks} <- calls do
        id = Enum.find_value(chunks, & &1["id"])
        name = Enum.map_join(chunks, &(&1["function"]["name"] || ""))
        args = Enum.map_join(chunks, &(&1["function"]["arguments"] || ""))
        %{"type" => "function", "id" => id, "function" => %{"name" => name, "arguments" => args}}
      end

    message = %{"role" => "assistant", "content" => text, "tool_calls" => tools}

    {:ok,
     %{
       "choices" => [
         %{"finish_reason" => List.last(choices)["finish_reason"], "message" => message}
       ],
       "usage" => List.last(usage)
     }}
  end

  defp assemble("anthropic", events) do
    %{"type" => "message_stop"} = List.last(events)
    %{"message" => message} = Enum.find(events, &(&1["type"] == "message_start"))
    delta = Enum.find(events, &(&1["type"] == "message_delta"))

    content =
      events
      |> Enum.filter(&Map.has_key?(&1, "index"))
      |> Enum.group_by(& &1["index"])
      |> Enum.sort()
      |> Enum.map(fn {_, parts} ->
        [%{"content_block" => block} | updates] = parts
        %{"type" => "content_block_stop"} = List.last(updates)
        chunks = for %{"delta" => d} <- updates, do: d

        Enum.reduce(["text", "partial_json", "thinking", "signature"], block, fn field, acc ->
          suffix = Enum.map_join(chunks, &(&1[field] || ""))

          cond do
            suffix == "" -> acc
            field == "partial_json" -> Map.put(acc, "input", JSON.decode!(suffix))
            true -> Map.update(acc, field, suffix, &(&1 <> suffix))
          end
        end)
      end)

    {:ok,
     %{
       "content" => content,
       "usage" => Map.merge(message["usage"] || %{}, delta["usage"] || %{}),
       "stop_reason" => delta["delta"]["stop_reason"]
     }}
  end
end
