defmodule Norn.RuntimeTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir

  defmodule Probe do
    def chat(messages, _, _) do
      case List.last(messages) do
        %{role: :tool} ->
          {:error, :simulated}

        %{content: "write"} ->
          {:tools,
           [%{name: "create_file", arguments: %{"path" => "example.md", "content" => "draft"}}]}

        _ ->
          {:ok, "ok", %{total_tokens: 5, cost_usd: 0.05}}
      end
    end
  end

  setup %{tmp_dir: tmp} do
    store = Path.join(tmp, "sessions")
    root = Path.join(tmp, "work")
    File.mkdir!(root)
    {:ok, env} = Norn.environment(root)
    on_exit(fn -> Norn.close_environment(env) end)
    %{store: store, root: root, env: env}
  end

  test "failed turns preserve evidence, including across a fresh session process", c do
    {:ok, id} =
      Norn.session(
        model: {Probe, secret: "not-in-log"},
        environment: c.env,
        tools: [Norn.Tools.Write],
        store: c.store
      )

    assert {:error, :simulated} = Norn.prompt(id, "write")
    assert File.read!(Path.join(c.root, "example.md")) == "draft"
    assert [_, %{content: note}] = Norn.info(id).history
    assert note =~ "Created example.md"
    assert :ok = Norn.close(id)
    file = Path.join(c.store, id <> ".jsonl")
    refute File.read!(file) =~ "not-in-log"
    assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600
    File.write!(file, "{torn", [:append])
    assert {:ok, ^id} = Norn.recover(id, store: c.store, model: Probe)
    assert %{history: [_, %{content: ^note}], environment: nil, tools: []} = Norn.info(id)
    assert {:ok, "ok"} = Norn.prompt(id, "next")
    assert {:ok, %{history: [_, _, _, _]}} = Norn.Journal.restore(c.store, id)
    Norn.close(id)
  end

  test "an abrupt session death records interruption and never reruns a tool", c do
    {:ok, id} = Norn.session(model: TestModel, store: c.store)
    {:ok, _} = Norn.submit(id, "wait")
    [{pid, _}] = Registry.lookup(Norn.Registry, {:session, id})
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
    assert {:ok, ^id} = Norn.recover(id, store: c.store, model: TestModel)
    assert %{active: nil, last: {:error, :interrupted}} = Norn.info(id)
    assert {:ok, %{pending: nil}} = Norn.Journal.restore(c.store, id)
    Norn.close(id)
  end

  test "session branches can select a turn without copying files", c do
    {:ok, id} = Norn.session(model: TestModel, environment: c.env, system: "keep")
    Norn.prompt(id, "1")
    Norn.prompt(id, "2")
    {:ok, b} = Norn.branch(id, turn: 1)
    assert Norn.info(b).environment == c.env
    assert Enum.map(Norn.info(b).history, & &1.content) == ~w(keep 1 1)
    assert {:error, :invalid_turn} = Norn.branch(id, turn: 3)
    assert length(Norn.info(id).history) == 5
  end

  test "compaction keeps whole turns and leaves the source transcript intact", c do
    {:ok, id} = Norn.session(model: TestModel, context_bytes: 520, environment: c.env)
    Norn.attach(id)
    for i <- 1..8, do: assert({:ok, _} = Norn.prompt(id, String.duplicate(to_string(i), 80)))
    assert_received {:norn, ^id, _, {:compacted, n}} when n > 0
    assert length(Norn.info(id).history) == 16
    assert {:error, :context_limit} = Norn.prompt(id, String.duplicate("x", 600))
  end

  test "usage caps survive recovery, deadlines release sessions", c do
    for {key, value, kind} <- [{:max_tokens, 5, :tokens}, {:max_cost, 0.05, :cost}] do
      {:ok, id} = Norn.session([{key, value}, model: Probe, store: c.store])
      assert {:ok, "ok"} = Norn.prompt(id, "first")
      Norn.close(id)
      {:ok, ^id} = Norn.recover(id, model: Probe, store: c.store)
      assert {:error, {:budget_exhausted, ^kind}} = Norn.prompt(id, "again")
      Norn.close(id)
    end

    {:ok, id} = Norn.session(model: TestModel, timeout: 50, environment: c.env)
    assert {:error, :timeout} = Norn.prompt(id, "wait")
    assert {:ok, "done"} = Norn.prompt(id, "done")
  end

  test "a single approval is required per action, decisions cannot be reused", c do
    {:ok, id} =
      Norn.session(
        model: TestModel,
        environment: c.env,
        tools: [Norn.Tools.Write],
        policy: %{"*" => :ask}
      )

    Norn.attach(id)

    for choice <- [:deny, :allow] do
      task = Task.async(fn -> TestModel.ask(id, "create_file", %{path: "a", content: "ok"}) end)
      assert_receive {:norn, ^id, _, {:approval, key, "create_file", _}}, 1000
      refute File.exists?(Path.join(c.root, "a"))
      assert :ok = Norn.decide(id, key, choice)
      assert {:error, :stale_request} = Norn.decide(id, key, :allow)
      assert {:ok, _} = Task.await(task)
    end

    assert "ok" = File.read!(Path.join(c.root, "a"))
  end
end
