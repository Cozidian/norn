defmodule Norn.CodexTest do
  use ExUnit.Case
  alias Norn.Agents.Codex
  @moduletag :tmp_dir

  defp opts(dir, mode \\ "test") do
    cmd = System.find_executable("elixir")
    script = Path.expand("../fixtures/codex_helper.exs", __DIR__)
    [command: {cmd, ["--erl", "+S 2:2", script, mode], dir}, model: "test", timeout: 15_000]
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
    assert Norn.ProviderCLI.error(:invalid_scope) =~ "--use-existing"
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
    assert Norn.ProviderCLI.error(:codex_model_unavailable) =~ "/model"
  end
end
