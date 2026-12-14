defmodule Norn.Worker do
  def run do
    :io.setopts(:standard_io, encoding: :latin1)
    reply(%{ready: true})

    IO.binstream(:stdio, :line)
    |> Enum.reduce_while(:ok, fn line, _ ->
      case JSON.decode!(line) do
        "stop" ->
          {:halt, :ok}

        [name, args] ->
          case execute(name, args) do
            {:ok, result} -> reply(%{ok: result})
            {:error, error} -> reply(%{error: to_string(error)})
          end

          {:cont, :ok}
      end
    end)
  end

  defp execute("run_command", %{"command" => command}) when is_binary(command) do
    # Bound the bytes captured in the BEAM as well as the command duration.
    script = ~S"""
    timeout -k 2 15 sh -c "$1" </dev/null 2>&1
    printf '\nexit status %s\n' "$?"
    """

    {output, _} = System.cmd("sh", ["-c", "(#{script}) | head -c 65536", "norn", command])
    if String.valid?(output), do: {:ok, output}, else: {:error, :not_text}
  end

  defp execute(name, args), do: Norn.Workspace.execute("/workspace", name, args)

  defp reply(data), do: IO.binwrite(:stdio, [JSON.encode!(data), "\n"])
end

Norn.Worker.run()
