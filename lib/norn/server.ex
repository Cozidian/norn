defmodule Norn.Server do
  @moduledoc """
  Same-user Unix socket service. One newline-delimited JSON request per connection.
  The listener owns no session. A dropped client never owns or cancels a run.
  """
  alias Norn.{Journal, Protocol, Runtime}

  @packet_size 8_388_608
  @options [
    :binary,
    packet: :line,
    packet_size: @packet_size,
    active: false,
    send_timeout: 5000,
    send_timeout_close: true
  ]

  def socket(root), do: Path.join(root, "norn.sock")

  defp connect(root) do
    :gen_tcp.connect({:local, socket(root)}, 0, @options, 2000)
  catch
    # An overlong local address exits instead of returning a socket error.
    :exit, :badarg -> {:error, :invalid_socket_path}
  end

  defp listen(root) do
    path = socket(root)

    # A reconnect burst may arrive before the accept loop has started the
    # first supervised handler. Keep pending connects queued in the kernel.
    listen_options = [{:ifaddr, {:local, path}}, {:backlog, 128} | @options]

    case :gen_tcp.listen(0, listen_options) do
      {:error, :eaddrinuse} ->
        case connect(root) do
          {:error, :econnrefused} ->
            with {:ok, %{type: :other}} <- File.lstat(path),
                 :ok <- File.rm(path),
                 do: :gen_tcp.listen(0, listen_options)

          {:ok, sock} ->
            :gen_tcp.close(sock)
            {:error, :already_running}

          _ ->
            {:error, :socket_in_use}
        end

      other ->
        other
    end
  end

  def serve(root \\ Journal.root()) do
    store = Path.join(root, "sessions")

    with :ok <- Journal.prepare(root),
         :ok <- Journal.prepare(store),
         {:ok, socket} <- listen(root) do
      try do
        :ok = File.chmod(socket(root), 0o600)
        accept(socket, store)
      after
        :gen_tcp.close(socket)
        File.rm(socket(root))
      end
    end
  end

  defp accept(listener, store) do
    case :gen_tcp.accept(listener, 250) do
      {:ok, socket} ->
        parent = self()

        {:ok, pid} =
          Task.Supervisor.start_child(Norn.Clients, fn ->
            receive do
              :go -> handle(socket, store, parent)
            after
              5000 -> :ok
            end
          end)

        case :gen_tcp.controlling_process(socket, pid) do
          :ok -> send(pid, :go)
          _ -> :gen_tcp.close(socket)
        end

        accept(listener, store)

      {:error, :timeout} ->
        receive do
          :stop -> :ok
        after
          0 -> accept(listener, store)
        end

      error ->
        error
    end
  end

  defp handle(sock, store, parent) do
    try do
      deadline = System.monotonic_time(:millisecond) + 10_000

      with {:ok, line} <- read_line(sock, nil, deadline),
           {:ok, %{"op" => op} = q} <- JSON.decode(line) do
        if op in ["watch", "ask", "subscribe"], do: :inet.setopts(sock, active: :once)

        result =
          dispatch(q, store, fn event ->
            if send_line(sock, %{event: event}) != :ok, do: throw(:disconnected)
          end)

        reply =
          case result do
            {:ok, value} -> %{ok: value}
            :ok -> %{ok: true}
            {:error, reason} -> %{error: Protocol.error(reason)}
          end

        send_line(sock, reply)
        if op == "stop", do: send(parent, :stop)
      else
        _ -> send_line(sock, %{error: "invalid_request"})
      end
    rescue
      _ -> send_line(sock, %{error: "invalid_request"})
    catch
      :throw, :disconnected -> :ok
      :exit, _ -> send_line(sock, %{error: "session_unavailable"})
    after
      :gen_tcp.close(sock)
    end
  end

  defp send_line(sock, value) do
    line = [JSON.encode_to_iodata!(value), "\n"]

    cond do
      IO.iodata_length(line) <= @packet_size ->
        :gen_tcp.send(sock, line)

      is_map_key(value, :event) or is_map_key(value, :ok) ->
        :gen_tcp.send(sock, [JSON.encode!(%{error: "message_too_large"}), "\n"])
        {:error, :message_too_large}

      true ->
        {:error, :message_too_large}
    end
  end

  def request(query, root \\ Journal.root(), on_event \\ fn _ -> :ok end, owner \\ nil) do
    with {:ok, sock} <- connect(root) do
      try do
        with :ok <- send_line(sock, query), do: replies(sock, on_event, owner)
      after
        :gen_tcp.close(sock)
      end
    else
      {:error, :invalid_socket_path} = error -> error
      {:error, _} -> {:error, :runtime_unavailable}
    end
  end

  # :line can return the contents of a full socket buffer before it sees
  # the delimiter. Assemble bytes first, including split UTF-8 sequences.
  # Keep the same size and time bounds across all chunks of one message.
  defp read_line(sock, owner, deadline),
    do: read_line(sock, owner, deadline, @packet_size, [])

  defp read_line(sock, owner, deadline, remaining, parts) do
    with {:ok, part} <- read_chunk(sock, owner, deadline) do
      left = remaining - byte_size(part)

      cond do
        left < 0 ->
          {:error, :message_too_large}

        :binary.last(part) == ?\n ->
          if parts == [],
            do: {:ok, part},
            else: {:ok, IO.iodata_to_binary(Enum.reverse([part | parts]))}

        left == 0 ->
          {:error, :message_too_large}

        true ->
          read_line(sock, owner, deadline, left, [part | parts])
      end
    end
  end

  defp read_chunk(sock, nil, :infinity), do: :gen_tcp.recv(sock, 0)

  defp read_chunk(sock, nil, deadline) do
    timeout = deadline - System.monotonic_time(:millisecond)
    if timeout > 0, do: :gen_tcp.recv(sock, 0, timeout), else: {:error, :timeout}
  end

  # Long-lived subscriptions end when their owner exits, even if the
  # session stays idle indefinitely.
  defp read_chunk(sock, owner, :infinity) do
    with :ok <- :inet.setopts(sock, active: :once) do
      receive do
        {:tcp, ^sock, line} -> {:ok, line}
        {:tcp_error, ^sock, reason} -> {:error, reason}
        {:tcp_closed, ^sock} -> {:error, :closed}
        {:DOWN, ^owner, _, _, _} -> {:error, :owner_closed}
      end
    end
  end

  defp replies(sock, on_event, owner) do
    with {:ok, line} <- read_line(sock, owner, :infinity),
         {:ok, msg} <- JSON.decode(line) do
      case msg do
        %{"event" => event} ->
          on_event.(event)
          replies(sock, on_event, owner)

        %{"ok" => value} ->
          {:ok, value}

        %{"error" => reason} ->
          {:error, reason}
      end
    else
      _ -> {:error, :disconnected}
    end
  end

  defp dispatch(%{"op" => op}, _, _) when op in ["status", "stop"],
    do:
      {:ok,
       %{
         pid: System.pid(),
         sessions: length(Norn.sessions()),
         version: to_string(Application.spec(:norn, :vsn))
       }}

  defp dispatch(%{"op" => op} = q, _, _) when op in ["providers", "models"],
    do: Runtime.command(nil, op, q)

  defp dispatch(%{"op" => "graph"}, store, _), do: {:ok, Norn.graph(store: store)}

  defp dispatch(%{"op" => "sessions", "id" => nil}, store, _),
    do: {:ok, Norn.Directory.list_store(store)}

  # A cold client has no anchor. It can open a service conversation by ID
  # or copy a legacy local conversation. Never accept a store from the wire.
  defp dispatch(%{"op" => "saved", "id" => nil}, store, _) do
    local = Norn.Archive.list(history(store)) |> Enum.map(&Map.put(&1, :source, "history"))
    {:ok, Enum.sort_by(Norn.Archive.list(store) ++ local, & &1.updated_at, :desc)}
  end

  defp dispatch(%{"op" => "resume", "id" => nil, "target" => id}, store, _) when is_binary(id) do
    cond do
      Journal.exists?(store, id) ->
        with :ok <- ensure_live(id, store), do: {:ok, id}

      Journal.exists?(history(store), id) ->
        with {:ok, engine} <- Norn.Options.default_engine(),
             do:
               Norn.continuation(id,
                 source_store: history(store),
                 store: store,
                 container_engine: engine
               )

      true ->
        {:error, :not_found}
    end
  end

  # Observers must not reopen journals, including when a session closes
  # between graph discovery and a snapshot or a user decision.
  defp dispatch(%{"id" => id, "live_only" => true} = q, store, emit) when is_binary(id) do
    if Norn.Directory.store(id) == {:ok, Path.expand(store)},
      do: action(q, id, emit),
      else: {:error, :not_found}
  end

  defp dispatch(%{"op" => "timeline", "id" => id} = q, store, emit) when is_binary(id),
    do: dispatch(Map.put(q, "live_only", true), store, emit)

  # Diagnostics must never recover a session or repair its journal.
  defp dispatch(%{"op" => "doctor", "id" => id}, store, _) when is_binary(id) do
    if Norn.Directory.store(id) == {:ok, Path.expand(store)},
      do: Runtime.command(id, "doctor"),
      else: {:error, :not_found}
  end

  defp dispatch(%{"op" => "doctor", "id" => nil}, _, _),
    do: Runtime.command(nil, "doctor")

  defp dispatch(%{"op" => "doctor"} = q, _, _) when not is_map_key(q, "id"),
    do: Runtime.command(nil, "doctor")

  defp dispatch(%{"op" => "list"}, store, _) do
    rows =
      for id <- Journal.list(store) do
        case Norn.info(id, history: :none) do
          %{} = s ->
            Map.take(s, [:id, :name, :active, :approval, :selection, :tools])

          _ ->
            case Norn.Archive.summary(store, id) do
              {:ok, s} ->
                %{
                  id: id,
                  name: s.name,
                  state: s.status
                }

              _ ->
                %{id: id, state: "unreadable"}
            end
        end
      end

    {:ok, rows}
  end

  defp dispatch(%{"options" => %{"ephemeral" => true}}, _, _),
    do: {:error, :service_requires_journal}

  defp dispatch(%{"op" => "new", "options" => opts}, store, _),
    do: Norn.Options.open(managed(opts), store)

  defp dispatch(%{"op" => "open", "id" => id, "options" => opts}, store, _) do
    with true <- Journal.exists?(store, id),
         {:error, :not_found} <- Norn.info(id, history: :none) do
      Norn.Options.open(managed(opts), store, id)
    else
      false -> {:error, :not_found}
      _ -> {:error, :close_session_first}
    end
  end

  defp dispatch(%{"id" => id} = q, store, emit) when is_binary(id) do
    with true <- Journal.exists?(store, id),
         :ok <- ensure_live(id, store) do
      action(q, id, emit)
    else
      false -> {:error, :not_found}
      error -> error
    end
  end

  defp dispatch(_, _, _), do: {:error, :invalid_request}

  defp history(store), do: Path.join(Path.dirname(store), "history")

  defp managed(opts) do
    opts
    |> Map.put_new("stream", true)
    |> Map.put(:managed_environment, true)
    |> Map.put(:reuse_workspace, true)
  end

  defp ensure_live(id, store) do
    case Norn.Directory.store(id) do
      {:error, :not_found} ->
        with {:ok, engine} <- Norn.Options.default_engine() do
          case Norn.recover(id, store: store, container_engine: engine) do
            {:ok, _} ->
              :ok

            {:error, {:already_started, _}} ->
              if Norn.Directory.store(id) == {:ok, Path.expand(store)},
                do: :ok,
                else: {:error, :not_found}

            error ->
              error
          end
        end

      {:ok, path} ->
        if path == Path.expand(store), do: :ok, else: {:error, :not_found}

      _ ->
        {:error, :not_found}
    end
  end

  defp action(%{"op" => "ask"} = q, id, emit) do
    with {:ok, _} <- Norn.attach(id, history: :none),
         {:ok, run} <- Runtime.command(id, "submit", q),
         do: watch(id, run, emit)
  end

  defp action(%{"op" => "subscribe"} = q, id, emit) do
    with {:ok, mode} <- Norn.Transcript.mode(q["history"]),
         {:ok, snapshot, ref} <- Norn.monitor(id, history: mode) do
      if q["activity"] == true, do: Norn.Directory.watch(id)
      emit.(%{type: "snapshot", info: Runtime.describe(snapshot)})
      follow(id, ref, emit)
    end
  end

  defp action(%{"op" => "watch"} = q, id, emit) do
    case Norn.attach(id, history: :none) do
      {:ok, %{active: %{id: run}, approval: approval}} ->
        if q["run"] && q["run"] != run do
          {:error, :stale_run}
        else
          if approval do
            emit.(wire(run, {:approval, approval.id, approval.name, approval.arguments}))
          end

          watch(id, run, emit)
        end

      {:ok, %{last: last}} ->
        last || {:ok, ""}

      err ->
        err
    end
  end

  defp action(%{"op" => op} = q, id, _), do: Runtime.command(id, op, q)

  defp wire(run, event), do: Map.put(Protocol.event(event), :run, run)

  defp follow(id, ref, emit) do
    receive do
      {:norn, ^id, nil, :closed} ->
        {:ok, true}

      {:norn, ^id, run, event} ->
        emit.(wire(run, event))
        follow(id, ref, emit)

      {:DOWN, ^ref, _, _, _} ->
        {:error, :interrupted}

      {:tcp_closed, _} ->
        {:error, :disconnected}

      {:tcp_error, _, _} ->
        {:error, :disconnected}

      {:tcp, _, _} ->
        {:error, :invalid_request}
    end
  end

  defp watch(id, run, emit) do
    receive do
      {:norn, ^id, ^run, {:finished, result}} ->
        result

      {:norn, ^id, ^run, event} ->
        emit.(wire(run, event))
        watch(id, run, emit)

      {:norn, ^id, nil, :closed} ->
        {:error, :session_closed}

      {:tcp_closed, _} ->
        {:error, :disconnected}

      {:tcp_error, _, _} ->
        {:error, :disconnected}

      {:tcp, _, _} ->
        {:error, :invalid_request}
    after
      2000 ->
        case Norn.info(id, history: :none) do
          %{active: %{id: ^run}} -> watch(id, run, emit)
          _ -> {:error, :interrupted}
        end
    end
  end
end
