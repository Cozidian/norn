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

  def resolve(provider, model)
      when is_binary(model) and (is_atom(provider) or is_binary(provider)) do
    case Map.fetch(registry(), to_string(provider)) do
      {:ok, module} when model != "" ->
        if model_id?(model), do: adapter(module, model: model), else: {:error, :invalid_model}

      {:ok, _} ->
        {:error, :missing_model}

      :error ->
        {:error, :unknown_provider}
    end
  end

  def resolve(_, _), do: {:error, :invalid_model}

  @doc false
  def adapter(module, opts) do
    if is_atom(module) and Keyword.keyword?(opts) and Code.ensure_loaded?(module) and
         (model?(module) or function_exported?(module, :run, 5)),
       do: {:ok, {module, opts}},
       else: {:error, :invalid_provider}
  end

  defp model?(module),
    do: function_exported?(module, :chat, 3) or function_exported?(module, :chat_stream, 4)

  @doc false
  def chat({mod, opts}, messages, tools, stream?, emit) do
    cond do
      function_exported?(mod, :chat_stream, 4) ->
        mod.chat_stream(messages, tools, opts, emit)

      stream? && mod in Map.values(@providers) ->
        mod.chat(messages, tools, Keyword.put(opts, :on_delta, emit))

      true ->
        mod.chat(messages, tools, opts)
    end
  end

  def describe({module, opts}) do
    name = Enum.find_value(registry(), fn {k, v} -> if v == module, do: k end)

    agent? =
      Code.ensure_loaded?(module) and function_exported?(module, :run, 5) and
        not model?(module)

    %{
      provider: name || inspect(module),
      model: if(name, do: opts[:model]),
      kind: if(agent?, do: :agent, else: :model)
    }
  end

  @doc "Fetch the provider's current model IDs. Listing does not issue a prompt."
  def models(provider, opts \\ []) do
    case fetch_models(provider, opts) do
      {:ok, ids} when is_list(ids) ->
        if Enum.all?(ids, &model_id?/1),
          do: {:ok, Enum.uniq(ids)},
          else: {:error, :invalid_catalog}

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_catalog}
    end
  rescue
    _ -> {:error, :invalid_catalog}
  catch
    :exit, {:timeout, _} -> {:error, :timeout}
    _, _ -> {:error, :invalid_catalog}
  end

  defp model_id?(name),
    do:
      is_binary(name) and String.valid?(name) and String.trim(name) != "" and
        not String.match?(name, ~r/[\p{Cc}\p{Cf}]/u)

  defp fetch_models(provider, opts) when is_atom(provider),
    do: fetch_models(to_string(provider), opts)

  defp fetch_models("codex", opts), do: Codex.models(opts)

  defp fetch_models(provider, opts) when is_map_key(@providers, provider) do
    pages(provider, opts, nil, [], 50)
  end

  defp fetch_models(provider, opts), do: extension(provider, :models, opts)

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
