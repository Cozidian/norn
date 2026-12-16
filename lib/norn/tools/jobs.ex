defmodule Norn.Tools.Jobs do
  @moduledoc "Session-scoped background work. Each launch checks the exact command and timeout."

  def tools(kind) when kind in [:container, :podman] do
    [start | other] = tools()

    [
      %{
        start
        | name: "start_container_job",
          description:
            "Propose a background /bin/sh command in a separate network-disabled container with this workspace mounted read-write. Requires approval. Default five minutes, maximum thirty. Review with job_output.",
          schema:
            put_in(
              start.schema,
              ["properties", "command", "description"],
              "Exact shell command for review"
            )
      }
      | other
    ]
  end

  def tools do
    [
      %{
        name: "start_job",
        description:
          "Propose a long-running host Bash job in the workspace. Requires approval even for read-only commands. Returns a job ID. Default five minutes, maximum thirty. Review with job_output.",
        schema: %{
          "type" => "object",
          "properties" => %{
            "command" => %{"type" => "string", "description" => "Exact Bash command for review"},
            "timeout_ms" => %{"type" => "integer", "minimum" => 100, "maximum" => 1_800_000}
          },
          "required" => ["command"],
          "additionalProperties" => false
        }
      },
      %{
        name: "list_jobs",
        description: "List running and recent background jobs in this session without output.",
        fields: %{}
      },
      %{
        name: "job_output",
        description:
          "Inspect the latest 64 KiB of one job's combined output, status and exit code. Optionally wait for up to 10 seconds.",
        schema: %{
          "type" => "object",
          "properties" => %{
            "id" => %{"type" => "string"},
            "wait_ms" => %{"type" => "integer", "minimum" => 0, "maximum" => 10_000}
          },
          "required" => ["id"],
          "additionalProperties" => false
        }
      },
      %{
        name: "stop_job",
        description: "Ask to stop a running background job in this session.",
        fields: %{"id" => "Job ID from list_jobs"}
      }
    ]
  end

  def bind(config, session, run) do
    catalog =
      Map.new(config.catalog, fn
        {name, {mod, spec}}
        when mod in [__MODULE__, {__MODULE__, :container}, {__MODULE__, :podman}] ->
          {name, {{__MODULE__, {session, run}}, spec}}

        entry ->
          entry
      end)

    %{config | catalog: catalog}
  end

  def call(name, args, _, {session, run}) when name in ["start_job", "start_container_job"] do
    with {:ok, job} <- Norn.launch_job(session, run, args), do: {:ok, JSON.encode!(job)}
  end

  def call("list_jobs", _, _, {session, _}) do
    with {:ok, jobs} <- Norn.jobs(session), do: {:ok, JSON.encode!(jobs)}
  end

  def call("job_output", %{"id" => id} = args, _, {session, _}) do
    with {:ok, job} <- Norn.job(session, id, args["wait_ms"] || 0),
         do: {:ok, JSON.encode!(job)}
  end

  def call("stop_job", %{"id" => id}, _, {session, _}) do
    with :ok <- Norn.stop_job(session, id), do: {:ok, "Stopping #{id}"}
  end
end
