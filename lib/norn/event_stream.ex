defmodule Norn.EventStream do
  @moduledoc false
  alias Norn.Client

  # One monitor and mailbox per enumeration. Demand crosses into the
  # caller's mailbox one item at a time. A stalled observer must never
  # block a session or silently lose events.
  @max_events 512
  @max_bytes 4 * 1024 * 1024

  def new(endpoint, id, opts) do
    opts = Keyword.validate!(opts, history: :none, activity: false)

    Stream.resource(
      fn ->
        owner = self()
        Task.Supervisor.async_nolink(Norn.Clients, fn -> observe(endpoint, id, opts, owner) end)
      end,
      &next/1,
      &close/1
    )
  end

  defp next(nil), do: {:halt, nil}

  defp next(%Task{pid: pid, ref: ref} = task) do
    send(pid, {:pull, self()})

    receive do
      {^pid, :item, item} ->
        {[item], task}

      {^ref, final} ->
        Process.demonitor(ref, [:flush])
        {[final], nil}

      {:DOWN, ^ref, _, _, _} ->
        {[{:error, :disconnected}], nil}
    end
  end

  defp close(nil), do: :ok

  defp close(task) do
    send(task.pid, :stop)
    Task.yield(task, 250) || Task.shutdown(task, :brutal_kill)
    :ok
  end

  defp observe(endpoint, id, opts, owner) do
    client = Process.monitor(owner)

    with {:ok, snapshot, handle} <- Client.subscribe(endpoint, id, opts) do
      try do
        receive do
          {:pull, ^owner} ->
            send(owner, {self(), :item, {:snapshot, snapshot}})

            loop(%{
              owner: owner,
              client: client,
              source: handle.ref,
              id: id,
              queue: :queue.new(),
              bytes: 0,
              count: 0,
              ready: false,
              ending: nil
            })

          :stop ->
            :closed

          {:DOWN, ^client, _, _, _} ->
            :closed
        end
      after
        Client.unsubscribe(handle)
      end
    end
  end

  defp loop(%{ending: final, count: 0}) when not is_nil(final), do: final

  defp loop(%{owner: owner, id: id, client: client, source: source} = s) do
    receive do
      :stop -> :closed
      {:DOWN, ^client, _, _, _} -> :closed
      {:pull, ^owner} -> pull(s)
      {:norn, ^id, nil, :closed} -> loop(%{s | ending: :closed})
      {:norn, ^id, run, event} -> offer(s, {:event, run, event})
      {^source, {:ok, _}} -> loop(%{s | ending: :closed})
      {^source, {:error, _} = error} -> loop(%{s | ending: error})
      {:DOWN, ^source, _, _, _} -> loop(%{s | ending: s.ending || {:error, :interrupted}})
    end
  end

  defp pull(%{count: 0} = s), do: loop(%{s | ready: true})

  defp pull(s) do
    {{:value, {item, size}}, queue} = :queue.out(s.queue)
    send(s.owner, {self(), :item, item})
    loop(%{s | queue: queue, bytes: s.bytes - size, count: s.count - 1})
  end

  defp offer(%{ready: true} = s, item) do
    send(s.owner, {self(), :item, item})
    loop(%{s | ready: false})
  end

  defp offer(s, item) do
    size = :erlang.external_size(item)

    if s.count >= @max_events or s.bytes + size > @max_bytes do
      {:error, :consumer_lag}
    else
      loop(%{
        s
        | count: s.count + 1,
          bytes: s.bytes + size,
          queue: :queue.in({item, size}, s.queue)
      })
    end
  end
end
