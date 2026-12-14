defmodule Norn.TUI.Jobs do
  @moduledoc false
  alias Norn.{Client, ProviderCLI}
  alias Norn.TUI.Menu

  def running?(job), do: job.status in ["running", "stopping"]

  def run(s, command) do
    name = if s.backend == "podman", do: "start_container_job", else: "start_job"
    args = %{"name" => name, "arguments" => %{"command" => command}}

    cond do
      s.grants[name] not in [:ask, "ask"] ->
        fail(s, "Background jobs require shell access in Agent or Isolated mode.")

      s.run ->
        fail(s, "Finish this turn before starting a job.")

      true ->
        case Client.command(s.endpoint, s.id, "invoke", args) do
          {:ok, run} ->
            %{s | run: run, action: name, draft: {"", ""}, commands: 0, notice: nil}

          {:error, reason} ->
            fail(s, reason)
        end
    end
  end

  def list(s) do
    case Client.command(s.endpoint, s.id, "jobs") do
      {:ok, []} ->
        %{s | menu: nil, jobs: [], notice: "No jobs. Use /run COMMAND in Agent or Isolated mode."}

      {:ok, jobs} ->
        %{s | menu: menu(jobs), jobs: jobs, notice: nil, scroll: 0}

      {:error, reason} ->
        fail(s, reason)
    end
  end

  defp menu(jobs) do
    rows = for job <- jobs, do: {job.id, "#{job.status} · #{job.command}"}
    Menu.new(:jobs, "Background jobs", rows)
  end

  def open(s, id) do
    case Client.command(s.endpoint, s.id, "job", %{"job" => id}) do
      {:ok, job} ->
        menu = Menu.new({:job, id}, "Background job", []) |> Map.put(:detail, job)
        %{s | menu: menu, notice: nil}

      {:error, reason} when reason in [:job_finishing, "job_finishing"] ->
        s

      {:error, reason} ->
        fail(s, reason)
    end
  end

  def refresh(%{menu: %{kind: {:job, id}, detail: job}} = s) do
    if running?(job) && s.scroll == 0, do: open(s, id), else: s
  end

  def refresh(s), do: s

  def key(s, _, key) when key in [:escape, :left, :interrupt], do: list(s)
  def key(s, id, "r"), do: open(%{s | scroll: 0}, id)

  def key(%{menu: %{detail: %{status: "running"}}} = s, id, "x"),
    do: %{
      s
      | menu:
          Menu.new({:stop_job, id}, "Stop this background job?", [
            {"Keep", "Continue running"},
            {"Stop", s.menu.detail.command}
          ])
    }

  def key(s, _, _), do: s

  def stop(s, id) do
    case Client.command(s.endpoint, s.id, "stop_job", %{"job" => id}) do
      :ok -> open(s, id)
      {:error, reason} -> fail(s, reason)
    end
  end

  def event(s, job) do
    jobs = [job | Enum.reject(s.jobs, &(&1.id == job.id))]
    {active, finished} = Enum.split_with(jobs, &running?/1)
    jobs = active ++ Enum.take(finished, 16)
    count = if job.status == "running" and job.run == s.run, do: s.commands + 1, else: s.commands
    label = "Job #{job.status} · #{job.id} · /jobs"
    style = if job.status in ["failed", "timed_out", "interrupted"], do: :error, else: :event
    s = %{s | jobs: jobs, commands: count, log: [{style, label} | s.log]}

    case s.menu do
      %{kind: {:job, key}} when key == job.id ->
        open(s, key)

      %{kind: :jobs} = current ->
        selected = Enum.at(current.rows, current.at)
        m = Menu.filter(menu(jobs), current.query)
        at = Enum.find_index(m.rows, &(selected && elem(&1, 0) == elem(selected, 0))) || 0
        %{s | menu: %{m | at: at}}

      _ ->
        s
    end
  end

  defp fail(s, reason), do: %{s | menu: nil, notice: ProviderCLI.error(reason)}
end
