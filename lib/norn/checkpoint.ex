defmodule Norn.Checkpoint do
  @moduledoc false
  # Only data crosses this boundary. No pids, provider configuration,
  # capabilities, pending commands or dynamically constructed atoms.
  def save(path, history) do
    bytes = JSON.encode!(%{version: 1, messages: history})

    case File.open(path, [:write, :exclusive, :binary], fn io ->
           with :ok <- File.chmod(path, 0o600), do: IO.binwrite(io, bytes)
         end) do
      {:ok, result} -> result
      error -> error
    end
  end

  def load(path) do
    with {:ok, bytes} <- File.read(path) do
      case JSON.decode(bytes) do
        {:ok, %{"version" => 1, "messages" => list}} when is_list(list) ->
          {:ok, Enum.map(list, &decode/1)}

        _ ->
          {:error, :invalid_checkpoint}
      end
    end
  catch
    :invalid -> {:error, :invalid_checkpoint}
  end

  defp decode(%{"role" => "assistant", "content" => "", "calls" => [_ | _] = calls}) do
    %{role: :assistant, content: "", calls: Enum.map(calls, &decode_call/1)}
  end

  defp decode(%{"role" => "tool", "content" => content, "name" => name})
       when is_binary(content) and is_binary(name),
       do: %{role: :tool, content: content, name: name}

  defp decode(%{"role" => role, "content" => content})
       when role in ["system", "user", "assistant"] and is_binary(content),
       do: %{role: String.to_existing_atom(role), content: content}

  defp decode(_), do: throw(:invalid)

  defp decode_call(%{"name" => name, "arguments" => args}) when is_binary(name) and is_map(args),
    do: %{name: name, arguments: args}

  defp decode_call(_), do: throw(:invalid)
end
