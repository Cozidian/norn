defmodule Norn.Job do
  @moduledoc false
  use GenServer, restart: :temporary
  @external_resource Path.expand("../../priv/job.py", __DIR__)
  @script File.read!(@external_resource)
  @max_bytes 65_536

  def launch(spec), do: DynamicSupervisor.start_child(Norn.Jobs, {__MODULE__, spec})
  def start_link(spec), do: GenServer.start_link(__MODULE__, spec)
  def stop(pid), do: GenServer.cast(pid, :stop)
  def read(pid), do: GenServer.call(pid, :read, 2000)

  @impl true
  def init(%{meta: meta, owner: owner, root: root, python: python, argv: argv}) do
    monitor = Process.monitor(owner)

    port =
      Port.open({:spawn_executable, python}, [
        :binary,
        :exit_status,
        {:packet, 4},
        cd: root,
        env: [{~c"BASH_ENV", false}, {~c"ENV", false} | Norn.Auth.scrub_env()],
        args: ["-I", "-S", "-u", "-c", @script | argv]
      ])

    Process.send_after(self(), :timeout, meta.timeout_ms)

    {:ok,
     %{
       owner: owner,
       monitor: monitor,
       meta: meta,
       port: port,
       output: "",
       start: System.monotonic_time(:millisecond),
       stopping: nil
     }}
  rescue
    _ in [ArgumentError, ErlangError] -> {:stop, :job_unavailable}
  end

  @impl true
  def handle_call(:read, _, %{final: result} = s), do: {:reply, result, s}
  def handle_call(:read, _, s), do: {:reply, snapshot(s), s}

  @impl true
  def handle_cast(:stop, %{final: _} = s), do: {:noreply, s}
  def handle_cast(:stop, s), do: {:noreply, halt(s, "cancelled")}

  @impl true
  def handle_info({:DOWN, ref, _, _, _}, %{monitor: ref} = s), do: {:stop, :normal, s}
  def handle_info(:retire, %{final: _} = s), do: {:stop, :normal, s}
  def handle_info(_, %{final: _} = s), do: {:noreply, s}

  def handle_info({port, {:data, data}}, %{port: port} = s) do
    # Retain only the tail, even for unbounded or non-text output. Acknowledge
    # exactly one block, so a noisy command cannot grow a BEAM mailbox.
    combined = s.output <> data
    size = min(byte_size(combined), @max_bytes)
    output = binary_part(combined, byte_size(combined) - size, size)
    ack(port, "+")
    meta = %{s.meta | bytes: s.meta.bytes + byte_size(data)}
    {:noreply, %{s | output: output, meta: meta}}
  end

  def handle_info({port, {:exit_status, code}}, %{port: port} = s) do
    status = s.stopping || if(code == 0, do: "completed", else: "failed")
    result = %{snapshot(s) | status: status, exit_code: unless(s.stopping, do: code)}
    complete(s, result)
  end

  def handle_info(:timeout, s), do: {:noreply, halt(s, "timed_out")}

  def handle_info(:shutdown_timeout, s) do
    complete(s, %{snapshot(s) | status: "interrupted"})
  end

  def handle_info(_, s), do: {:noreply, s}

  # Keep serving reads until the session has the final tail. A client
  # waiting for DOWN can then retrieve the result directly from the session.
  defp complete(s, result) do
    send(s.owner, {:job_finished, self(), result})
    {:noreply, Map.put(s, :final, result)}
  end

  defp halt(%{stopping: nil} = s, reason) do
    ack(s.port, "-")
    Process.send_after(self(), :shutdown_timeout, 3000)
    %{s | stopping: reason}
  end

  defp halt(s, _), do: s

  defp ack(port, flag) do
    Port.command(port, flag)
  rescue
    ArgumentError -> false
  end

  defp snapshot(s) do
    Map.merge(s.meta, %{
      duration_ms: System.monotonic_time(:millisecond) - s.start,
      status: if(s.stopping, do: "stopping", else: "running"),
      output: String.replace_invalid(s.output, "?"),
      clipped: s.meta.bytes > @max_bytes
    })
  end
end
