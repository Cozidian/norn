defmodule Norn.Yggdrasil.Server do
  @moduledoc """
  A foreground, loopback-only viewer. A short-lived secret in the launch
  fragment authorizes this instance. The browser sends it only to the
  same origin via a custom header, never in an HTTP URL or cookie.
  """
  use GenServer
  alias Norn.Yggdrasil.{Assets, Bridge}

  @timeout 5000
  @max_request 96 * 1024
  @options [
    :binary,
    ip: {127, 0, 0, 1},
    active: false,
    packet: :http_bin,
    packet_size: 8192,
    backlog: 32,
    send_timeout: @timeout,
    send_timeout_close: true
  ]

  def start_link(bridge), do: GenServer.start_link(__MODULE__, {self(), bridge})
  def start(bridge), do: GenServer.start(__MODULE__, {self(), bridge})
  def url(server), do: GenServer.call(server, :url)

  @impl true
  def init({owner, bridge}) do
    with {:ok, listener} <- :gen_tcp.listen(0, @options) do
      {:ok, port} = :inet.port(listener)
      host = "127.0.0.1:#{port}"
      token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

      context = %{
        host: host,
        origin: "http://" <> host,
        token: token,
        bridge: bridge,
        streams: :atomics.new(1, [])
      }

      # A fixed number of acceptors bounds pending readers and command work.
      workers = for _ <- 1..8, do: spawn_link(fn -> accept(listener, context) end)

      {:ok,
       %{
         listener: listener,
         workers: workers,
         owner: Process.monitor(owner),
         url: context.origin <> "/#" <> token
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call(:url, _, state), do: {:reply, state.url, state}

  @impl true
  def handle_info({:DOWN, ref, _, _, _}, %{owner: ref} = state), do: {:stop, :normal, state}

  @impl true
  def format_status(%{state: state} = status), do: %{status | state: Map.delete(state, :url)}

  @impl true
  def terminate(_, s) do
    :gen_tcp.close(s.listener)
    for pid <- s.workers, do: Process.exit(pid, :shutdown)
    :ok
  end

  defp accept(listener, context) do
    case :gen_tcp.accept(listener) do
      {:ok, sock} ->
        handle(sock, context)
        accept(listener, context)

      {:error, :closed} ->
        :ok

      {:error, _} ->
        Process.sleep(100)
        accept(listener, context)
    end
  end

  defp handle(sock, context) do
    deadline = System.monotonic_time(:millisecond) + @timeout

    with {:ok, {:http_request, method, {:abs_path, path}, {1, 1}}} <- read(sock, 0, deadline),
         {:ok, headers} <- headers(sock, deadline, %{}, 48),
         true <-
           headers["host"] == context.host and not Map.has_key?(headers, "transfer-encoding") do
      route(sock, method, path, headers, context, deadline)
    else
      _ -> reply(sock, "400 Bad Request", "text/plain", "Invalid request")
    end
  rescue
    _ -> reply(sock, "400 Bad Request", "text/plain", "Invalid request")
  catch
    :exit, _ -> reply(sock, "503 Service Unavailable", "text/plain", "Service unavailable")
  after
    :gen_tcp.close(sock)
  end

  defp read(sock, n, deadline),
    do: :gen_tcp.recv(sock, n, max(0, deadline - System.monotonic_time(:millisecond)))

  defp headers(_, _, _, 0), do: :error

  defp headers(sock, deadline, acc, left) do
    case read(sock, 0, deadline) do
      {:ok, :http_eoh} ->
        {:ok, acc}

      {:ok, {:http_header, _, name, _, value}} ->
        key = name |> to_string() |> String.downcase(:ascii)

        if Map.has_key?(acc, key),
          do: :error,
          else: headers(sock, deadline, Map.put(acc, key, value), left - 1)

      _ ->
        :error
    end
  end

  defp route(sock, :GET, path, _, _, _) do
    case Assets.fetch(path) do
      {content_type, body} -> reply(sock, "200 OK", content_type, body)
      nil -> reply(sock, "404 Not Found", "text/plain", "Not found")
    end
  end

  defp route(sock, :POST, path, headers, context, deadline) when path in ["/api", "/events"] do
    token = headers["x-norn-token"] || ""

    with true <- headers["origin"] == context.origin,
         true <-
           byte_size(token) == byte_size(context.token) and
             :crypto.hash_equals(token, context.token),
         true <- headers["content-type"] == "application/json",
         {n, ""} when n in 1..@max_request <- Integer.parse(headers["content-length"] || ""),
         :ok <- :inet.setopts(sock, packet: :raw),
         {:ok, bytes} <- read(sock, n, deadline),
         {:ok, %{} = query} <- JSON.decode(bytes) do
      result =
        if path == "/events",
          do: Norn.Yggdrasil.Stream.open(sock, context, query),
          else: Bridge.request(context.bridge, query)

      case result do
        :ok when path == "/events" ->
          :ok

        {:ok, result} ->
          json(sock, "200 OK", %{ok: result})

        :ok ->
          json(sock, "200 OK", %{ok: true})

        {:error, reason} when reason == :memory_disabled ->
          json(sock, "403 Forbidden", %{error: reason})

        {:error, reason} ->
          json(sock, "409 Conflict", %{error: Norn.Protocol.error(reason)})
      end
    else
      _ -> json(sock, "403 Forbidden", %{error: "unauthorized"})
    end
  end

  defp route(sock, _, _, _, _, _),
    do: reply(sock, "405 Method Not Allowed", "text/plain", "Not allowed")

  defp json(sock, status, value), do: reply(sock, status, "application/json", JSON.encode!(value))

  defp reply(sock, status, mime, body) do
    :gen_tcp.send(sock, [
      "HTTP/1.1 ",
      status,
      "\r\nConnection: close\r\n",
      "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n",
      "X-Content-Type-Options: nosniff\r\nCross-Origin-Resource-Policy: same-origin\r\n",
      "Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; ",
      "img-src 'self' data:; connect-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'\r\n",
      "Content-Type: ",
      mime,
      "; charset=utf-8\r\nContent-Length: ",
      Integer.to_string(byte_size(body)),
      "\r\n\r\n",
      body
    ])
  end
end
