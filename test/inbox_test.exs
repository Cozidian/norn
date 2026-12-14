defmodule Norn.InboxTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir

  # Block only the provider task. The session stays responsive to clients.
  defmodule Gate do
    def chat(history, _, opts) do
      case List.last(history) do
        %{content: "gate"} ->
          send(opts[:owner], {:ready, self()})

          receive do
            {:release, value} -> value
          end

        msg ->
          {:ok, msg.content}
      end
    end
  end

  defp open(opts \\ []) do
    {:ok, id} = Norn.session([model: {Gate, owner: self()}] ++ opts)
    on_exit(fn -> Norn.close(id) end)
    {:ok, _} = Norn.attach(id)
    {:ok, run} = Norn.submit(id, "gate")
    assert_receive {:ready, task}, 1000
    {id, run, task}
  end

  test "two clients can queue independent turns, detach and withdraw one by ID" do
    {id, active, task} = open()
    assert {:error, :busy} == Norn.submit(id, "ambiguous")
    assert {:ok, a} = Task.async(fn -> Norn.enqueue(id, "a") end) |> Task.await()
    assert {:ok, b} = Norn.enqueue(id, "b")
    assert {:ok, c} = Norn.enqueue(id, "c")
    assert :ok = Norn.dequeue(id, b)
    assert {:error, :unknown_item} = Norn.dequeue(id, b)
    assert %{items: [%{id: ^a}, %{id: ^c}]} = Norn.queue(id)
    assert :ok = Norn.detach(id)
    assert {:ok, %{active: %{id: ^active}, queue: %{paused: false}}} = Norn.attach(id)
    send(task, {:release, {:ok, "done"}})
    assert_receive {:norn, ^id, ^active, {:finished, {:ok, "done"}}}, 1000
    assert_receive {:norn, ^id, ^a, {:finished, {:ok, "a"}}}, 1000
    assert_receive {:norn, ^id, ^c, {:finished, {:ok, "c"}}}, 1000
    refute_received {:norn, ^id, ^b, _}
    assert %{items: [], paused: false} = Norn.queue(id)
    assert Enum.map(Norn.info(id).history, & &1.content) == ~w(gate done a a c c)
    assert {:ok, now} = Norn.enqueue(id, "now")
    assert_receive {:norn, ^id, ^now, {:finished, {:ok, "now"}}}
  end

  test "corrections supersede pending tools and preserve complete turns", %{tmp_dir: dir} do
    {:ok, env} = Norn.environment(dir)
    on_exit(fn -> Norn.close_environment(env) end)
    store = Path.join(dir, "store")
    {id, run, task} = open(environment: env, store: store, tools: [Norn.Tools.Write])

    {:ok, a} = Norn.steer(id, "skip that", run)
    {:ok, b} = Norn.steer(id, "instead summarize")
    {:ok, next} = Norn.enqueue(id, "next")

    call = %{id: "first", name: "create_file", arguments: %{"path" => "file", "content" => "x"}}
    send(task, {:release, {:tools, [call, %{call | id: "second"}]}})
    assert_receive {:norn, ^id, ^run, {:steered, ^a, "skip that"}}, 1000
    assert_receive {:norn, ^id, ^run, {:steered, ^b, "instead summarize"}}, 1000
    assert_receive {:norn, ^id, ^run, {:finished, {:ok, "instead summarize"}}}, 1000
    assert_receive {:norn, ^id, ^next, {:finished, {:ok, "next"}}}, 1000
    refute_received {:norn, ^id, _, {:tool_started, _, _}}
    refute File.exists?(Path.join(dir, "file"))
    assert {:ok, branch} = Norn.branch(id, turn: 1)

    assert [
             _,
             %{calls: [_, _]},
             %{failed: true, call_id: "first"},
             %{failed: true, call_id: "second"},
             %{steering: true},
             %{steering: true},
             %{role: :assistant, content: "instead summarize"}
           ] =
             history = Norn.info(branch).history

    assert {:error, :context_limit} = Norn.Context.fit(history, 220)
    assert {:ok, restored} = Norn.Journal.restore(store, id)
    assert restored.history == Norn.info(id).history
    assert restored.queue.items == []
    assert {:error, :invalid_turn} = Norn.branch(id, turn: 3)
    Norn.close(branch)
  end

  test "a correction rejects a waiting approval and invalidates its ticket", %{tmp_dir: dir} do
    {:ok, env} = Norn.environment(dir)
    on_exit(fn -> Norn.close_environment(env) end)
    {id, run, task} = open(environment: env, tools: [Norn.Tools.Write], policy: %{"*" => :ask})
    call = %{name: "create_file", arguments: %{"path" => "file", "content" => "x"}}
    send(task, {:release, {:tools, [call]}})
    assert_receive {:norn, ^id, ^run, {:approval, ticket, _, _}}, 1000
    assert {:ok, _} = Norn.steer(id, "explain first", run)
    assert {:error, :stale_request} = Norn.decide(id, ticket, :allow)
    assert_receive {:norn, ^id, ^run, {:finished, {:ok, "explain first"}}}, 1000
    refute File.exists?(Path.join(dir, "file"))
  end

  test "late corrections take priority, never land in another active turn" do
    {id, run, task} = open()
    {:ok, next} = Norn.enqueue(id, "gate")
    {:ok, fallback} = Norn.steer(id, "reconsider", run)
    send(task, {:release, {:ok, "done"}})
    assert_receive {:norn, ^id, ^fallback, {:finished, {:ok, "reconsider"}}}, 1000
    assert_receive {:norn, ^id, ^next, {:started, "gate"}}, 1000
    assert {:error, :stale_run} = Norn.steer(id, "late", run)
    assert {:error, :stale_run} = Norn.cancel(id, run)
    assert :ok = Norn.cancel(id, next)
    assert {:error, :idle} = Norn.steer(id, "oops")
    assert Norn.queue(id).items == []
  end

  test "cancel, failure and explicit pause hold subsequent turns until resumed" do
    for scenario <- [:cancel, :failure, :pause] do
      {id, run, task} = open()
      {:ok, a} = Norn.enqueue(id, "a")

      case scenario do
        :cancel ->
          :ok = Norn.cancel(id)

        :failure ->
          send(task, {:release, {:error, :oops}})

        :pause ->
          :ok = Norn.pause_queue(id)
          send(task, {:release, {:ok, "complete"}})
      end

      assert_receive {:norn, ^id, ^run, {:finished, _}}, 1000
      assert %{active: nil, queue: %{paused: true}} = Norn.info(id)
      {:ok, b} = Norn.enqueue(id, "b")
      assert %{items: [%{id: ^a}, %{id: ^b}]} = Norn.queue(id)
      assert :ok = Norn.resume_queue(id)
      assert_receive {:norn, ^id, ^a, {:finished, {:ok, "a"}}}, 1000
      assert_receive {:norn, ^id, ^b, {:finished, {:ok, "b"}}}, 1000
    end
  end

  test "recovery pauses saved prompts, revalidates grants and reads files only on dispatch", %{
    tmp_dir: dir
  } do
    store = Path.join(dir, "store")
    {:ok, env} = Norn.environment(dir)
    on_exit(fn -> Norn.close_environment(env) end)
    path = Path.join(dir, "memo")
    File.write!(path, "old data")
    {id, _, _} = open(store: store, environment: env, mode: "read")
    {:ok, run} = Norn.enqueue(id, "review", files: ["memo"])
    {:ok, redundant} = Norn.enqueue(id, "remove me")
    :ok = Norn.dequeue(id, redundant)
    [{pid, _}] = Registry.lookup(Norn.Registry, {:session, id})
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, 1000
    assert {:ok, ^id} = Norn.recover(id, model: TestModel, store: store)
    assert %{active: nil, queue: %{items: [%{id: ^run}], paused: true}} = Norn.info(id)
    assert {:error, "workspace_required"} = Norn.resume_queue(id)
    assert %{paused: true, error: "workspace_required"} = Norn.queue(id)
    assert :ok = Norn.permissions(id, environment: env, mode: "read")
    File.write!(path, "new data")
    {:ok, _} = Norn.attach(id)
    assert :ok = Norn.resume_queue(id)
    assert_receive {:norn, ^id, ^run, {:finished, {:ok, text}}}, 1000
    assert text =~ "new data"
    refute text =~ "old data"
    assert {:ok, %{queue: %{items: []}}} = Norn.Journal.restore(store, id)
  end

  test "queue capacity and prompt checks are enforced before allocating work" do
    {id, _, _} = open()
    assert {:error, :empty_prompt} = Norn.enqueue(id, "   ")
    assert {:error, :queue_too_large} = Norn.enqueue(id, String.duplicate("a", 131_073))
    assert {:error, :unknown_skill} = Norn.enqueue(id, "next", skills: ["absent"])
    assert {:error, :workspace_required} = Norn.enqueue(id, "next", files: ["a"])
    for n <- 1..16, do: assert({:ok, _} = Norn.enqueue(id, to_string(n)))
    assert {:error, :queue_full} = Norn.enqueue(id, "overflow")
    assert :ok = Norn.clear_queue(id)
    assert %{paused: false, items: []} = Norn.queue(id)
  end

  @tag :tmp_dir
  test "pause before the first follow-up persists through editing, an empty queue and a restart",
       %{tmp_dir: store} do
    File.chmod!(store, 0o700)
    {:ok, id} = Norn.session(model: TestModel, store: store)
    assert :ok = Norn.pause_queue(id)
    assert {:ok, first} = Norn.enqueue(id, "edit me")
    assert %{active: nil, history: [], queue: %{paused: true}} = Norn.info(id)
    assert :ok = Norn.dequeue(id, first)
    assert :ok = Norn.close(id)
    assert [%{id: ^id, status: "paused", queued: 0}] = Norn.Archive.list(store)
    assert {:ok, ^id} = Norn.recover(id, model: TestModel, store: store)
    assert %{items: [], paused: true} = Norn.queue(id)
    {:ok, _} = Norn.attach(id)
    assert {:ok, next} = Norn.enqueue(id, "revised")
    assert %{active: nil, history: []} = Norn.info(id)
    assert :ok = Norn.resume_queue(id)
    assert_receive {:norn, ^id, ^next, {:finished, {:ok, "revised"}}}, 1000
    assert :ok = Norn.close(id)
    assert {:ok, %{queue: %{paused: false, items: []}}} = Norn.Journal.restore(store, id)
  end
end
