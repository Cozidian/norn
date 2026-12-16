defmodule Norn.Tools.Host do
  @moduledoc """
  An explicit list of local executable paths. The session checks approval
  for the exact argv. Programs run as the current user.
  """
  @name "run_host_command"
  @max_output 65_536
  @timeout 15_000

  def configure(nil), do: {:ok, []}
  def configure([]), do: {:ok, []}

  def configure(programs) do
    with timeout when is_binary(timeout) <- System.find_executable("timeout"),
         {:ok, paths} <- resolve(List.wrap(programs)) do
      {:ok, [{__MODULE__, {timeout, paths}}]}
    else
      nil -> {:error, :timeout_program_required}
      err -> err
    end
  end

  defp resolve(programs) do
    Enum.reduce_while(programs, {:ok, []}, fn name, {:ok, paths} ->
      with true <-
             is_binary(name) and (Path.type(name) == :absolute or Path.basename(name) == name),
           path when is_binary(path) <- System.find_executable(name),
           true <- Path.type(path) == :absolute do
        {:cont, {:ok, Enum.uniq([path | paths])}}
      else
        _ -> {:halt, {:error, {:unknown_host_program, name}}}
      end
    end)
  end

  def tools({_, programs}) do
    [
      %{
        name: @name,
        description:
          "Propose one host executable and its exact argument list for approval. No shell expansion. Verify changes separately.",
        schema: %{
          "type" => "object",
          "properties" => %{
            "program" => %{"type" => "string", "enum" => programs},
            "arguments" => %{"type" => "array", "items" => %{"type" => "string"}}
          },
          "required" => ["program", "arguments"],
          "additionalProperties" => false
        }
      }
    ]
  end

  def policy(@name, :allow), do: :ask
  def policy(_, action), do: action

  def call(@name, %{"program" => program, "arguments" => argv}, env, {timeout, paths}) do
    cond do
      env && Norn.Environment.info(env).backend != :local ->
        {:error, :host_unavailable_in_container}

      program not in paths ->
        {:error, :unapproved_program}

      length(argv) > 128 or Enum.any?(argv, &String.contains?(&1, <<0>>)) or
          byte_size(JSON.encode!(argv)) > 16_384 ->
        {:error, :invalid_arguments}

      true ->
        run(timeout, program, argv, System.user_home!())
    end
  end

  def run(timeout, program, args, dir) do
    env = [{~c"BASH_ENV", false}, {~c"ENV", false} | Norn.Auth.scrub_env()]

    case capture(timeout, program, args, dir, env) do
      {:ok, text} -> {:ok, text <> "\nexit status 0"}
      error -> error
    end
  end

  @doc false
  def capture(timeout, program, args, dir, env, limit \\ @max_output) do
    port =
      Port.open({:spawn_executable, timeout}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :use_stdio,
        cd: dir,
        env: env,
        args: ["--kill-after=1s", "#{div(@timeout, 1000)}s", program | args]
      ])

    try do
      collect(port, "", System.monotonic_time(:millisecond) + @timeout + 2000, limit)
    after
      if Port.info(port), do: Port.close(port)
    end
  rescue
    _ in [ArgumentError, ErlangError] -> {:error, :host_command_failed}
  end

  defp collect(port, buffer, deadline, limit) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, bytes}} ->
        take = min(byte_size(bytes), limit + 1 - byte_size(buffer))
        collect(port, buffer <> binary_part(bytes, 0, take), deadline, limit)

      {^port, {:exit_status, code}} ->
        output =
          if byte_size(buffer) > limit,
            do: binary_part(buffer, 0, limit) <> "\n[output clipped]",
            else: buffer

        text = if String.valid?(output), do: output, else: "[non-text output]"

        case code do
          0 -> {:ok, text}
          124 -> {:error, :host_timeout}
          n -> {:error, "exit status #{n}\n" <> text}
        end
    after
      remaining -> {:error, :host_timeout}
    end
  end
end
