defmodule Norn.Providers do
  @moduledoc "Built-in providers available by name. Custom model modules also work directly in Norn.session/1."
  alias Norn.{HTTP, Models, Agents.Codex}

  @providers %{
    "ollama" => Models.Ollama,
    "openai" => Models.OpenAI,
    "openrouter" => Models.OpenRouter,
    "anthropic" => Models.Anthropic,
    "google" => Models.Gemini,
    "codex" => Codex
  }
  defp registry do
    Map.merge(Application.get_env(:norn, :providers, %{}), @providers)
  end

  def list, do: Map.keys(registry()) |> Enum.sort()

  def resolve(provider, model) when is_binary(model) do
    case Map.fetch(registry(), to_string(provider)) do
      {:ok, module} when model != "" ->
        if Code.ensure_loaded?(module) and
             (function_exported?(module, :chat, 3) or function_exported?(module, :run, 5)),
           do: {:ok, {module, [model: model]}},
           else: {:error, :invalid_provider}

      {:ok, _} ->
        {:error, :missing_model}

      :error ->
        {:error, :unknown_provider}
    end
  end

  def resolve(_, _), do: {:error, :invalid_model}

  def describe({module, opts}) do
    name = Enum.find_value(registry(), fn {k, v} -> if v == module, do: k end)

    agent? =
      Code.ensure_loaded?(module) and function_exported?(module, :run, 5) and
        not function_exported?(module, :chat, 3)

    %{
      provider: name || inspect(module),
      model: if(name, do: opts[:model]),
      kind: if(agent?, do: :agent, else: :model)
    }
  end

  @doc "Fetch the provider's current model IDs. Listing does not issue a prompt."
  def models(provider, opts \\ [])
  def models(:codex, opts), do: models("codex", opts)
  def models("codex", opts), do: Codex.models(opts)
  def models(provider, opts) when is_atom(provider), do: models(to_string(provider), opts)

  def models(provider, opts) when is_map_key(@providers, provider) do
    pages(provider, opts, nil, [], 50)
  end

  def models(provider, opts), do: extension(provider, :models, opts)

  defp pages(_, _, _, _, 0), do: {:error, :pagination_limit}

  defp pages(provider, opts, cursor, acc, left) do
    path =
      case provider do
        "ollama" -> "/tags"
        "google" -> "/models?pageSize=100" <> cursor_param("pageToken", cursor)
        "anthropic" -> "/models?limit=100" <> cursor_param("after_id", cursor)
        _ -> "/models"
      end

    with {:ok, data, _} <- HTTP.request(provider, :get, path, nil, opts),
         rows when is_list(rows) <- data["data"] || data["models"] do
      names =
        for row <- rows,
            is_map(row),
            id = row["id"] || row["name"],
            is_binary(id),
            provider != "google" or "generateContent" in (row["supportedGenerationMethods"] || []),
            do: String.replace_prefix(id, "models/", "")

      next = data["nextPageToken"] || (data["has_more"] && data["last_id"])

      if is_binary(next) and next != "" do
        pages(provider, opts, next, names ++ acc, left - 1)
      else
        {:ok, Enum.sort(Enum.uniq(names ++ acc))}
      end
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_catalog}
    end
  end

  defp cursor_param(_, nil), do: ""
  defp cursor_param(key, cursor), do: "&" <> URI.encode_query([{key, cursor}])

  def quota(provider, opts \\ [])
  def quota(provider, opts) when is_atom(provider), do: quota(to_string(provider), opts)
  def quota("codex", opts), do: Codex.quota(opts)

  def quota("openrouter", opts) do
    with {:ok, body, _} <- HTTP.request("openrouter", :get, "/key", nil, opts) do
      case body do
        %{"data" => %{} = data} ->
          {:ok,
           Map.take(data, ~w(limit limit_remaining limit_reset usage usage_daily usage_monthly))}

        _ ->
          {:error, :invalid_response}
      end
    end
  end

  def quota(provider, _) when is_map_key(@providers, provider), do: {:error, :quota_unavailable}
  def quota(provider, opts), do: extension(provider, :quota, opts)

  defp extension(provider, callback, opts) do
    with {:ok, {mod, _}} <- resolve(provider, "discovery") do
      if function_exported?(mod, callback, 1),
        do: apply(mod, callback, [opts]),
        else: {:error, :unsupported_operation}
    end
  end
end
