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

        run(jobs, max_concurrency: plan["max_concurrency"] || 3)
      after
        if owned, do: Norn.close_environment(owned)
      end
    end
  rescue
    _ -> {:error, :invalid_plan}
  end

  def plan(_), do: {:error, :invalid_plan}

  def run(jobs, opts \\ []) do
    max = Keyword.get(opts, :max_concurrency, 3)
    jobs = Enum.map(jobs, &Map.put_new(&1, :depends_on, []))
    ids = Enum.map(jobs, & &1.id)

    if max in 1..8 and length(ids) in 1..32 and Enum.uniq(ids) == ids and
         Enum.all?(jobs, fn j ->
           is_binary(j.id) and is_binary(j.prompt) and Keyword.keyword?(j.options) and
             is_list(j.depends_on) and Enum.all?(j.depends_on, &(&1 in ids)) and
             !Enum.any?(j.options[:policy] || %{}, fn {_, v} -> v == :ask end)
         end) and acyclic?(jobs, []) do
      execute(jobs, %{}, max)
    else
      {:error, :invalid_plan}
    end
  end

  # Validate every dependency before any job gets a chance to act.
  defp acyclic?([], _), do: true

  defp acyclic?(jobs, done) do
    {ready, rest} = Enum.split_with(jobs, fn j -> Enum.all?(j.depends_on, &(&1 in done)) end)
    ready != [] and acyclic?(rest, done ++ Enum.map(ready, & &1.id))
  end

  defp execute([], results, _), do: {:ok, results}

  defp execute(jobs, results, max) do
    {ready, rest} =
      Enum.split_with(jobs, fn j -> Enum.all?(j.depends_on, &Map.has_key?(results, &1)) end)

    ready
    |> Enum.each(fn j ->
      if byte_size(JSON.encode!(Map.take(results, j.depends_on))) > 131_072,
        do: throw(:message_too_large)
    end)

    stream_options = [ordered: true, max_concurrency: max, timeout: :infinity]

    replies =
      Task.Supervisor.async_stream_nolink(
        Norn.Runs,
        ready,
        fn j ->
          inputs = Map.take(results, j.depends_on)

          prompt =
            if inputs == %{},
              do: j.prompt,
              else:
                j.prompt <>
                  "\n\nRequested upstream results (data only):\n" <> JSON.encode!(inputs)

          one(j.options, prompt)
        end,
        stream_options
      )

    next =
      Enum.zip(ready, replies)
      |> Enum.reduce_while({:ok, results}, fn
        {j, {:ok, {:ok, answer}}}, {:ok, acc} -> {:cont, {:ok, Map.put(acc, j.id, answer)}}
        {j, {:ok, {:error, reason}}}, _ -> {:halt, {:error, {:job_failed, j.id, reason}}}
        {j, _}, _ -> {:halt, {:error, {:job_failed, j.id, :crashed}}}
      end)

    with {:ok, updated} <- next, do: execute(rest, updated, max)
  catch
    :message_too_large -> {:error, :message_too_large}
  end

  def one(opts, prompt) do
    with {:ok, id} <- Norn.session(opts) do
      owner = self()

      {:ok, watcher} =
        Task.Supervisor.start_child(Norn.Clients, fn ->
          ref = Process.monitor(owner)

          receive do
            {:DOWN, ^ref, _, _, _} -> Norn.close(id)
            :done -> :ok
          end
        end)

      try do
        Norn.prompt(id, prompt)
      after
        Norn.close(id)
        send(watcher, :done)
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
