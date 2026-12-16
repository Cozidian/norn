defmodule Norn.Models.Ollama do
  @moduledoc """
  Chat with a local Ollama daemon over its native tool-calling API.
  Options include :model (required), :port (11434) and :timeout (120 seconds in ms).
  """
  @behaviour Norn.Model

  @impl true
  def chat(messages, tools, opts) do
    model = Keyword.fetch!(opts, :model)
    port = Keyword.get(opts, :port, 11_434)
    timeout = Keyword.get(opts, :timeout, 120_000)

    payload = %{
      model: model,
      stream: is_function(opts[:on_delta]),
      messages: Enum.map(Norn.Models.Cloud.tool_images(messages), &message/1),
      tools: Enum.map(tools, &tool/1)
    }

    request =
      {~c"http://127.0.0.1:#{port}/api/chat", [], ~c"application/json", JSON.encode!(payload)}

    options = [timeout: timeout, connect_timeout: 3_000, autoredirect: false]

    result =
      if opts[:on_delta],
        do: Norn.Streaming.request("ollama", request, options, opts[:on_delta]),
        else: :httpc.request(:post, request, options, body_format: :binary)

    case result do
      {:ok, {{_, 200, _}, _, body}} ->
        parse(JSON.decode(body))

      {:ok, {{_, code, _}, _, body}} ->
        case JSON.decode(body) do
          {:ok, %{"error" => error}} -> {:error, {:ollama, code, error}}
          _ -> {:error, {:ollama, code}}
        end

      {:error, reason} ->
        {:error, {:connection, reason}}
    end
  end

  defp parse({:ok, %{"message" => %{"tool_calls" => [_ | _] = calls}} = data}) do
    parsed =
      for %{"function" => %{"name" => name, "arguments" => args}} <- calls,
          do: %{name: name, arguments: args}

    if length(parsed) == length(calls),
      do: {:tools, parsed, usage(data), nil},
      else: {:error, :invalid_tool_calls}
  end

  defp parse({:ok, %{"message" => %{"content" => content}} = data}) when is_binary(content),
    do: {:ok, content, usage(data)}

  defp parse(_), do: {:error, :invalid_response}

  defp usage(data) do
    input = data["prompt_eval_count"]
    output = data["eval_count"]
    total = if is_integer(input) and is_integer(output), do: input + output
    %{input_tokens: input, output_tokens: output, total_tokens: total}
  end

  defp message(%{role: :user, image: url, content: text}) do
    {_, bytes} = Norn.Image.split(url)
    %{role: "user", content: text, images: [bytes]}
  end

  defp message(%{role: :assistant, calls: calls}) do
    tool_calls =
      Enum.with_index(calls, fn call, idx ->
        %{function: %{name: call.name, arguments: call.arguments, index: idx}}
      end)

    %{role: "assistant", content: "", tool_calls: tool_calls}
  end

  defp message(%{role: :tool, name: name, content: text}),
    do: %{role: "tool", tool_name: name, content: text}

  defp message(%{role: role, content: text}), do: %{role: Atom.to_string(role), content: text}

  defp tool(spec) do
    %{
      type: "function",
      function: %{
        name: spec.name,
        description: spec.description,
        parameters: Norn.Models.Cloud.schema(spec)
      }
    }
  end
end
