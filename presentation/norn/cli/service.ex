defmodule Norn.CLI.Service do
  @moduledoc "Start or reuse the same-user runtime without coupling it to a UI lifetime."
  alias Norn.{Journal, Server}

  def ensure do
    with :ok <- Journal.prepare(Journal.root()) do
      case Server.request(%{op: "status"}) do
        {:ok, status} ->
          {:ok, status}

        {:error, :runtime_unavailable} ->
          args =
            case Process.get(:norn_executable) do
              nil -> ["mix", "norn", "serve"]
              path -> [path, "serve"]
            end

          args = if setsid = System.find_executable("setsid"), do: [setsid | args], else: args
          log = Path.join(Journal.root(), "service.log")

          {_, 0} =
            System.cmd("sh", [
              "-c",
              ~S(log=$1; shift; nohup "$@" </dev/null >>"$log" 2>&1 &),
              "norn",
              log | args
            ])

          await_service(100, log)

        error ->
          error
      end
    end
  end

  defp await_service(0, log), do: {:error, "Runtime failed to start. See #{log}"}

  defp await_service(left, log) do
    case Server.request(%{op: "status"}) do
      {:ok, state} ->
        {:ok, state}

      _ ->
        Process.sleep(100)
        await_service(left - 1, log)
    end
  end
end
