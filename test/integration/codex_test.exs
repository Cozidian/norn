defmodule Norn.CodexTest do
  use ExUnit.Case
  alias Norn.Agents.Codex
  @moduletag :tmp_dir

  defp opts(dir, mode \\ "test") do
    cmd = System.find_executable("elixir")
    script = Path.expand("../fixtures/codex_helper.exs", __DIR__)
    [command: {cmd, ["--erl", "+S 2:2", script, mode], dir}, model: "test", timeout: 15_000]
  end

  test "a Codex reviewer gets only the review instructions and JSON request", %{tmp_dir: dir} do
    model = {Codex, opts(dir, "reviewer")}

    assert {:allow, :in_scope, %{}} =
             Norn.Reviewer.run(model, "Check the report", "python3 report.py")
  end

  test "a Codex turn can pause for a separate tool-free review on the same model", %{tmp_dir: dir} do
    workspace = Path.join(dir, "project")
    outputs = Path.join(dir, "outputs")
    skills = Path.join(dir, "skills")
    skill = Path.join(skills, "reports")
    for path <- [workspace, outputs, skill], do: File.mkdir_p!(path)

    File.write!(Path.join(skill, "SKILL.md"), """
    ---
    name: reports
    description: Prepare report outputs.
    ---
    Private skill body
    """)

    flags = %{
      "mode" => "agent",
      "workspace" => workspace,
      "skill_dirs" => [skills],
      "inspection" => %{"variables" => [], "roots" => [], "directory_roots" => [outputs]}
    }

    {:ok, config, env} = Norn.Options.build(flags, nil)
    on_exit(fn -> if Process.alive?(env), do: Norn.close_environment(env) end)
    {:ok, id} = Norn.session(Keyword.put(config, :model, {Codex, opts(dir, "hybrid")}))
    {:ok, _} = Norn.attach(id)
    {:ok, run} = Norn.submit(id, "Prepare the report folder", skills: ["reports"])
    assert_receive {:norn, ^id, ^run, {:review_started, "bash", "enforce"}}, 8000
    assert_receive {:norn, ^id, ^run, {:finished, {:ok, "Report folder ready"}}}, 8000
    refute_received {:norn, ^id, ^run, {:approval, _, _, _}}
    assert File.dir?(Path.join(outputs, "report"))

    assert [%{action: :allow, source: :reviewer, scope: :output_directory}] =
             Norn.info(id).decisions
  end

  @tag :bubblewrap
  test "Codex receives real browser pixels over the offline app-server protocol", %{tmp_dir: dir} do
    workspace = Path.join(dir, "project")
    File.mkdir!(workspace)
    File.write!(Path.join(workspace, "demo.html"), "<h1>Preview</h1>")
    {:ok, env} = Norn.environment(workspace)
    on_exit(fn -> if Process.alive?(env), do: Norn.close_environment(env) end)

    {:ok, id} =
      Norn.session(
        model: {Codex, opts(dir, "preview")},
        mode: "agent",
        tools: [Norn.Tools.Read, Norn.Tools.Artifacts],
        environment: env
      )

    {:ok, _} = Norn.attach(id)
    {:ok, run} = Norn.submit(id, "Check the page")
    assert_receive {:norn, ^id, ^run, {:approval, key, "preview_page", _}}, 8000
    :ok = Norn.decide(id, key, :grant)
    assert_receive {:norn, ^id, ^run, {:finished, {:ok, "Image received"}}}, 20_000
    refute JSON.encode!(Norn.info(id).history) =~ "data:image/"
  end

  test "browser and device sign-in stay with Codex", %{tmp_dir: dir} do
    display = fn text -> send(self(), {:show, text}) end
    assert :ok = Codex.login(false, display, opts(dir))
    assert_received {:show, "https://example.test/login"}
    assert :ok = Codex.login(true, display, opts(dir))
    assert_received {:show, "https://example.test/device\nEnter code code"}
  end

  test "discovery follows cursors and quota strips account identity", %{tmp_dir: dir} do
    assert {:ok, ["model-a", "model-b"]} = Norn.Providers.models("codex", opts(dir))
    assert {:ok, limits} = Norn.Providers.quota("codex", opts(dir))
    assert limits == %{"rateLimits" => %{"primary" => %{"usedPercent" => 9}}}
  end

  test "CLI reuse requires ChatGPT and disconnect never logs the CLI out", %{tmp_dir: dir} do
    alias Norn.Agents.CodexRPC
    existing = opts(dir, "existing")
    assert :dedicated = CodexRPC.profile(existing)
    assert {:error, :cli_chatgpt_required} = Codex.use_existing(opts(dir, "existing-api"))
    assert :dedicated = CodexRPC.profile(existing)
    assert :ok = Codex.use_existing(existing)
    assert :cli = CodexRPC.profile(existing)
    assert {:ok, :chatgpt} = Codex.status(existing)
    assert :ok = Codex.logout(command: {"/does/not/exist", [], dir})
    assert :dedicated = CodexRPC.profile(existing)
  end

  test "invalid_scope is reported without callback details and leaves existing selection intact",
       %{tmp_dir: dir} do
    alias Norn.Agents.CodexRPC
    existing = opts(dir, "existing")
    assert :ok = Codex.use_existing(existing)
    assert {:error, :invalid_scope} = Codex.login(false, fn _ -> :ok end, opts(dir, "scope"))
    assert :cli = CodexRPC.profile(existing)
    assert :ok = Codex.login(true, fn _ -> :ok end, opts(dir))
    assert :dedicated = CodexRPC.profile(existing)
  end

  test "agent uses session tools, isolates unrelated threads and reports usage", %{tmp_dir: dir} do
    root = Path.join(dir, "workspace")
    File.mkdir!(root)
    File.write!(Path.join(root, "a.md"), "Norn")
    {:ok, env} = Norn.environment(root)
    on_exit(fn -> Norn.close_environment(env) end)

    {:ok, id} =
      Norn.session(model: {Codex, opts(dir)}, environment: env, tools: [Norn.Tools.Read])

    Norn.attach(id)
    assert {:ok, "Norn"} = Norn.prompt(id, "read a.md")
    assert_received {:norn, ^id, _, {:agent_progress, "Reading"}}
    assert_received {:norn, ^id, _, {:delta, "Nor"}}
    assert_received {:norn, ^id, _, {:delta, "n"}}
    refute_received {:norn, ^id, _, {:delta, _}}
    assert_received {:norn, ^id, _, {:tool_finished, "create_file", {:error, :unknown_tool}}}
    assert %{selection: %{kind: :agent}, usage: %{totals: %{total_tokens: 30}}} = Norn.info(id)
  end

  test "a review can outlive the Codex connection setup deadline", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "a.md"), "Norn")
    {:ok, env} = Norn.environment(dir)
    on_exit(fn -> Norn.close_environment(env) end)
    options = Keyword.put(opts(dir), :timeout, 2_000)

    {:ok, id} =
      Norn.session(
        model: {Codex, options},
        environment: env,
        tools: [Norn.Tools.Read],
        idle_timeout: 2_000,
        policy: %{"read_file" => :ask}
      )

    on_exit(fn -> Norn.close(id) end)
    Norn.attach(id)
    {:ok, run} = Norn.submit(id, "read a.md")
    assert_receive {:norn, ^id, ^run, {:approval, key, "read_file", _}}, 2500
    refute_receive {:norn, ^id, ^run, {:finished, _}}, 2100
    assert :ok = Norn.decide(id, key, :allow)
    assert_receive {:norn, ^id, ^run, {:finished, {:ok, "Norn"}}}, 2000
  end

  test "refuses API billing fallback and mismatched sandbox", %{tmp_dir: dir} do
    for {mode, error} <- [{"api", :codex_login_required}, {"unsafe", :codex_sandbox_mismatch}] do
      {:ok, id} = Norn.session(model: {Codex, opts(dir, mode)})
      assert {:error, ^error} = Norn.prompt(id, "task")
      Norn.close(id)
    end
  end

  test "failed turns identify an unsupported model without leaking raw errors", %{tmp_dir: dir} do
    {:ok, id} = Norn.session(model: {Codex, opts(dir, "bad-model")})
    on_exit(fn -> Norn.close(id) end)
    assert {:error, :codex_model_unavailable} = Norn.prompt(id, "task")
  end

  test "steering preserves interleaved deltas, accepts only the expected turn and falls back once",
       %{tmp_dir: dir} do
    for mode <- ["steer", "steer-reject", "steer-malformed"] do
      {:ok, id} = Norn.session(model: {Codex, opts(dir, mode)})
      on_exit(fn -> Norn.close(id) end)
      {:ok, _} = Norn.attach(id)
      {:ok, run} = Norn.submit(id, "start")
      assert_receive {:norn, ^id, ^run, {:delta, "ready"}}, 5000
      {:ok, item} = Norn.steer(id, "use bullets", run)
      assert_receive {:norn, ^id, ^run, {:delta, "during steer"}}, 5000

      case mode do
        "steer" ->
          assert_receive {:norn, ^id, ^run, {:steered, ^item, "use bullets"}}, 1000
          assert_receive {:norn, ^id, ^run, {:finished, {:ok, "original"}}}, 1000
          assert [_, %{steering: true, content: "use bullets"}, _] = Norn.info(id).history
          assert Norn.queue(id).items == []

        "steer-reject" ->
          assert_receive {:norn, ^id, ^run, {:finished, {:ok, "original"}}}, 1000
          assert_receive {:norn, ^id, ^item, {:finished, {:ok, "follow-up"}}}, 5000
          assert Norn.queue(id).items == []
          assert Norn.Context.turns(Norn.info(id).history) == 2

        "steer-malformed" ->
          assert_receive {:norn, ^id, ^run, {:finished, {:error, :invalid_steering_response}}},
                         1000

          assert %{paused: true, items: [%{id: ^item}]} = Norn.queue(id)
      end
    end
  end
end
