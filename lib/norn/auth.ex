defmodule Norn.Auth do
  @moduledoc """
  Resolve a key on the host at request time. Environment variables take precedence
  over the Linux Secret Service. Credentials are never part of session options.
  """
  @vars %{
    "openai" => ["OPENAI_API_KEY"],
    "anthropic" => ["ANTHROPIC_API_KEY"],
    "google" => ["GEMINI_API_KEY", "GOOGLE_API_KEY"],
    "openrouter" => ["OPENROUTER_API_KEY"]
  }

  def variables(provider), do: Map.get(@vars, provider, [])

  def scrub_env do
    for key <- [
          "CODEX_API_KEY",
          "CODEX_ACCESS_TOKEN",
          "GOOGLE_APPLICATION_CREDENTIALS",
          "CLOUDSDK_AUTH_ACCESS_TOKEN" | List.flatten(Map.values(@vars))
        ],
        do: {String.to_charlist(key), false}
  end

  def fetch(provider) when is_map_key(@vars, provider) do
    case Enum.find_value(variables(provider), &System.get_env/1) do
      nil -> lookup(provider)
      key -> validate(key)
    end
  end

  def fetch(_), do: {:error, :unsupported_auth}

  defp validate(key) do
    key = String.trim(key)

    if key != "" and String.match?(key, ~r/\A[!-~]+\z/),
      do: {:ok, key},
      else: {:error, :invalid_key}
  end

  defp lookup(provider) do
    with path when is_binary(path) <- System.find_executable("secret-tool"),
         {key, 0} <- System.cmd(path, ["lookup" | attributes(provider)], stderr_to_stdout: true),
         {:ok, _} = ok <- validate(key) do
      ok
    else
      _ -> {:error, {:missing_key, hd(variables(provider))}}
    end
  end

  defp attributes(provider), do: ["application", "norn", "provider", provider]

  def store(provider, key) when is_map_key(@vars, provider) do
    with {:ok, value} <- validate(key),
         path when is_binary(path) <- System.find_executable("secret-tool") do
      # A one-line pipe lets secret-tool see EOF without placing the secret
      # in any process argument, child environment or temporary file.
      args = [path, "store", "--label=Norn " <> provider | attributes(provider)]
      script = ~S(IFS= read -r value && printf '%s' "$value" | "$@")

      port =
        Port.open({:spawn_executable, "/bin/sh"}, [
          :binary,
          :exit_status,
          :stderr_to_stdout,
          args: ["-c", script, "norn" | args],
          env: scrub_env()
        ])

      Port.command(port, [value, "\n"])
      await_store(port)
    else
      nil -> {:error, :secret_tool_required}
      error -> error
    end
  end

  defp await_store(port) do
    receive do
      {^port, {:exit_status, 0}} -> :ok
      {^port, {:exit_status, _}} -> {:error, :keyring_unavailable}
      {^port, {:data, _}} -> await_store(port)
    after
      60_000 ->
        Port.close(port)
        {:error, :keyring_timeout}
    end
  end

  def forget(provider) when is_map_key(@vars, provider) do
    with path when is_binary(path) <- System.find_executable("secret-tool"),
         {_, 0} <- System.cmd(path, ["clear" | attributes(provider)], stderr_to_stdout: true) do
      :ok
    else
      _ -> {:error, :keyring_entry_unavailable}
    end
  end

  @doc "OpenRouter's terminal PKCE flow. The user enters a single-use code in the terminal."
  def openrouter_url do
    verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    challenge = Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)

    query =
      URI.encode_query(%{
        code_challenge: challenge,
        code_challenge_method: "S256",
        key_label: "Norn"
      })

    {"https://openrouter.ai/auth?" <> query, verifier}
  end

  def exchange(code, verifier, opts \\ []) do
    data = %{code: code, code_verifier: verifier, code_challenge_method: "S256"}

    case Norn.HTTP.request("openrouter", :post, "/auth/keys", data, opts) do
      {:ok, %{"key" => key}, _} when is_binary(key) -> validate(key)
      {:ok, _, _} -> {:error, :invalid_exchange}
      error -> error
    end
  end
end
