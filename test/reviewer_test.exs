defmodule Norn.ReviewerTest do
  use ExUnit.Case, async: true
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
