defmodule Norn.Models.Anthropic do
  @moduledoc "Claude Messages API with a developer API key."
  @behaviour Norn.Model
  alias Norn.Models.Cloud

  @impl true
  def chat(messages, specs, opts) do
    {system, conversation} = Enum.split_with(messages, &(&1.role == :system))

    tools =
      for spec <- specs,
          do: %{name: spec.name, description: spec.description, input_schema: Cloud.schema(spec)}

    body = %{
      model: Keyword.fetch!(opts, :model),
      max_tokens: Keyword.get(opts, :max_tokens, 8192),
      messages: Enum.map(Cloud.groups(conversation), &encode/1)
    }

    body =
      if system == [],
        do: body,
        else: Map.put(body, :system, Enum.map_join(system, "\n", & &1.content))

    Cloud.post("anthropic", "/messages", Cloud.tools(body, tools), opts, &parse/1)
  end

  defp encode(%{role: :user, image: url, content: text}) do
    {mime, bytes} = Norn.Image.split(url)

    %{
      role: :user,
      content: [
        %{type: "image", source: %{type: "base64", media_type: mime, data: bytes}},
        %{type: "text", text: text}
      ]
    }
  end

  defp encode({:results, messages}) do
    results =
      for m <- messages,
          do: %{
            type: "tool_result",
            tool_use_id: m.call_id,
            content: if(m[:image], do: encode(%{m | role: :user}).content, else: m.content),
            is_error: Map.get(m, :failed, false)
          }

    %{role: "user", content: results}
  end

  defp encode(%{replay: blocks}), do: %{role: "assistant", content: blocks}

  defp encode(%{role: :assistant, calls: calls}) do
    blocks = for c <- calls, do: %{type: "tool_use", id: c.id, name: c.name, input: c.arguments}
    %{role: "assistant", content: blocks}
  end

  defp encode(msg), do: %{role: msg.role, content: msg.content}

  defp parse(%{"stop_reason" => reason, "content" => blocks} = resp)
       when reason in ["tool_use", "end_turn", "stop_sequence"] and is_list(blocks) do
    calls =
      for %{"type" => "tool_use"} = block <- blocks,
          do: Cloud.call(block["id"], block["name"], block["input"])

    u = resp["usage"] || %{}

    input =
      if is_integer(u["input_tokens"]),
        do:
          u["input_tokens"] + (u["cache_read_input_tokens"] || 0) +
            (u["cache_creation_input_tokens"] || 0)

    output = u["output_tokens"]
    total = if is_integer(input) and is_integer(output), do: input + output

    {:reply, Cloud.text(blocks, "text"), calls, blocks,
     %{input_tokens: input, output_tokens: output, total_tokens: total}}
  end

  defp parse(_), do: {:error, :incomplete_response}
end
