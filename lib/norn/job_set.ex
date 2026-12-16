defmodule Norn.JobSet do
  @moduledoc false
  alias Norn.{Job, Journal}
  @max_active 4
  @max_recent 16
  @fields ~w(id run command status backend started_at timeout_ms duration_ms bytes clipped exit_code)a

  def prepare(jobs, env, run, name, %{"command" => command} = args) do
    timeout = Map.get(args, "timeout_ms", 300_000)
    id = Journal.id()

    with true <-
           Norn.Tools.Bash.valid?(command) && is_integer(timeout) && timeout in 100..1_800_000,
         true <- is_pid(env),
         %{backend: backend, root: root} <- Norn.Environment.info(env),
         python when is_binary(python) <- System.find_executable("python3"),
         {:ok, argv, container} <- command(name, backend, root, command, id, timeout) do
      if Enum.count(jobs, &is_pid(&1.pid)) >= @max_active do
        {:error, :job_limit}
      else
        meta = %{
          id: id,
          run: run,
          command: command,
          status: "running",
          backend: to_string(backend),
          started_at: System.system_time(:millisecond),
          timeout_ms: timeout,
          duration_ms: 0,
          bytes: 0,
          clipped: false,
          exit_code: nil
        }

        {:ok,
         %{
           meta: meta,
           root: root,
           python: python,
           owner: self(),
           argv: [container | argv]
         }}
      end
    else
      false -> {:error, :invalid_command}
      nil -> {:error, :job_unavailable}
      {:error, _} = error -> error
      _ -> {:error, :host_unavailable_in_container}
    end
  end

  defp command("start_job", :local, _, command, _, _) do
    with bash when is_binary(bash) <- System.find_executable("bash"),
         do: {:ok, [bash, "--noprofile", "--norc", "-c", command], "-"}
  end

  defp command("start_container_job", backend, root, command, id, timeout)
       when backend in [:podman, :docker],
       do: Norn.Environment.Container.job(backend, root, command, id, timeout)

  defp command(_, _, _, _, _, _), do: {:error, :backend_mismatch}

  def launch(jobs, spec) do
    case Job.launch(spec) do
      {:ok, pid} ->
        entry = %{pid: pid, ref: Process.monitor(pid), meta: spec.meta}
        {:ok, [entry | jobs]}

      {:error, _} ->
        failed = %{spec.meta | status: "failed"}
        {:error, failed, store(jobs, failed)}
    end
  end

  def running?(jobs), do: Enum.any?(jobs, &is_pid(&1.pid))
  def list(jobs), do: Enum.map(jobs, &summary(&1.meta))
  def summary(job), do: Map.take(job, @fields)
  defp find(jobs, id), do: Enum.find(jobs, &(&1.meta.id == id))

  def pid(jobs, id) do
    entry = find(jobs, id)
    entry && entry.pid
  end

  def get(jobs, id) do
    case find(jobs, id) do
      nil -> {:error, :unknown_job}
      %{pid: nil, meta: job} -> {:ok, job}
      %{pid: pid} -> {:ok, Job.read(pid)}
    end
  catch
    :exit, _ -> {:error, :job_finishing}
  end

  def stop(jobs, id) do
    case find(jobs, id) do
      nil ->
        {:error, :unknown_job}

      %{pid: nil} ->
        {:error, :job_finished}

      %{pid: pid} ->
        Job.stop(pid)

        {:ok,
         Enum.map(jobs, fn
           %{pid: ^pid} = entry -> put_in(entry.meta.status, "stopping")
           entry -> entry
         end)}
    end
  end

  def complete(jobs, pid, result) do
    case find(jobs, result.id) do
      %{pid: ^pid, ref: ref} when is_reference(ref) ->
        Process.demonitor(ref, [:flush])
        send(pid, :retire)
        {:ok, store(jobs, result)}

      _ ->
        :stale
    end
  end

  def down(jobs, ref) do
    case Enum.find(jobs, &(&1.ref == ref)) do
      nil ->
        :stale

      %{meta: meta} ->
        interrupted = %{meta | status: "interrupted"}
        {:ok, interrupted, store(jobs, interrupted)}
    end
  end

  def restore(jobs, data) do
    job = Map.new(@fields, fn key -> {key, data[to_string(key)]} end)
    job = if job.status in ["running", "stopping"], do: %{job | status: "interrupted"}, else: job
    store(jobs, job)
  end

  defp store(jobs, result) do
    {active, recent} =
      Enum.split_with(Enum.reject(jobs, &(&1.meta.id == result.id)), &is_pid(&1.pid))

    active ++ [%{pid: nil, ref: nil, meta: result} | Enum.take(recent, @max_recent - 1)]
  end
end
