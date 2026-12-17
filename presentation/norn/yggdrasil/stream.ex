defmodule Norn.Yggdrasil.Stream do
  @moduledoc """
  A private, live subscription for one selected conversation. Keep room
  for ordinary HTTP requests even when several tabs are left open. Clients
  without a stream continue to work through the regular snapshot API.
  """
  alias Norn.{Client, Protocol}
  alias Norn.Yggdrasil.Bridge

  @max_streams 4
  @preview 8192

  def open(socket, %{bridge: bridge, streams: counter}, %{"id" => id}) when is_binary(id) do
    used = :atomics.add_get(counter, 1, 1)

    try do
      with true <- used <= @max_streams,
           :ok <- Bridge.member(bridge, id),
           {:ok, _, handle} <-
             Client.subscribe(bridge.endpoint, id,
               activity: true,
               history: :none,
               live_only: true
             ) do
        try do
          with :ok <- :inet.setopts(socket, active: :once),
               :ok <-
                 :gen_tcp.send(socket, [
                   "HTTP/1.1 200 OK\r\nConnection: close\r\n",
                   "Content-Type: application/x-ndjson\r\nCache-Control: no-store\r\n",
                   "X-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n\r\n",
                   "{\"type\":\"ready\"}\n"
                 ]) do
            follow(socket, id, handle.ref)
          end

          :ok
        after
          Client.unsubscribe(handle)
        end
      else
        false -> {:error, :stream_limit}
        error -> error
      end
    after
      :atomics.sub(counter, 1, 1)
    end
  end

  def open(_, _, _), do: {:error, :invalid_request}

  defp follow(socket, id, ref) do
    receive do
      {:norn, ^id, nil, :closed} ->
        :ok

      {:norn, ^id, run, event} ->
        with {:message_queue_len, count} when count < 512 <-
               Process.info(self(), :message_queue_len),
             :ok <- push(socket, run, event) do
          follow(socket, id, ref)
        end

      {:DOWN, ^ref, _, _, _} ->
        :ok

      {^ref, _} ->
        :ok

      {:tcp_closed, ^socket} ->
        :ok

      {:tcp_error, ^socket, _} ->
        :ok

      {:tcp, ^socket, _} ->
        :ok
    after
      12_000 ->
        if :gen_tcp.send(socket, "\n") == :ok, do: follow(socket, id, ref)
    end
  end

  # Do not replay whole prompts, private approval tickets or attachments on
  # the event stream. The API supplies snapshots and exact review arguments.
  defp push(socket, run, event) do
    data =
      case event do
        {:tool_started, name, args} ->
          %{type: "tool_started", name: name, preview: clip(JSON.encode!(args))}

        {:tool_finished, name, {status, output}} ->
          %{
            type: "tool_finished",
            name: name,
            ok: status == :ok,
            preview: clip(Protocol.error(output))
          }

        {:delta, _} ->
          %{type: "progress"}

        {:agent_progress, _} ->
          %{type: "progress"}

        {:skills_selected, skills} ->
          %{type: "skills", names: Enum.map(skills, & &1.name)}

        {:files_selected, files} ->
          %{type: "files", names: files}

        :sessions_changed ->
          %{type: "directory"}

        _ ->
          %{type: "changed"}
      end

    :gen_tcp.send(socket, [JSON.encode_to_iodata!(Map.put(data, :run, run)), "\n"])
  end

  defp clip(text) when byte_size(text) <= @preview, do: text

  defp clip(text),
    do: String.replace_invalid(binary_part(text, 0, @preview), "") <> "\n[preview clipped]"
end
