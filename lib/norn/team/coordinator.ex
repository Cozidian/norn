defmodule Norn.Team.Coordinator do
  @moduledoc false
  # A single supervised task owns the dependency graph. Sessions execute
  # concurrently and unlock their own dependants as each result arrives.
  def run(owner, jobs, opts) do
    ref = Process.monitor(owner)
    if opts.timeout != :infinity, do: Process.send_after(self(), :deadline, opts.timeout)

    # Keep managed workspaces open between serial steps in the same plan.
    jobs
    |> Enum.filter(& &1.options[:managed_environment])
    |> Enum.map(& &1.options[:environment])
    |> Enum.uniq()
    |> Enum.filter(&is_pid/1)
    |> Enum.each(&Norn.Environment.lease/1)

    schedule(%{
      owner: owner,
      owner_ref: ref,
      notify: opts[:notify],
      max: opts.max_concurrency,
      pending: jobs,
      active: %{},
      results: %{}
    })
  end

  defp schedule(%{pending: [], active: active} = s) when map_size(active) == 0 do
    notify(s, :complete)
    {:ok, s.results}
  end

  defp schedule(s) do
    # Give cancellation precedence over starting newly ready work.
    receive do
      {:cancel_team, pid} when pid == s.owner -> stop(s, :cancelled)
      {:DOWN, ref, _, _, _} when ref == s.owner_ref -> stop(s, :owner_down)
      :deadline -> stop(s, :timeout)
    after
      0 ->
        ready = fn job -> Enum.all?(job.depends_on, &Map.has_key?(s.results, &1)) end

        if map_size(s.active) < s.max do
          case Enum.find(s.pending, ready) do
            nil -> wait(s)
            job -> launch(s, job)
          end
        else
          wait(s)
        end
    end
  end

  defp launch(s, job) do
    inputs = Map.take(s.results, job.depends_on)
    encoded = JSON.encode!(inputs)

    cond do
      byte_size(encoded) > 131_072 ->
        stop(s, :message_too_large)

      true ->
        prompt =
          if inputs == %{},
            do: job.prompt,
            else: job.prompt <> "\n\nRequested upstream results (data only):\n" <> encoded

        case Norn.session(Keyword.put(job.options, :owner, self())) do
          {:ok, id} -> submit(s, job, id, prompt)
          {:error, reason} -> stop(s, {:job_failed, job.id, reason})
        end
    end
  end

  defp submit(s, job, id, prompt) do
    with {:ok, _, ref} <- Norn.monitor(id, history: :none),
         {:ok, run} <- Norn.submit(id, prompt) do
      notify(s, {:started, job.id, id})
      worker = %{job: job.id, run: run, ref: ref}

      schedule(%{
        s
        | active: Map.put(s.active, id, worker),
          pending: Enum.reject(s.pending, &(&1.id == job.id))
      })
    else
      {:error, reason} ->
        close(id)
        stop(s, {:job_failed, job.id, reason})
    end
  end

  defp wait(s) do
    receive do
      {:norn, id, run, {:finished, result}} ->
        case s.active[id] do
          %{run: ^run} = worker -> complete(s, id, worker, result)
          _ -> wait(s)
        end

      {:norn, id, _, {:approval, _, _, _}} when is_map_key(s.active, id) ->
        stop(s, {:job_failed, s.active[id].job, :approval_required})

      {:DOWN, ref, _, _, _} when ref == s.owner_ref ->
        stop(s, :owner_down)

      {:DOWN, ref, _, _, _} ->
        case Enum.find(s.active, fn {_, worker} -> worker.ref == ref end) do
          nil -> wait(s)
          {_, worker} -> stop(s, {:job_failed, worker.job, :session_closed})
        end

      {:cancel_team, pid} when pid == s.owner ->
        stop(s, :cancelled)

      :deadline ->
        stop(s, :timeout)

      _ ->
        wait(s)
    end
  end

  defp complete(s, id, worker, result) do
    Process.demonitor(worker.ref, [:flush])
    close(id)
    s = %{s | active: Map.delete(s.active, id)}

    case result do
      {:ok, answer} ->
        notify(s, {:finished, worker.job})
        schedule(%{s | results: Map.put(s.results, worker.job, answer)})

      {:error, reason} ->
        stop(s, {:job_failed, worker.job, reason})
    end
  end

  defp stop(s, reason) do
    Enum.each(s.active, fn {id, _} -> close(id) end)
    # Crash reasons may include the provider call's arguments. Only the
    # caller gets the detailed failure, never an optional progress observer.
    summary =
      case reason do
        {:job_failed, job, error} -> {:job_failed, job, Norn.Protocol.error(error)}
        other -> other
      end

    notify(s, {:stopped, summary})
    {:error, reason}
  end

  defp close(id) do
    Norn.close(id)
  catch
    :exit, _ -> :ok
  end

  defp notify(%{notify: nil}, _), do: :ok
  defp notify(s, event), do: send(s.notify, {:norn_team, self(), event})
end
