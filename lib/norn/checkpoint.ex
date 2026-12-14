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

  def messages(list) when is_list(list), do: Enum.map(list, &decode/1)

  defp decode(%{"role" => "assistant", "content" => "", "calls" => [_ | _] = calls}) do
    %{role: :assistant, content: "", calls: Enum.map(calls, &decode_call/1)}
  end

  defp decode(%{"role" => "tool", "content" => content, "name" => name} = raw)
       when is_binary(content) and is_binary(name) do
    msg = optional_id(%{role: :tool, content: content, name: name}, :call_id, raw["call_id"])
    if raw["failed"] == true, do: Map.put(msg, :failed, true), else: msg
  end

  defp decode(%{"role" => "user", "content" => content, "steering" => true})
       when is_binary(content),
       do: %{role: :user, content: content, steering: true}

  defp decode(%{"role" => role, "content" => content})
       when role in ["system", "user", "assistant"] and is_binary(content),
       do: %{role: String.to_existing_atom(role), content: content}

  defp decode(_), do: throw(:invalid)

  defp decode_call(%{"name" => name, "arguments" => args} = raw)
       when is_binary(name) and is_map(args),
       do: optional_id(%{name: name, arguments: args}, :id, raw["id"])

  defp decode_call(_), do: throw(:invalid)

  defp optional_id(value, _, nil), do: value
  defp optional_id(value, key, id) when is_binary(id) and id != "", do: Map.put(value, key, id)
  defp optional_id(_, _, _), do: throw(:invalid)
end
