defmodule Norn.Models.Gemini do
  @moduledoc "Google Gemini Developer API using generateContent."
  @behaviour Norn.Model
  alias Norn.Models.Cloud

  @impl true
  def chat(messages, specs, opts) do
    model = Keyword.fetch!(opts, :model) |> String.replace_prefix("models/", "")
    {system, conversation} = Enum.split_with(messages, &(&1.role == :system))

    declarations =
      for spec <- specs,
          do: %{name: spec.name, description: spec.description, parameters: Cloud.schema(spec)}

    body = %{contents: Enum.map(Cloud.groups(conversation), &encode/1)}

    body =
      if specs == [],
        do: body,
        else: Map.put(body, :tools, [%{functionDeclarations: declarations}])

    body =
      if system == [],
        do: body,
        else: Map.put(body, :systemInstruction, %{parts: Enum.map(system, &%{text: &1.content})})

    if Regex.match?(~r/\A[a-zA-Z0-9._-]+\z/, model) do
      Cloud.post("google", "/models/#{model}:generateContent", body, opts, &parse/1)
    else
      {:error, :invalid_model}
    end
  end

  defp encode(%{role: :user, image: url, content: text}) do
    {mime, bytes} = Norn.Image.split(url)
    %{role: "user", parts: [%{inlineData: %{mimeType: mime, data: bytes}}, %{text: text}]}
  end

  defp encode({:results, messages}) do
    parts =
      for m <- messages do
        key = if Map.get(m, :failed), do: :error, else: :output
        response = %{name: m.name, response: %{key => m.content}}
        %{functionResponse: with_id(response, m.call_id)}
      end

    images =
      for %{image: url} <- messages do
        {mime, bytes} = Norn.Image.split(url)
        %{inlineData: %{mimeType: mime, data: bytes}}
      end

    %{role: "user", parts: parts ++ images}
  end

  defp encode(%{replay: parts}), do: %{role: "model", parts: parts}

  defp encode(%{role: :assistant, calls: calls}) do
    parts = for c <- calls, do: %{functionCall: with_id(%{name: c.name, args: c.arguments}, c.id)}
    %{role: "model", parts: parts}
  end

  defp encode(msg),
    do: %{
      role: if(msg.role == :assistant, do: "model", else: "user"),
      parts: [%{text: msg.content}]
    }

  defp with_id(data, "norn-no-id-" <> _), do: data
  defp with_id(data, id), do: Map.put(data, :id, id)

  defp parse(
         %{"candidates" => [%{"finishReason" => "STOP", "content" => %{"parts" => parts}} | _]} =
           resp
       )
       when is_list(parts) do
    calls =
      for %{"functionCall" => call} <- parts,
          do:
            Cloud.call(
              call["id"] || "norn-no-id-" <> Cloud.id(),
              call["name"],
              call["args"] || %{}
            )

    text =
      for %{"text" => t} = part <- parts, part["thought"] != true, is_binary(t), into: "", do: t

    usage =
      Cloud.tally(
        resp["usageMetadata"],
        "promptTokenCount",
        "candidatesTokenCount",
        "totalTokenCount"
      )

    {:reply, text, calls, parts, usage}
  end

  defp parse(_), do: {:error, :incomplete_response}
end
