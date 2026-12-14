defmodule Norn.MCP do
  @moduledoc """
  MCP stdio client for explicitly trusted local tools. Each discovery or
  invocation gets a fresh subprocess. No shell interpolation or persisted server state.
  """
  @version "2025-06-18"
  def connect([command | args] = argv) when is_binary(command) do
    with true <- Enum.all?(args, &is_binary/1),
         {:ok, tools} <- with_client(argv, &list(&1, nil, [], 20)) do
      {:ok, {__MODULE__, {argv, tools}}}
    else
      false -> {:error, :invalid_mcp_command}
      err -> err
    end
  end

  def connect(_), do: {:error, :invalid_mcp_command}
  def tools({_, tools}), do: tools

  def call("mcp_" <> name, args, _, {argv, _}) do
    with_client(argv, fn port ->
      result = request(port, "tools/call", %{name: name, arguments: args})
      text = for %{"type" => "text", "text" => t} <- result["content"] || [], is_binary(t), do: t

      value =
        if text == [], do: JSON.encode!(result["structuredContent"]), else: Enum.join(text, "\n")

      if result["isError"], do: {:error, value}, else: {:ok, value}
    end)
  end

  defp list(_, _, _, 0), do: {:error, :pagination_limit}

  defp list(port, cursor, acc, n) do
    data = request(port, "tools/list", if(cursor, do: %{cursor: cursor}, else: %{}))

    specs =
      for %{"name" => name, "inputSchema" => %{"type" => "object"} = schema} = tool <-
            Map.fetch!(data, "tools"),
          is_binary(name) and Regex.match?(~r/\A[A-Za-z0-9_-]{1,54}\z/, name),
          do: %{name: "mcp_" <> name, description: tool["description"] || name, schema: schema}

    if data["nextCursor"],
      do: list(port, data["nextCursor"], acc ++ specs, n - 1),
      else: {:ok, acc ++ specs}
  end

  defp with_client([command | args], fun) do
    with path when is_binary(path) <- System.find_executable(command) do
      port =
        Port.open({:spawn_executable, path}, [
          :binary,
          :exit_status,
          {:line, 1_048_576},
          args: args,
          env: Norn.Auth.scrub_env()
        ])

      try do
        data =
          request(port, "initialize", %{
            protocolVersion: @version,
            capabilities: %{},
            clientInfo: %{name: "norn", version: to_string(Application.spec(:norn, :vsn))}
          })

        unless data["protocolVersion"] in [@version, "2025-03-26", "2024-11-05"] and
                 is_map(data["capabilities"]["tools"]) do
          throw(:unsupported_mcp_server)
        end

        send_json(port, %{method: "notifications/initialized"})
        fun.(port)
      after
        if Port.info(port), do: Port.close(port)
      end
    else
      _ -> {:error, :mcp_not_installed}
    end
  rescue
    _ -> {:error, :mcp_protocol_error}
  catch
    reason when is_atom(reason) -> {:error, reason}
  end

  defp send_json(port, msg),
    do: Port.command(port, [JSON.encode!(Map.put(msg, :jsonrpc, "2.0")), "\n"])

  defp request(port, method, params) do
    id = System.unique_integer([:positive])
    send_json(port, %{id: id, method: method, params: params})
    await(port, id, System.monotonic_time(:millisecond) + 20_000)
  end

  defp await(port, id, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)
    if remaining <= 0, do: throw(:mcp_timeout)

    receive do
      {^port, {:data, {:eol, line}}} ->
        case JSON.decode!(line) do
          %{"id" => ^id, "result" => result} ->
            result

          %{"id" => ^id, "error" => _} ->
            throw(:mcp_error)

          %{"id" => other, "method" => method} ->
            reply =
              if method == "ping",
                do: %{id: other, result: %{}},
                else: %{id: other, error: %{code: -32601, message: "Unsupported"}}

            send_json(port, reply)
            await(port, id, deadline)

          _ ->
            await(port, id, deadline)
        end

      {^port, _} ->
        throw(:mcp_disconnected)
    after
      remaining -> throw(:mcp_timeout)
    end
  end
end
