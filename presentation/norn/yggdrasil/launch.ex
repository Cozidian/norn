defmodule Norn.Yggdrasil.Launch do
  @moduledoc """
  Opens a conversation without an anchor. The browser can choose ordinary
  session settings. Executables, policy, provider transport and credentials
  never come from a browser request.
  """
  alias Norn.Client

  @keys ~w(op name provider model workspace create_workspace mode container_engine memory auto)
  @trusted ~w(skill_dirs skills reviewer review_mode review_timeout inspection policy system context_bytes max_steps max_tokens max_cost timeout idle_timeout stream)
  @modes ~w(chat read agent isolated)
  @engines ~w(podman docker)

  def request(%{access: :demo} = b, %{"op" => "new"} = q) do
    if Map.keys(q) -- ~w(op name) == [] and optional_name?(q["name"]),
      do: Norn.Demo.new(b.demo_root, b.anchor, q["name"]),
      else: {:error, :invalid_request}
  end

  def request(%{access: :demo}, _), do: {:error, :invalid_request}

  def request(b, %{"op" => "preferences"}) do
    with {:ok, opts} <- Client.defaults(),
         {:ok, providers} <- Client.command(b.endpoint, nil, "providers") do
      {:ok,
       %{
         providers: providers,
         provider: opts["provider"],
         model: opts["model"],
         workspace: Path.expand(opts["workspace"] || File.cwd!()),
         mode: opts["mode"],
         auto: opts["approve"] != true and opts["auto"] != false,
         memory: opts["memory"] == true and b.endpoint != :local,
         container_engine: engine(opts)
       }}
    end
  end

  def request(b, %{"op" => "models", "provider" => provider}) when is_binary(provider),
    do: Client.command(b.endpoint, nil, "models", %{"provider" => provider})

  def request(b, %{"op" => "new", "provider" => p, "model" => m, "mode" => mode} = q)
      when is_binary(p) and is_binary(m) and mode in @modes do
    with true <- Map.keys(q) -- @keys == [],
         true <- optional_name?(q["name"]),
         true <- is_boolean(Map.get(q, "auto", true)) and is_boolean(Map.get(q, "memory", false)),
         true <- is_boolean(Map.get(q, "create_workspace", false)),
         true <- mode != "chat" or not Map.has_key?(q, "create_workspace"),
         true <- q["container_engine"] in [nil | @engines],
         {:ok, location} <- workspace(mode, q["workspace"]),
         {:ok, opts} <- Client.defaults() do
      flags =
        opts
        |> Map.take(@trusted)
        |> Map.put("auto", opts["approve"] != true and opts["auto"] != false)
        |> Map.merge(Map.take(q, ~w(name model provider mode auto memory create_workspace)))
        |> Map.merge(location)
        |> Map.put("container_engine", q["container_engine"] || engine(opts))

      Client.create(b.endpoint, flags, b.anchor)
    else
      false -> {:error, :invalid_request}
      error -> error
    end
  end

  def request(b, %{"op" => "saved"}), do: Client.saved(b.endpoint, b.anchor)

  def request(b, %{"op" => "resume", "target" => target}) when is_binary(target),
    do: Client.resume(b.endpoint, b.anchor, target)

  def request(_, _), do: {:error, :invalid_request}

  defp optional_name?(name), do: is_nil(name) or is_binary(name)

  defp engine(%{"docker" => true}), do: "docker"
  defp engine(%{"podman" => true}), do: "podman"
  defp engine(opts), do: opts["container_engine"] || "podman"

  defp workspace("chat", nil), do: {:ok, %{}}
  defp workspace("chat", _), do: {:error, :chat_has_no_tools}

  defp workspace(_, path) when is_binary(path) do
    if String.trim(path) != "" and not String.contains?(path, <<0>>),
      do: {:ok, %{"workspace" => Path.expand(path)}},
      else: {:error, :workspace_required}
  end

  defp workspace(_, _), do: {:error, :workspace_required}
end
