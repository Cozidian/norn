defmodule Norn.HTTP do
  @moduledoc false
  # Keep origins fixed. A model name, server-provided cursor or checkpoint
  # must never choose where a provider's Authorization header is sent.
  @bases %{
    "openai" => "https://api.openai.com/v1",
    "anthropic" => "https://api.anthropic.com/v1",
    "google" => "https://generativelanguage.googleapis.com/v1beta",
    "openrouter" => "https://openrouter.ai/api/v1",
    "ollama" => "http://127.0.0.1:11434/api"
  }

  def request(provider, method, path, body, opts) do
    url = Map.fetch!(@bases, provider) <> path

    transport =
      Keyword.get(opts, :transport, &send_request(&1, &2, &3, &4, &5, provider, opts[:on_delta]))

    with {:ok, headers} <- headers(provider, path) do
      case transport.(method, url, headers, body, Keyword.get(opts, :timeout, 120_000)) do
        {:ok, 200, response_headers, data} ->
          case JSON.decode(data) do
            {:ok, %{"error" => _}} -> {:error, {:provider_error, provider}}
            {:ok, %{} = json} -> {:ok, json, limits(response_headers)}
            _ -> {:error, :invalid_json}
          end

        {:ok, status, headers, _} ->
          {:error, {:http, provider, status, limits(headers)}}

        {:error, reason}
        when reason in [:timeout, :incomplete_response, :invalid_stream, :stream_too_large] ->
          {:error, reason}

        _ ->
          {:error, {:connection_failed, provider}}
      end
    end
  end

  defp headers("ollama", _), do: {:ok, []}
  defp headers("openrouter", path) when path in ["/auth/keys", "/models"], do: {:ok, []}

  defp headers("google", _) do
    case System.get_env("NORN_GOOGLE_PROJECT") do
      nil ->
        with {:ok, key} <- Norn.Auth.fetch("google"), do: {:ok, [{"x-goog-api-key", key}]}

      project ->
        Norn.GoogleAuth.headers(project)
    end
  end

  defp headers(provider, _) do
    with {:ok, key} <- Norn.Auth.fetch(provider) do
      case provider do
        "anthropic" -> {:ok, [{"x-api-key", key}, {"anthropic-version", "2023-06-01"}]}
        _ -> {:ok, [{"authorization", "Bearer " <> key}]}
      end
    end
  end

  defp send_request(method, url, headers, body, timeout, provider, emit) do
    {url, body} =
      cond do
        is_nil(emit) ->
          {url, body}

        provider == "google" ->
          {String.replace_suffix(url, ":generateContent", ":streamGenerateContent?alt=sse"), body}

        provider == "openrouter" ->
          {url, Map.merge(body, %{stream: true, stream_options: %{include_usage: true}})}

        true ->
          {url, Map.put(body, :stream, true)}
      end

    headers = for {k, v} <- headers, do: {to_charlist(k), to_charlist(v)}
    target = to_charlist(url)

    req =
      if method == :get,
        do: {target, headers},
        else: {target, headers, ~c"application/json", JSON.encode!(body)}

    options = [
      timeout: timeout,
      connect_timeout: 10_000,
      autoredirect: false,
      ssl: :httpc.ssl_verify_host_options(true)
    ]

    result =
      if emit,
        do: Norn.Streaming.request(provider, req, options, emit),
        else: :httpc.request(method, req, options, body_format: :binary)

    case result do
      {:ok, {{_, code, _}, headers, body}} -> {:ok, code, headers, body}
      {:error, _} = error -> error
    end
  end

  defp limits(headers) do
    for {name, value} <- headers,
        key = String.downcase(to_string(name)),
        key == "retry-after" or String.starts_with?(key, ["x-ratelimit-", "anthropic-ratelimit-"]),
        into: %{},
        do: {key, to_string(value)}
  end
end
