defmodule Norn.ReviewerTest do
  use ExUnit.Case
  @moduletag :tmp_dir

  defmodule Judge do
    def chat([%{role: :system}, %{role: :user, content: text}], [], opts) do
      send(opts[:owner], {:review, self(), JSON.decode!(text)})

      case opts[:result] do
        :hang -> Process.sleep(:infinity)
        :crash -> Process.exit(self(), :kill)
        :tool -> {:tools, [%{name: "bash", arguments: %{}}]}
        text -> {:ok, text, %{total_tokens: 7, extra: "private"}}
      end
    end
  end

  defmodule AgentJudge do
    def run([_, %{role: :user}], [], _, emit, _) do
      emit.({:usage, %{total_tokens: 5}})
      {:ok, ~s({"decision":"allow","reason":"in_scope"}), []}
    end
  end

  defmodule Hybrid do
    def chat([%{role: :system}, %{role: :user, content: text}], [], opts) do
      send(opts[:owner], {:review, self(), JSON.decode!(text)})
      {:ok, ~s({"decision":"allow","reason":"in_scope"}), %{total_tokens: 7}}
    end

    def chat(history, [_ | _], opts) do
      case List.last(history) do
        %{role: :tool, content: result} ->
          {:ok, result}

        %{role: :user} ->
          {:tools, [%{name: "bash", arguments: %{"command" => opts[:command]}}]}
      end
    end
  end

  @allow ~s({"decision":"allow","reason":"in_scope"})
  @deny ~s({"decision":"deny","reason":"out_of_scope"})
  @args %{"command" => "python3 report.py"}

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "workspace")
    File.mkdir!(root)
    File.write!(Path.join(root, "report.py"), "print('hello')")
    {:ok, env} = Norn.environment(root)
    on_exit(fn -> if Process.alive?(env), do: Norn.close_environment(env) end)

    %{
      root: root,
      opts: [model: TestModel, environment: env, mode: "agent", store: Path.join(dir, "history")]
    }
  end

  defp open(c, result, opts \\ []) do
    reviewer = {Judge, [owner: self(), result: result]}

    {:ok, id} =
      c.opts |> Keyword.put(:reviewer, reviewer) |> Keyword.merge(opts) |> Norn.session()

    {:ok, _} = Norn.attach(id)
    id
  end

  defp denied(id, command) do
    args = %{"command" => command}
    {:ok, run} = Norn.invoke(id, "bash", args)
    assert_receive {:norn, ^id, ^run, {:approval, key, "bash", ^args}}, 1000
    refute_received {:review, _, _}
    assert :ok = Norn.decide(id, key, :deny)
    assert_receive {:norn, ^id, ^run, {:finished, {:error, :denied}}}, 1500
  end

  defp configured(c, command, overrides \\ %{}) do
    {:ok, owner} = Norn.session(c.opts)

    flags = %{
      "mode" => "agent",
      "skills" => false,
      "share" => owner,
      "inspection" => %{"variables" => [], "roots" => [], "directory_roots" => [c.tmp_dir]}
    }

    {:ok, opts, nil} = Norn.Options.build(Map.merge(flags, overrides), nil)
    model = {Hybrid, owner: self(), command: command}
    {:ok, id} = Norn.session(Keyword.put(opts, :model, model))
    {:ok, _} = Norn.attach(id)
    id
  end

  test "CLI Auto uses the selected model without tools for a bounded directory request", c do
    dest = Path.join(c.tmp_dir, "publishing/report")
    cmd = "mkdir -p '#{dest}'"
    id = configured(c, cmd)
    assert %{mode: "enforce"} = Norn.info(id).reviewer
    assert {:ok, run} = Norn.submit(id, "Prepare a report directory")

    assert_receive {:review, _,
                    %{
                      "command" => ^cmd,
                      "scope" => "output_directory",
                      "task" => "Prepare a report directory"
                    }},
                   1500

    assert_receive {:norn, ^id, ^run, {:finished, {:ok, output}}}, 1500
    refute_received {:norn, ^id, ^run, {:approval, _, _, _}}
    assert output =~ "Directory ready"
    assert File.dir?(dest)
    assert File.ls!(dest) == []

    assert [%{scope: :output_directory, source: :reviewer, action: :allow}] =
             Norn.info(id).decisions

    assert Norn.info(id).usage.totals.total_tokens == 7
    # A separate direct request does not implicitly spend credits.
    denied(id, cmd)
  end

  test "explicit off and Ask suppress model calls, and observe still needs confirmation", c do
    dest = Path.join(c.tmp_dir, "review")
    cmd = "mkdir -p '#{dest}'"

    for flags <- [%{"reviewer" => "off"}, %{"approve" => true}, %{"review_mode" => "observe"}] do
      id = configured(c, cmd, flags)
      assert {:ok, run} = Norn.submit(id, "Create a review directory")
      assert_receive {:norn, ^id, ^run, {:approval, ticket, "bash", _}}, 1500

      if flags["review_mode"] == "observe" do
        assert_received {:review, _, _}
        assert Norn.info(id).approval.reason == :in_scope
      else
        refute_received {:review, _, _}
      end

      refute File.exists?(dest)
      assert :ok = Norn.decide(id, ticket, :deny)
      assert_receive {:norn, ^id, ^run, {:finished, _}}, 1500
    end
  end

  test "directory review cannot authorize another effect or follow an exchanged parent", c do
    root = Path.join(c.tmp_dir, "outputs")
    File.mkdir!(root)
    scope = %{"variables" => [], "roots" => [], "directory_roots" => [root]}
    opts = [inspection: scope, review_mode: "enforce"]
    id = open(c, @allow, opts)

    for cmd <- [
          "mkdir -p '#{root}-other/new'",
          "mkdir -p '#{root}/../other'",
          "mkdir -p '#{root}/.config/x'",
          "mkdir -p '#{root}/secrets'",
          "mkdir -p '#{root}/new'; touch unintended",
          "touch '#{root}/new'",
          "node --version && touch unintended",
          "node --version script.js"
        ] do
      denied(id, cmd)
    end

    cmd = "mkdir -p '#{root}/nested/file'"
    denied(open(c, @allow, opts ++ [policy: %{"create_file" => :deny}]), cmd)
    rejected = open(c, @deny, opts)
    {:ok, run} = Norn.invoke(rejected, "bash", %{"command" => cmd})
    assert_receive {:review, _, %{"scope" => "output_directory"}}, 1500
    assert_receive {:norn, ^rejected, ^run, {:finished, {:error, :denied}}}, 1500
    assert File.ls!(root) == []

    pending = open(c, @allow, inspection: scope)
    {:ok, run} = Norn.invoke(pending, "bash", %{"command" => cmd})
    assert_receive {:review, _, _}, 1500
    assert_receive {:norn, ^pending, ^run, {:approval, key, _, _}}, 1500
    File.ln_s!(c.root, Path.join(root, "nested"))
    :ok = Norn.decide(pending, key, :allow)
    assert_receive {:norn, ^pending, ^run, {:finished, {:error, :symlink}}}, 1500
    refute File.exists?(Path.join(c.root, "file"))
    denied(id, cmd)
  end

  @tag :bubblewrap
  test "help queries see no project or host environment and a changed binary is refused", c do
    tool = Path.join(c.tmp_dir, "norn-test-query")
    path = System.fetch_env!("PATH")
    on_exit(fn -> System.put_env("PATH", path) end)

    File.write!(tool, """
    #!/bin/sh
    test "$1" = --help || exit 2
    test "$HOME" = /tmp || exit 3
    test ! -e report.py || exit 4
    test ! -e '#{c.root}' || exit 5
    echo isolated
    """)

    File.chmod!(tool, 0o755)
    System.put_env("PATH", c.tmp_dir <> ":" <> path)
    cmd = "norn-test-query --help"
    id = open(c, @allow, review_mode: "enforce")
    {:ok, run} = Norn.invoke(id, "bash", %{"command" => cmd})
    assert_receive {:review, _, %{"scope" => "isolated_query"}}, 1500
    assert_receive {:norn, ^id, ^run, {:finished, {:ok, "isolated\n\nexit status 0"}}}, 5000

    pending = open(c, @allow)
    {:ok, run} = Norn.invoke(pending, "bash", %{"command" => cmd})
    assert_receive {:norn, ^pending, ^run, {:approval, key, _, _}}, 1500
    File.write!(tool, "#!/bin/sh\necho replaced\n")
    :ok = Norn.decide(pending, key, :allow)
    assert_receive {:norn, ^pending, ^run, {:finished, {:error, :program_changed}}}, 1500
  end

  @tag :bubblewrap
  test "the selected model can approve a version check in an empty sandbox", c do
    cmd = if System.find_executable("node"), do: "node --version", else: "bash --version"
    id = configured(c, cmd)
    {:ok, run} = Norn.submit(id, "Check the build tool version")
    assert_receive {:review, _, %{"command" => ^cmd, "scope" => "isolated_query"}}, 1500
    assert_receive {:norn, ^id, ^run, {:finished, {:ok, text}}}, 6000
    assert text =~ ~r/\d+\.\d+/
    assert text =~ "exit status 0"
    refute_received {:norn, ^id, ^run, {:approval, _, _, _}}

    assert [%{scope: :isolated_query, source: :reviewer, action: :allow}] =
             Norn.info(id).decisions
  end

  test "agent adapters get no tools and report usage" do
    assert {:allow, :in_scope, %{total_tokens: 5}} =
             Norn.Reviewer.run({AgentJudge, []}, "report", "python3 report.py")
  end

  test "model replies are strict, bounded and never executed" do
    for reply <- [
          "yes",
          ~s({"decision":"allow","reason":"uncertain"}),
          @allow <> " extra",
          ~s({"decision":"ask","decision":"allow","reason":"in_scope"}),
          :tool,
          String.duplicate("x", 513)
        ] do
      assert {:ask, _, _} =
               Norn.Reviewer.run({Judge, [owner: self(), result: reply]}, "task", "cmd")
    end
  end

  test "invalid reviewer settings don't silently activate a provider", c do
    for opts <- [
          [reviewer: "bad"],
          [reviewer: "unknown/foo"],
          [review_mode: "yes"],
          [review_timeout: 0]
        ] do
      assert {:error, :invalid_reviewer} = Norn.session(c.opts ++ opts)
    end

    assert {:error, :reviewer_required} = Norn.session(c.opts ++ [review_mode: "enforce"])
    {:ok, id} = Norn.session(c.opts ++ [reviewer: "openrouter/example/a"])
    assert %{mode: "observe", provider: "openrouter", model: "example/a"} = Norn.info(id).reviewer
  end

  test "review cannot widen host access, Ask or explicit policy", c do
    id = open(c, @allow, review_mode: :enforce)

    for cmd <- [
          "python3 -c 'print(1)'",
          "python3 report.py && touch x",
          "python3 ../report.py",
          "python3 report.py .env",
          "git push",
          "cat ~/.ssh/config",
          "sudo true",
          "rm report.py",
          "touch new; curl example.invalid",
          "printf '%s' \"$PRIVATE\"",
          "ls -ld ~/Games/../.ssh",
          "ls ~/Games/vibes-other",
          "ls -ld /etc/passwd",
          "cat ~/Games/vibes/a",
          "git status --short && git push",
          "git status --ignored",
          "ls -ld \"$OMARCHY_PATH/../other\""
        ] do
      denied(id, cmd)
    end

    refute File.exists?(Path.join(c.root, "new"))

    for command <- ["rm -rf /", "sudo rm /etc/norn-guard", "touch x; /bin/rm /usr/bin/norn-guard"] do
      {:ok, run} = Norn.invoke(id, "bash", %{"command" => command})
      assert_receive {:norn, ^id, ^run, {:finished, {:error, :denied}}}, 1500
      refute_received {:norn, ^id, ^run, {:tool_started, _, _}}
    end

    refute File.exists?(Path.join(c.root, "x"))
    :ok = Norn.approvals(id, :ask)
    denied(id, @args["command"])

    for policy <- [%{"bash" => :ask}, %{"read_file" => :deny}, %{"list_files" => :ask}] do
      id = open(c, @allow, review_mode: :enforce, policy: policy)
      denied(id, @args["command"])
      denied(id, "git status --short")
    end

    id = open(c, @allow, review_mode: :enforce, policy: %{"bash" => :deny})
    {:ok, run} = Norn.invoke(id, "bash", @args)
    assert_receive {:norn, ^id, ^run, {:finished, {:error, :denied}}}, 1500
    refute_received {:review, _, _}
  end

  describe "sandbox decisions" do
    unless Norn.Tools.Sandbox.installed?() and File.regular?("/usr/bin/python3") do
      @describetag skip: "requires the Linux sandbox tools"
    end

    test "observe is the default, passes task and command only and still waits for a person", c do
      id = open(c, @allow)
      assert {:ok, "previous secret"} = Norn.prompt(id, "previous secret")
      prompt = "call:" <> JSON.encode!(["bash", @args])
      {:ok, run} = Norn.submit(id, prompt)
      assert_receive {:review, _, data}, 1500

      assert data == %{
               "task" => prompt,
               "command" => @args["command"],
               "scope" => "disposable_copy"
             }

      assert_receive {:norn, ^id, ^run, {:approval, key, "bash", @args}}, 1500
      refute_received {:norn, ^id, ^run, {:tool_started, _, _}}

      assert %{
               approval: %{scope: :disposable_copy, reason: :in_scope},
               usage: %{totals: %{total_tokens: 7}}
             } = Norn.info(id)

      :ok = Norn.decide(id, key, :deny)
      assert_receive {:norn, ^id, ^run, {:finished, _}}, 1500

      assert [%{source: :once}, %{action: :ask, recommendation: :allow, mode: "observe"} | _] =
               Norn.info(id).decisions

      assert {:ok, events} = Norn.Journal.events(c.opts[:store], id)

      assert Enum.any?(
               events,
               &match?(
                 %{
                   "source" => "reviewer",
                   "scope" => "disposable_copy",
                   "recommendation" => "allow"
                 },
                 &1
               )
             )
    end

    test "a rejection skips execution and spent budgets skip review", c do
      id = open(c, @deny, review_mode: "enforce", max_tokens: 5)
      {:ok, run} = Norn.invoke(id, "bash", @args)
      assert_receive {:review, _, _}, 1500
      assert_receive {:norn, ^id, ^run, {:finished, {:error, :denied}}}, 1500
      refute_received {:norn, ^id, ^run, {:tool_started, _, _}}
      refute_received {:norn, ^id, ^run, {:approval, _, _, _}}
      denied(id, @args["command"])
      assert [%{reason: :review_budget} | _] = Norn.info(id).decisions
    end

    test "long intent skips review instead of quietly losing the end of the instructions", c do
      id = open(c, @allow, review_mode: :enforce)
      prompt = "call:" <> String.duplicate(" ", 4096) <> JSON.encode!(["bash", @args])
      {:ok, run} = Norn.submit(id, prompt)
      assert_receive {:norn, ^id, ^run, {:approval, key, "bash", _}}, 1000
      assert Norn.info(id).approval.reason == :review_context_limit
      refute_received {:review, _, _}
      assert :ok = Norn.decide(id, key, :deny)
      assert_receive {:norn, ^id, ^run, {:finished, _}}, 1500
    end

    test "timeout, crash, uncertainty and malformed verdicts leave a responsive approval", c do
      for {result, reason} <- [
            {:hang, :review_timeout},
            {:crash, :review_failed},
            {"bad", :invalid_review},
            {~s({"decision":"ask","reason":"uncertain"}), :uncertain}
          ] do
        timeout = if result == :hang, do: 100, else: 1000
        id = open(c, result, review_timeout: timeout, review_mode: :enforce)
        {:ok, run} = Norn.invoke(id, "bash", @args)
        assert_receive {:review, pid, _}, 1500
        assert_receive {:norn, ^id, ^run, {:approval, key, _, _}}, 1500
        assert Norn.info(id).approval.reason == reason
        ref = Process.monitor(pid)
        assert_receive {:DOWN, ^ref, :process, ^pid, _}, 1000
        :ok = Norn.decide(id, key, :deny)
        assert_receive {:norn, ^id, ^run, {:finished, {:error, :denied}}}, 1500
      end
    end

    test "cancel, mode changes and steering invalidate in-flight reviews", c do
      id = open(c, :hang, review_mode: :enforce)
      {:ok, run} = Norn.invoke(id, "bash", @args)
      assert_receive {:review, pid, _}, 1500
      assert Norn.info(id).reviewing
      assert :ok = Norn.cancel(id, run)
      refute Process.alive?(pid)
      refute Norn.info(id).reviewing
      {:ok, run} = Norn.invoke(id, "bash", @args)
      assert_receive {:review, pid, _}, 1500
      assert :ok = Norn.approvals(id, :ask)
      refute Process.alive?(pid)
      assert_receive {:norn, ^id, ^run, {:approval, key, _, _}}, 1500
      assert :ok = Norn.decide(id, key, :deny)
      assert_receive {:norn, ^id, ^run, {:finished, _}}, 1500
      assert :ok = Norn.approvals(id, :auto)
      {:ok, run} = Norn.submit(id, "call:" <> JSON.encode!(["bash", @args]))
      assert_receive {:review, pid, _}, 1500
      assert {:ok, _} = Norn.steer(id, "stop")
      refute Process.alive?(pid)
      assert_receive {:norn, ^id, ^run, {:finished, _}}, 1500
      refute_received {:norn, ^id, ^run, {:tool_started, _, _}}
    end
  end
end
