defmodule Norn.Tools.Host do
  @moduledoc """
  An explicit list of local executable paths. The session always asks for a
  fresh decision on the exact argv. Programs run as the current user.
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
          "Propose one host executable and its exact argument list for human approval. No shell expansion. Verify changes separately. Every invocation needs a fresh approval.",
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

  def approval(@name, args, key) do
    "HOST command as your user in your home directory\n" <>
      inspect(args,
        limit: :infinity,
        printable_limit: :infinity,
        pretty: false,
        charlists: :as_lists
      ) <>
      "\nType allow #{key} to approve once, or press Enter to deny. "
  end

  def approval("bash", %{"command" => command}, key) do
    "HOST Bash · your user, starting in the workspace. Can access files outside it.\n" <>
      inspect(command, printable_limit: :infinity) <>
      "\nType allow #{key} to run once. Empty Enter denies. "
  end

  def approval("create_environment", args, _) do
    "Copy workspace files (including uncommitted files) to a private temporary directory for #{inspect(args["name"])}? [y/N] "
  end

  def approval(name, args, _) when name in ["memory_write", "memory_forget"] do
    "Persistent #{name}  #{inspect(args, printable_limit: :infinity)} [y/N] "
  end

  def approval(name, args, _) when name in ["replace_text", "apply_patch", "create_file"] do
    "Review workspace change\n" <>
      Norn.TUI.Input.clean(Norn.Feedback.change(name, args)) <> "\nApply change? [y/N] "
  end

  def approval(name, args, _key),
    do: "Allow #{name} #{inspect(args, printable_limit: :infinity, limit: :infinity)}? [y/N] "

  def decision(name, key, input) when name in [@name, "bash"],
    do: if(input == "allow " <> key, do: :allow, else: :deny)

  def decision(_, _, input), do: if(input in ["Y", "y"], do: :allow, else: :deny)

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
    port =
      Port.open({:spawn_executable, timeout}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        :use_stdio,
        cd: dir,
        env: [{~c"BASH_ENV", false}, {~c"ENV", false} | Norn.Auth.scrub_env()],
        args: ["--kill-after=1s", "#{div(@timeout, 1000)}s", program | args]
      ])

    try do
      collect(port, "", System.monotonic_time(:millisecond) + @timeout + 2000)
    after
      if Port.info(port), do: Port.close(port)
    end
  rescue
    _ in [ArgumentError, ErlangError] -> {:error, :host_command_failed}
  end

  defp collect(port, buffer, deadline) do
    remaining = max(0, deadline - System.monotonic_time(:millisecond))

    receive do
      {^port, {:data, bytes}} ->
        take = min(byte_size(bytes), @max_output + 1 - byte_size(buffer))
        collect(port, buffer <> binary_part(bytes, 0, take), deadline)

      {^port, {:exit_status, code}} ->
        output =
          if byte_size(buffer) > @max_output,
            do: binary_part(buffer, 0, @max_output) <> "\n[output clipped]",
            else: buffer

        text = if String.valid?(output), do: output, else: "[non-text output]"

        case code do
          0 -> {:ok, text <> "\nexit status 0"}
          124 -> {:error, :host_timeout}
          n -> {:error, "exit status #{n}\n" <> text}
        end
    after
      remaining -> {:error, :host_timeout}
    end
  end
end
