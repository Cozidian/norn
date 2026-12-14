defmodule Norn.Team do
  @moduledoc """
  Bounded dependency graphs of supervised sessions. Jobs receive only the
  outputs they explicitly depend on. Ready siblings may execute in parallel.
  """

  def plan(%{"jobs" => jobs} = plan) when is_list(jobs) do
    flags = plan["options"] || %{}

    with {:ok, flags} <- Norn.Options.config(flags),
         {:ok, opts, owned} <- Norn.Options.build(flags, nil) do
      try do
        jobs =
          for j <- jobs do
            overrides =
              for key <- [:system, :provider, :model], value = j[to_string(key)], do: {key, value}

            %{
              id: j["id"],
              prompt: j["prompt"],
              depends_on: j["depends_on"] || [],
              options: Keyword.merge(opts, overrides)
            }
          end

        run(jobs,
          max_concurrency: Map.get(plan, "max_concurrency", 3),
          timeout: Map.get(plan, "timeout_ms", :infinity)
        )
      after
        if owned, do: Norn.close_environment(owned)
      end
    end
  rescue
    _ -> {:error, :invalid_plan}
  end

  def plan(_), do: {:error, :invalid_plan}

  @doc "Run the graph and wait for all results. The group stops at the first failure."
  def run(jobs, opts \\ []) do
    with {:ok, task} <- async(jobs, opts) do
      case Task.yield(task, :infinity) do
        {:ok, result} -> result
        {:exit, _} -> {:error, :coordinator_stopped}
      end
    end
  end

  @doc """
  Validate the graph and start a supervised coordinator. Returns {:ok, task}
  for Task.await/2. The coordinator monitors its caller and owns each worker
  session. Set :max_concurrency (1..8), :timeout (overall milliseconds) and
  :notify (a pid receiving {:norn_team, task_pid, event} progress messages).
  """
  def async(jobs, opts \\ []) do
    with {:ok, jobs, settings} <- validate(jobs, opts) do
      owner = self()

      task =
        Task.Supervisor.async_nolink(Norn.Runs, fn ->
          Norn.Team.Coordinator.run(owner, jobs, settings)
        end)

      {:ok, task}
    end
  end

  @doc "Stop outstanding jobs. Await the task to observe completion and cleanup."
  def cancel(%Task{owner: owner, pid: pid}) when owner == self() and is_pid(pid) do
    send(pid, {:cancel_team, owner})
    :ok
  end

  def cancel(_), do: {:error, :not_owner}

  defp validate(jobs, opts) when is_list(jobs) and length(jobs) in 1..32 do
    opts = Keyword.validate!(opts, [:notify, max_concurrency: 3, timeout: :infinity])
    jobs = Enum.map(jobs, &Map.put_new(&1, :depends_on, []))
    ids = Enum.map(jobs, & &1.id)

    valid =
      opts[:max_concurrency] in 1..8 and Enum.uniq(ids) == ids and
        (opts[:timeout] == :infinity or opts[:timeout] in 1..4_294_967_295) and
        (is_nil(opts[:notify]) or is_pid(opts[:notify])) and
        Enum.all?(jobs, fn j ->
          is_binary(j.id) and j.id != "" and is_binary(j.prompt) and Keyword.keyword?(j.options) and
            is_list(j.depends_on) and Enum.all?(j.depends_on, &(&1 in ids))
        end) and acyclic?(jobs, []) and
        Enum.all?(jobs, &(Norn.validate_worker(&1.options) == :ok))

    if valid, do: {:ok, jobs, Map.new(opts)}, else: {:error, :invalid_plan}
  rescue
    _ -> {:error, :invalid_plan}
  catch
    :exit, _ -> {:error, :invalid_plan}
  end

  defp validate(_, _), do: {:error, :invalid_plan}

  # Validate every dependency before any job gets a chance to act.
  defp acyclic?([], _), do: true

  defp acyclic?(jobs, done) do
    {ready, rest} = Enum.split_with(jobs, fn j -> Enum.all?(j.depends_on, &(&1 in done)) end)
    ready != [] and acyclic?(rest, done ++ Enum.map(ready, & &1.id))
  end

  def one(opts, prompt) do
    with {:ok, id} <- Norn.session(Keyword.put(opts, :owner, self())) do
      try do
        Norn.prompt(id, prompt)
      after
        Norn.close(id)
      end
    end
  end
end

defmodule Norn.Tools.Delegate do
  @moduledoc "Explicit delegation to a fresh tool-free child with only the requested message."
  def tools(_opts),
    do: [
      %{
        name: "delegate",
        description:
          "Ask an independent assistant for advice. It sees only this message and has no tools.",
        fields: %{"message" => "Self-contained task"}
      }
    ]

  def call("delegate", %{"message" => message}, _, opts), do: Norn.Team.one(opts, message)
end
