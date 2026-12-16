defmodule Norn.Models.OpenAI do
  @moduledoc "OpenAI Responses API using a platform API key. Responses are stateless."
  @behaviour Norn.Model
  alias Norn.Models.Cloud

  @impl true
  def chat(messages, specs, opts) do
    input = messages |> Cloud.linked() |> Enum.flat_map(&encode/1)

    tools =
      for spec <- specs do
        %{
          type: "function",
          name: spec.name,
          description: spec.description,
          strict: !Map.has_key?(spec, :schema),
          parameters:
            if(Map.has_key?(spec, :schema),
              do: spec.schema,
              else: Map.put(Cloud.schema(spec), :additionalProperties, false)
            )
        }
      end

    body = Cloud.tools(%{model: Keyword.fetch!(opts, :model), store: false, input: input}, tools)
    Cloud.post("openai", "/responses", body, opts, &parse/1)
  end

  defp encode(%{role: :user, image: url, content: text}) do
    [
      %{
        role: :user,
        content: [%{type: "input_text", text: text}, %{type: "input_image", image_url: url}]
      }
    ]
  end

  defp encode(%{replay: items}), do: items

  defp encode(%{role: :assistant, calls: calls}) do
    for call <- calls,
        do: %{
          type: "function_call",
          call_id: call.id,
          name: call.name,
          arguments: JSON.encode!(call.arguments)
        }
  end

  defp encode(%{role: :tool, call_id: id, content: text, image: url}) do
    output = [%{type: "input_text", text: text}, %{type: "input_image", image_url: url}]
    [%{type: "function_call_output", call_id: id, output: output}]
  end

  defp encode(%{role: :tool, call_id: id, content: text}),
    do: [%{type: "function_call_output", call_id: id, output: text}]

  defp encode(msg), do: [%{role: msg.role, content: msg.content}]

  defp parse(%{"status" => "completed", "output" => items} = response) when is_list(items) do
    calls =
      for %{"type" => "function_call"} = item <- items,
          do: Cloud.call(item["call_id"], item["name"], item["arguments"])

    text =
      for %{"type" => "message", "content" => parts} <- items,
          into: "",
          do: Cloud.text(parts, "output_text")

    usage = Cloud.tally(response["usage"], "input_tokens", "output_tokens", "total_tokens")
    {:reply, text, calls, items, usage}
  end

  defp parse(_), do: {:error, :incomplete_response}
end
