defmodule Norn.CLI do
  @moduledoc "Norn command-line client and runtime entry point."
  alias Norn.{Options, Journal, Server, ProviderCLI}

  @help """
  norn [tui] [--provider NAME] [--workspace DIR] [--write] [--approve]
  norn --version
  norn tui --session ID
  norn yggdrasil [--no-open] [--demo]   Start the service and open the control center
  norn graph
  norn doctor [--service | --session ID] [--json]
  norn resume [ID] | session rename ID NAME
  norn submit [--provider NAME --model ID] [--workspace DIR] PROMPT   Run in the background
  norn ask [PROMPT] [--provider NAME --model ID] [--stream] [--image FILE]
  norn chat [--plain] [--profile NAME] [--workspace DIR] [--write] [--podman | --docker] [--shell]
  norn start | serve | status | stop
  norn session new [--name NAME] [--share ID] [--workspace DIR]
  norn sessions | session attach ID | session info ID [--recent] | session close ID
  norn transcript ID [BEFORE] | context ID
  norn events ID
  norn session open ID [--workspace DIR] [--write]
  norn session branch ID [--turn N] | session fork ID DIR [--podman | --docker]
  norn handoff ID PROVIDER MODEL [--turn N]
  norn session diff ID | session merge ID FILE ...
  norn ask --session ID [--skill NAME] [--file PATH] [PROMPT] | submit --session ID [PROMPT]
  norn enqueue --session ID [PROMPT] | steer --session ID [--run-id RUN] [TEXT]
  norn queue ID [pause|resume|clear|remove ITEM]
  norn jobs ID | job start ID 'COMMAND' | job show ID JOB | job stop ID JOB
  norn tool ID NAME JSON
  norn changes ID [EDIT_ID] | undo ID EDIT_ID
  norn proposal ID REQUEST_ID
  norn watch ID | cancel ID | allow ID REQUEST | deny ID REQUEST | always ID REQUEST | grant ID REQUEST
  norn approvals ID auto|ask|reset
  norn logs ID [--follow] | stats ID | history [ID] | tools [--mcp SERVER.json]
  norn history prune --days N [--apply]   Preview closed local journals older than N days
  norn team PLAN.json
  norn memory [list | put SCOPE KEY TEXT | forget SCOPE KEY] [--workspace DIR]
  norn skills [list | match PROMPT] [--project-skills] [--workspace DIR]
  Options: --mode chat|read|agent|isolated --memory
           --container-engine docker|podman   Engine preference for Isolated mode
           --skill NAME_OR_FILE --no-skills --project-skills --host-command PROGRAM
           --instructions --delegate --policy JSON --documents
           --auto (default, review risky actions) | --no-auto or --approve (ask every time)
           Auto reviews bounded Agent proposals with the current model (extra tokens)
           --reviewer current|PROVIDER/MODEL|off  --review-mode observe|enforce  --review-timeout MS
           --max-tokens N --max-cost USD --max-steps N --context-bytes N
           --idle-timeout MS (without progress) --timeout MS (hard limit)
           --ephemeral   Skip local history for tui, ask or chat. Service sessions always journal.
           --resume CHECKPOINT
  """
  def main(args) do
    Application.ensure_all_started(:norn)
    Process.put(:norn_executable, Path.expand(to_string(:escript.script_name())))

    case execute(args) do
      :ok ->
        :ok

      {:error, reason} ->
        IO.puts(:stderr, ProviderCLI.error(reason))
        System.halt(1)
    end
  end

  # A standalone VM can own several sessions after switching or branching.
  # Finish them before the escript halts so cleanly closed history is identifiable.
  def execute(args) do
    existing = Norn.sessions()

    try do
      run(args)
    after
      for id <- Norn.sessions() -- existing,
          Norn.Directory.store(id) == {:ok, Path.expand(history())} do
        Norn.close(id)
      end
    end
  end

  def run(["--version"]), do: IO.puts("norn #{Application.spec(:norn, :vsn)}")

  def run([]), do: if(Norn.TUI.available?(), do: run(["tui"]), else: run(["help"]))

  def run(args) when args in [["--help"], ["help"]] do
    IO.puts(@help)
    ProviderCLI.run(["help"])
  end

  def run([cmd | _] = args) when cmd in ["providers", "models", "login", "logout", "quota"],
    do: ProviderCLI.run(args)

  def run(["skills" | args]) do
    with {:ok, flags, words} <- Norn.Arguments.parse(args),
         {:ok, flags} <- Options.config(flags),
         {:ok, skills} <- Norn.Skills.configure(flags) do
      case words do
        list when list in [[], ["list"]] ->
          print(Norn.Skills.list(skills))

        ["match" | [_ | _] = prompt] ->
          with {:ok, selected} <- Norn.Skills.activate(skills, Enum.join(prompt, " ")),
               do: print(Enum.map(selected, &Map.take(&1, [:name, :guide, :refs, :assets])))

        _ ->
          {:error, "Use norn skills list or norn skills match PROMPT"}
      end
    end
  end

  def run(["memory" | args]) do
    with {:ok, flags, words} <- Norn.Arguments.parse(args),
         true <- Map.drop(flags, ["workspace"]) == %{},
         {:ok, env} <-
           if(flags["workspace"], do: Norn.environment(flags["workspace"]), else: {:ok, nil}) do
      try do
        case words do
          words when words in [[], ["list"]] ->
            with {:ok, notes} <- Norn.Memory.recall(env, ""), do: print(notes)

          ["put", scope, key | [_ | _] = text] ->
            Norn.Memory.save(scope, env, key, Enum.join(text, " "))

          ["forget", scope, key] ->
            Norn.Memory.forget(scope, env, key)

          _ ->
            {:error,
             "Use norn memory list, put global|project KEY TEXT or forget global|project KEY."}
        end
      after
        if env, do: Norn.close_environment(env)
      end
    else
      false -> {:error, :invalid_options}
      err -> err
    end
  end

  def run(["serve"]), do: Server.serve()
  def run([cmd | args]) when cmd in ["yggdrasil", "tree"], do: Norn.Yggdrasil.run(args)
  def run(["graph"]), do: remote(%{op: "graph"})
  def run(["doctor" | args]), do: Norn.Doctor.run(args)

  def run(["start"]) do
    with {:ok, status} <- Norn.CLI.Service.ensure(), do: print(status)
  end

  def run(["status"]), do: remote(%{op: "status"})

  def run(["stop"]) do
    with :ok <- remote(%{op: "stop"}) do
      socket = Server.socket(Journal.root())

      if Enum.any?(1..100, fn _ ->
           Process.sleep(25)
           !File.exists?(socket)
         end), do: :ok, else: {:error, :shutdown_timeout}
    end
  end

  def run(["sessions"]), do: remote(%{op: "list"})

  def run(["handoff", id, provider, model]),
    do: remote(%{op: "handoff", id: id, provider: provider, model: model})

  def run(["handoff", id, provider, model, "--turn", turn]) do
    case Integer.parse(turn) do
      {n, ""} when n > 0 ->
        remote(%{op: "handoff", id: id, provider: provider, model: model, turn: n})

      _ ->
        {:error, :invalid_turn}
    end
  end

  def run(["transcript", id]), do: remote(%{op: "transcript", id: id})
  def run(["context", id]), do: remote(%{op: "context", id: id})

  def run(["events", id]) do
    Norn.Client.events(Norn.Client.service(), id)
    |> Enum.reduce_while(:ok, fn
      {:snapshot, snapshot}, _ ->
        {:cont, print(%{type: "snapshot", info: snapshot})}

      {:event, _, {:unknown, data}}, _ ->
        {:cont, print(data)}

      {:event, run, event}, _ ->
        {:cont, print(Map.put(Norn.Protocol.event(event), :run, run))}

      :closed, _ ->
        {:halt, print(%{type: "closed"})}

      {:error, _} = error, _ ->
        {:halt, error}
    end)
  end

  def run(["transcript", id, before]) do
    case Integer.parse(before) do
      {cursor, ""} when cursor >= 0 -> remote(%{op: "transcript", id: id, before: cursor})
      _ -> {:error, :invalid_cursor}
    end
  end

  def run(["resume"]), do: Norn.TUI.start(%{"resume_history" => nil})
  def run(["resume", id]), do: Norn.TUI.start(%{"resume_history" => id})
  def run(["session", "rename", id, name]), do: remote(%{op: "rename", id: id, name: name})
  def run(["jobs", id]), do: remote(%{op: "jobs", id: id})
  def run(["changes", id]), do: remote(%{op: "edits", id: id})
  def run(["proposal", id, key]), do: remote(%{op: "proposal", id: id, request: key})
  def run(["changes", id, key]), do: remote(%{op: "edit", id: id, edit: key})
  def run(["undo", id, key]), do: remote(%{op: "undo", id: id, edit: key})
  def run(["job", "show", id, key]), do: remote(%{op: "job", id: id, job: key})
  def run(["job", "stop", id, key]), do: remote(%{op: "stop_job", id: id, job: key})

  def run(["job", "start", id, command]),
    do: remote(%{op: "start_job", id: id, command: command})

  def run(["tool", id, name, json]) do
    case JSON.decode(json) do
      {:ok, %{} = args} -> remote(%{op: "invoke", id: id, name: name, arguments: args})
      _ -> {:error, :invalid_arguments}
    end
  end

  def run(["queue", id]), do: remote(%{op: "queue", id: id})

  def run(["queue", id, action]) when action in ["pause", "resume", "clear"],
    do: remote(%{op: action <> "_queue", id: id})

  def run(["queue", id, "remove", key]), do: remote(%{op: "dequeue", id: id, item: key})
  def run(["cancel", id, run]), do: remote(%{op: "cancel", id: id, run: run})
  def run([op, id]) when op in ["cancel", "watch"], do: remote(%{op: op, id: id}, op == "watch")

  def run([op, id, key]) when op in ["allow", "deny", "always", "grant"],
    do: remote(%{op: op, id: id, request: key})

  def run(["approvals", id, mode]) when mode in ["auto", "ask", "reset"],
    do: remote(%{op: "approvals", id: id, mode: mode})

  def run(["session", "attach", id]), do: attach(id)

  def run(["session", "info", id, "--recent"]),
    do: remote(%{op: "info", id: id, history: "recent"})

  def run(["session", op, id]) when op in ["info", "close", "diff"], do: remote(%{op: op, id: id})
  def run(["session", "merge", id | paths]), do: remote(%{op: "merge", id: id, paths: paths})

  def run(["session", "new" | args]) do
    options(args, fn opts ->
      with {:ok, id} <- create_session(opts), do: print(id)
    end)
  end

  def run(["session", "open", id | args]),
    do: options(args, fn opts -> remote(%{op: "open", id: id, options: opts}) end)

  def run(["session", "branch", id | args]) do
    case Norn.Arguments.parse(args) do
      {:ok, %{"ephemeral" => true}, _} -> {:error, :service_requires_journal}
      {:ok, opts, []} -> remote(%{op: "branch", id: id, name: opts["name"], turn: opts["turn"]})
      _ -> {:error, :invalid_options}
    end
  end

  def run(["session", "fork", id, dir | args]) when args in [[], ["--podman"], ["--docker"]],
    do:
      remote(%{
        op: "fork",
        id: id,
        into: Path.expand(dir),
        podman: args == ["--podman"],
        docker: args == ["--docker"]
      })

  def run(["logs", id | args]) when args in [[], ["--follow"]],
    do: logs(Journal.store(), id, args != [], 0)

  def run(["stats", id]) do
    with {:ok, metrics} <- Journal.stats(Journal.store(), id), do: print(metrics)
  end

  def run(["history"]), do: IO.puts(Enum.join(Journal.list(history()), "\n"))

  def run(["history", "prune", "--days", days | tail]) when tail in [[], ["--apply"]] do
    with {count, ""} when count > 0 <- Integer.parse(days),
         {:ok, result} <- Journal.Retention.prune(count, tail == ["--apply"]) do
      print(result)
    else
      {:error, _} = error -> error
      _ -> {:error, "Specify a positive number of days."}
    end
  end

  def run(["history", "prune" | _]), do: {:error, "Use norn history prune --days N [--apply]."}

  def run(["history", "export", id, file]) do
    with {:ok, state} <- Journal.restore(history(), id) do
      delta = if state.pending, do: Journal.interrupted(state.pending), else: []
      Norn.Checkpoint.save(file, state.history ++ delta)
    end
  end

  def run(["history", id]), do: logs(history(), id, false, 0)

  def run(["team", path]) do
    with {:ok, bytes} <- File.read(path),
         {:ok, plan} <- JSON.decode(bytes),
         {:ok, results} <- Norn.Team.plan(plan),
         do: print(results)
  end

  def run(["tools" | args]) do
    options(args, fn flags ->
      with {:ok, opts, owned} <- Options.build(flags, nil) do
        if owned, do: Norn.close_environment(owned)
        print(Enum.flat_map(opts[:tools], &Norn.Tool.discover/1))
      end
    end)
  end

  def run(["tui" | args]), do: options(args, &Norn.TUI.start/1)

  def run(["chat" | args]) do
    options(args, fn flags ->
      if !flags["plain"] && Norn.TUI.available?(),
        do: Norn.TUI.start(flags),
        else: Norn.Terminal.chat(flags)
    end)
  end

  def run([cmd | args]) when cmd in ["ask", "run", "submit", "enqueue", "steer"] do
    with {:ok, flags, words} <- Norn.Arguments.parse(args),
         {:ok, prompt} <- input(words) do
      cond do
        flags["run_id"] && cmd != "steer" ->
          {:error, "Use --run-id with steer."}

        flags["session"] &&
            Map.keys(Map.drop(flags, ["session", "stream", "skill", "file", "run_id"])) != [] ->
          {:error, "A running session already has its own configuration."}

        flags["session"] ->
          remote(
            %{
              op: if(cmd in ["ask", "run"], do: "ask", else: cmd),
              id: flags["session"],
              run: flags["run_id"],
              prompt: prompt,
              skills: Map.get(flags, "skill", []),
              files: Map.get(flags, "file", [])
            },
            flags["stream"]
          )

        cmd == "submit" ->
          background(flags, prompt)

        flags["file"] ->
          {:error, "Use --file with --session ID."}

        cmd in ["steer", "enqueue"] ->
          {:error, :session_required}

        true ->
          with {:ok, opts} <- Options.config(flags), do: ask(opts, prompt)
      end
    end
  end

  def run(["--" <> _ | _] = args) do
    if match?({:ok, _}, :io.columns()), do: run(["chat" | args]), else: run(["ask" | args])
  end

  def run(_), do: {:error, "Invalid command. Run norn help."}

  defp history, do: Journal.history()

  defp create_session(%{"ephemeral" => true}), do: {:error, :service_requires_journal}

  defp create_session(opts) do
    with {:ok, _} <- Norn.CLI.Service.ensure(),
         do: Norn.Client.create(Norn.Client.service(), opts)
  end

  defp background(flags, prompt) do
    with {:ok, opts} <- Options.config(Map.delete(flags, "file")),
         {:ok, id} <- create_session(opts) do
      case Norn.Client.live(Norn.Client.service(), id, "submit", %{
             "prompt" => prompt,
             "files" => Map.get(flags, "file", [])
           }) do
        {:ok, run} -> print(%{session: id, run: run})
        {:error, reason} -> {:error, "Session #{id} · #{ProviderCLI.error(reason)}"}
      end
    end
  end

  defp options(args, fun) do
    with {:ok, flags, rest} <- Norn.Arguments.parse(args),
         true <- rest == [],
         {:ok, opts} <- Options.config(flags) do
      fun.(opts)
    else
      false -> {:error, :unexpected_arguments}
      err -> err
    end
  end

  defp input(words) do
    text = if words == [], do: IO.read(:stdio, :eof), else: Enum.join(words, " ")

    if is_binary(text) and String.trim(text) != "",
      do: {:ok, String.trim_trailing(text, "\n")},
      else: {:error, :empty_prompt}
  end

  defp ask(flags, prompt) do
    store = unless flags["ephemeral"], do: history()

    with {:ok, id} <- Options.open(flags, store) do
      env = Norn.info(id).environment

      try do
        {:ok, _} = Norn.attach(id)
        with {:ok, run} <- Norn.submit(id, prompt), do: wait(id, run, flags["stream"], "")
      after
        Norn.close(id)
        if env && !flags["share"] && Process.alive?(env), do: Norn.close_environment(env)
      end
    end
  end

  defp wait(id, run, stream, seen) do
    receive do
      {:norn, ^id, ^run, {:finished, {:ok, text}}} ->
        answer(text, seen)

      {:norn, ^id, ^run, {:finished, {:error, _} = err}} ->
        err

      {:norn, ^id, ^run, {:delta, chunk}} when stream == true ->
        IO.write(chunk)
        wait(id, run, stream, seen <> chunk)

      {:norn, ^id, ^run, {:approval, key, name, args}} ->
        decision =
          if Norn.Feedback.interactive?(),
            do: decision(name, args, key, {:local, id}),
            else: :deny

        Norn.decide(id, key, decision)
        wait(id, run, stream, seen)

      {:norn, ^id, nil, :closed} ->
        {:error, :session_closed}

      {:norn, ^id, ^run, _} ->
        wait(id, run, stream, seen)
    after
      2000 ->
        case Norn.info(id) do
          %{active: %{id: ^run}} -> wait(id, run, stream, seen)
          _ -> {:error, :interrupted}
        end
    end
  end

  defp answer(text, seen),
    do: if(seen != "" and String.ends_with?(seen, text), do: IO.puts(""), else: IO.puts(text))

  defp print(value) when is_binary(value), do: IO.puts(value)
  defp print(value), do: IO.puts(JSON.encode!(value))

  defp decision(name, args, key, target) do
    {question, folder} = Norn.Feedback.prompt(name, args, key, target)
    IO.write(:stderr, question)
    line = IO.gets("")
    Norn.Feedback.decision(name, key, if(is_binary(line), do: String.trim(line)), folder)
  end

  defp remote(query, stream \\ false, attached \\ false) do
    key = make_ref()

    callback = fn
      %{"type" => "approval", "request" => key, "name" => name, "arguments" => args} ->
        if (attached or query.op == "ask") and Norn.Feedback.interactive?() do
          choice = decision(name, args, key, {Norn.Client.service(), query.id})

          case Server.request(%{op: choice, id: query.id, request: key}) do
            {:ok, _} -> :ok
            {:error, reason} -> IO.puts(:stderr, ProviderCLI.error(reason))
          end
        else
          {question, folder} =
            Norn.Feedback.ticket(name, args, key, {Norn.Client.service(), query.id})

          IO.puts(:stderr, question)

          IO.puts(:stderr, "Review in ./norn tui --session #{query.id} or use a second terminal")

          for op <- if(folder, do: ~w(allow deny always grant), else: ~w(allow deny always)),
              do: IO.puts(:stderr, "  ./norn #{op} #{query.id} #{key}")
        end

      %{"delta" => chunk} when stream == true ->
        IO.write(chunk)
        Process.put(key, Process.get(key, "") <> chunk)

      _ ->
        :ok
    end

    try do
      with {:ok, result} <- Server.request(query, Journal.root(), callback) do
        if is_binary(result), do: answer(result, Process.get(key, "")), else: print(result)
      end
    after
      Process.delete(key)
    end
  end

  defp attach(id) do
    with {:ok, data} <- Server.request(%{op: "info", id: id, history: "recent"}) do
      for %{"role" => role, "content" => text} <- data["history"],
          role in ["user", "assistant"],
          text != "",
          do: IO.puts("#{role}> #{text}")

      if data["active"], do: remote(%{op: "watch", id: id}, true, true)
      chat(id)
    end
  end

  defp chat(id) do
    case IO.gets("norn> ") do
      line when is_binary(line) ->
        case String.trim(line) do
          "/quit" ->
            :ok

          "" ->
            chat(id)

          "/auto " <> value when value in ["on", "off", "reset"] ->
            mode = %{"on" => "auto", "off" => "ask", "reset" => "reset"}[value]
            remote(%{op: "approvals", id: id, mode: mode})
            chat(id)

          "/decisions" ->
            case Norn.Client.command(Norn.Client.service(), id, "info", %{"history" => "none"}) do
              {:ok, info} -> IO.puts(Norn.Feedback.decisions(info))
              {:error, reason} -> IO.puts(:stderr, ProviderCLI.error(reason))
            end

            chat(id)

          "/auto" ->
            case Server.request(%{op: "info", id: id, history: "none"}) do
              {:ok, info} ->
                IO.puts("#{if info["auto"], do: "Auto", else: "Ask"} · /auto on|off|reset")

              {:error, reason} ->
                IO.puts(:stderr, ProviderCLI.error(reason))
            end

            chat(id)

          prompt ->
            result =
              if prompt in ["/usage", "/context"],
                do: remote(%{op: "context", id: id}),
                else: remote(%{op: "ask", id: id, prompt: prompt}, true)

            if match?({:error, _}, result), do: IO.puts(:stderr, inspect(result))
            chat(id)
        end

      _ ->
        :ok
    end
  end

  defp logs(store, id, follow, offset) do
    with {:ok, _, next} <- Journal.reduce(store, id, :ok, fn event, _ -> print(event) end, offset) do
      if follow do
        Process.sleep(350)
        logs(store, id, true, next)
      else
        :ok
      end
    end
  end
end
