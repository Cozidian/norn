defmodule Norn.Models.OpenRouter do
  @moduledoc "OpenRouter Chat Completions. Select a tool-capable model by its full ID."
  @behaviour Norn.Model
  alias Norn.Models.Cloud

  @impl true
  def chat(messages, specs, opts) do
    tools =
      for spec <- specs,
          do: %{
            type: "function",
            function: %{
              name: spec.name,
              description: spec.description,
              parameters: Cloud.schema(spec)
            }
          }

    body = %{
      model: Keyword.fetch!(opts, :model),
      messages: Enum.map(Cloud.tool_images(Cloud.linked(messages)), &encode/1)
    }

    Cloud.post("openrouter", "/chat/completions", Cloud.tools(body, tools), opts, &parse/1)
  end

  defp encode(%{role: :user, image: url, content: text}) do
    %{
      role: :user,
      content: [%{type: "text", text: text}, %{type: "image_url", image_url: %{url: url}}]
    }
  end

  defp encode(%{replay: message}), do: message

  defp encode(%{role: :assistant, calls: calls}) do
    tools =
      for c <- calls,
          do: %{
            type: "function",
            id: c.id,
            function: %{
              name: c.name,
              arguments: JSON.encode!(c.arguments)
            }
          }

    %{role: "assistant", tool_calls: tools, content: nil}
  end

  defp encode(%{role: :tool, call_id: id, content: text}),
    do: %{role: "tool", tool_call_id: id, content: text}

  defp encode(msg), do: %{role: msg.role, content: msg.content}

  defp parse(%{"choices" => [%{"finish_reason" => reason, "message" => msg} | _]} = resp)
       when reason in ["stop", "tool_calls"] do
    calls =
      Enum.map(msg["tool_calls"] || [], fn tool ->
        Cloud.call(tool["id"], tool["function"]["name"], tool["function"]["arguments"])
      end)

    usage = Cloud.tally(resp["usage"], "prompt_tokens", "completion_tokens", "total_tokens")
    replay = Map.take(msg, ["role", "content", "tool_calls", "reasoning_details"])

    {:reply, msg["content"] || "", calls, replay,
     Map.put(usage, :cost_usd, resp["usage"]["cost"])}
  end

  defp parse(_), do: {:error, :incomplete_response}
end
