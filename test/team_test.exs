defmodule Norn.TeamTest do
  use ExUnit.Case, async: true

  defmodule Peer do
    def chat([%{role: :user, content: text}], [], opts) do
      send(opts[:parent], {:ready, self(), text})

      receive do
        :continue -> {:ok, text}
      after
        2000 -> {:error, :stalled}
      end
    end
  end

  test "parallel independent workers exchange only requested outputs" do
    options = [model: {Peer, parent: self()}]

    jobs = [
      %{id: "a", prompt: "shared draft", options: options},
      %{id: "b", prompt: "private draft", options: options},
      %{id: "review", prompt: "review", depends_on: ["a"], options: [model: TestModel]}
    ]

    work = Task.async(fn -> Norn.Team.run(jobs, max_concurrency: 2) end)
    assert_receive {:ready, first, _}, 1500
    assert_receive {:ready, second, _}, 1500
    refute first == second
    for pid <- [first, second], do: send(pid, :continue)
    assert {:ok, %{"review" => review}} = Task.await(work)
    assert review =~ "shared draft"
    refute review =~ "private draft"
  end

  test "cycles, unknown nodes and overcommit are rejected before work starts" do
    a = %{id: "a", prompt: "work", depends_on: ["b"], options: [model: TestModel]}
    b = %{a | id: "b", depends_on: ["a"]}
    assert {:error, :invalid_plan} = Norn.Team.run([a, b])
    assert {:error, :invalid_plan} = Norn.Team.run([a])
    assert {:error, :invalid_plan} = Norn.Team.run([%{a | depends_on: []}], max_concurrency: 20)

    assert {:error, {:job_failed, "a", :timeout}} =
             Norn.Team.run([
               %{a | prompt: "wait", depends_on: [], options: [model: TestModel, timeout: 35]},
               b
             ])
  end

  test "a parent can explicitly delegate a self-contained message to a tool-free child" do
    {:ok, id} = Norn.session(model: TestModel, tools: [{Norn.Tools.Delegate, [model: TestModel]}])
    assert {:ok, "hello"} = TestModel.ask(id, "delegate", %{message: "hello"})

    assert {:ok, "Error: :unknown_tool"} =
             TestModel.ask(id, "delegate", %{message: ~s(call:["read_file",{"path":"a"}])})

    Norn.close(id)
  end

  test "a dependency can finish and unlock work while an unrelated sibling is still blocked" do
    options = [model: {Peer, parent: self()}]

    jobs = [
      %{id: "outline", prompt: "outline", options: options},
      %{id: "slow", prompt: "unrelated", options: options},
      %{id: "edit", prompt: "polish", depends_on: ["outline"], options: options}
    ]

    {:ok, task} = Norn.Team.async(jobs, max_concurrency: 2, notify: self())
    team = task.pid
    assert_receive {:ready, first, "outline"}, 1000
    assert_receive {:ready, blocked, "unrelated"}, 1000
    assert_receive {:norn_team, ^team, {:started, "outline", id}}, 1000
    assert_receive {:norn_team, ^team, {:started, "slow", slow_id}}, 1000
    refute_received {:norn_team, ^team, {:started, "edit", _}}
    send(first, :continue)
    assert_receive {:ready, next, prompt}, 1000
    assert prompt =~ "polish"
    assert prompt =~ ~s("outline":"outline")
    refute prompt =~ "unrelated"
    assert_receive {:norn_team, ^team, {:finished, "outline"}}
    assert_receive {:norn_team, ^team, {:started, "edit", edit_id}}
    assert {:error, :not_found} = Norn.info(id)
    assert Process.alive?(blocked)
    send(next, :continue)
    assert_receive {:norn_team, ^team, {:finished, "edit"}}, 1000
    assert Process.alive?(blocked)
    send(blocked, :continue)

    assert {:ok, %{"outline" => "outline", "slow" => "unrelated", "edit" => ^prompt}} =
             Task.await(task)

    assert_receive {:norn_team, ^team, :complete}
    for id <- [id, slow_id, edit_id], do: assert({:error, :not_found} = Norn.info(id))
  end

  test "failure in the second job stops a blocked first sibling without waiting for its result" do
    jobs = [
      %{id: "blocked", prompt: "please wait", options: [model: {Peer, parent: self()}]},
      %{id: "timeout", prompt: "wait", options: [model: TestModel, timeout: 100]},
      %{id: "never", prompt: "unreachable", depends_on: ["timeout"], options: [model: TestModel]}
    ]

    {:ok, task} = Norn.Team.async(jobs, notify: self(), max_concurrency: 2)
    assert_receive {:norn_team, _, {:started, "blocked", id}}, 1000
    assert_receive {:ready, worker, "please wait"}, 1000
    ref = Process.monitor(worker)
    assert {:error, {:job_failed, "timeout", :timeout}} = Task.await(task, 1500)
    assert_receive {:DOWN, ^ref, _, _, _}, 1000
    assert {:error, :not_found} = Norn.info(id)
    refute_received {:norn_team, _, {:started, "never", _}}
  end

  test "explicit cancellation and a group deadline both close all worker sessions" do
    for mode <- [:cancelled, :timeout] do
      jobs =
        for name <- ["one", "two"],
            do: %{id: name, prompt: "wait", options: [model: TestModel, timeout: nil]}

      opts = if mode == :timeout, do: [timeout: 250], else: []
      {:ok, task} = Norn.Team.async(jobs, [notify: self()] ++ opts)
      team = task.pid
      assert_receive {:norn_team, ^team, {:started, "one", first}}, 1000
      assert_receive {:norn_team, ^team, {:started, "two", second}}, 1000
      if mode == :cancelled, do: assert(:ok = Norn.Team.cancel(task))
      assert {:error, ^mode} = Task.await(task, 2500)
      assert_receive {:norn_team, ^team, {:stopped, ^mode}}
      for id <- [first, second], do: assert({:error, :not_found} = Norn.info(id))
    end
  end

  test "a coordinator crash cannot orphan a provider task" do
    jobs = [%{id: "work", prompt: "stay", options: [model: {Peer, parent: self()}]}]
    {:ok, task} = Norn.Team.async(jobs, notify: self())
    assert_receive {:norn_team, _, {:started, "work", id}}, 1000
    assert_receive {:ready, worker, "stay"}, 1000
    monitor = Process.monitor(worker)
    [{session, _}] = Registry.lookup(Norn.Registry, {:session, id})
    session_ref = Process.monitor(session)
    Process.exit(task.pid, :kill)
    assert {:exit, :killed} = Task.yield(task, 1000)
    assert_receive {:DOWN, ^session_ref, _, _, _}, 1000
    assert_receive {:DOWN, ^monitor, _, _, _}, 1000
    refute id in Norn.sessions()
  end

  test "caller death ends its entire group without affecting independent sessions" do
    me = self()
    {:ok, independent} = Norn.session(model: TestModel)
    on_exit(fn -> Norn.close(independent) end)

    owner =
      spawn(fn ->
        Norn.Team.run([%{id: "work", prompt: "wait", options: [model: TestModel]}], notify: me)
      end)

    assert_receive {:norn_team, team, {:started, "work", id}}, 1000
    ref = Process.monitor(team)
    Process.exit(owner, :kill)
    assert_receive {:norn_team, ^team, {:stopped, :owner_down}}, 1000
    assert_receive {:DOWN, ^ref, _, _, :normal}, 1000
    assert {:error, :not_found} = Norn.info(id)
    assert {:ok, "still here"} = Norn.prompt(independent, "still here")
  end

  @tag :tmp_dir
  test "validate effective grants, providers and shape before starting any job", %{tmp_dir: dir} do
    {:ok, env} = Norn.environment(dir)
    on_exit(fn -> Norn.close_environment(env) end)
    first = %{id: "first", prompt: "visible", options: [model: {Peer, parent: self()}]}

    for bad <- [
          :malformed,
          %{},
          %{first | id: "b", options: []},
          %{first | id: "b", options: [model: TestModel, store: nil, bogus: true]},
          %{first | id: "b", options: [environment: env, model: TestModel, mode: "agent"]},
          %{first | id: "b", options: [model: :not_a_provider]},
          %{first | id: "b", options: [model: TestModel, policy: %{"*" => :ask}]}
        ] do
      assert {:error, :invalid_plan} = Norn.Team.async([first, bad])
    end

    refute_received {:ready, _, _}
    assert {:error, :invalid_plan} = Norn.Team.async([first], timeout: -100)
    assert {:error, :invalid_plan} = Norn.Team.async([], [])
    assert {:error, :invalid_owner} = Norn.session(model: TestModel, owner: "bad")
  end

  @tag :tmp_dir
  test "unattended workers can read notes but stop before exposing credentials", %{tmp_dir: dir} do
    File.write!(Path.join(dir, "notes"), "ordinary")
    File.write!(Path.join(dir, ".env"), "private")
    {:ok, env} = Norn.environment(dir)
    on_exit(fn -> if Process.alive?(env), do: Norn.close_environment(env) end)

    opts = [model: TestModel, environment: env, tools: [Norn.Tools.Read]]

    run = fn path ->
      prompt = "call:" <> JSON.encode!(["read_file", %{path: path}])
      Norn.Team.run([%{id: "read", prompt: prompt, options: opts}])
    end

    assert {:ok, %{"read" => "ordinary"}} = run.("notes")
    assert {:error, {:job_failed, "read", :approval_required}} = run.(".env")
  end

  @tag :tmp_dir
  test "a managed workspace stays leased across serial jobs and closes at group exit", %{
    tmp_dir: dir
  } do
    {:ok, env} = Norn.environment(dir)
    ref = Process.monitor(env)

    opts = [
      model: TestModel,
      environment: env,
      managed_environment: true,
      tools: [Norn.Tools.Read]
    ]

    jobs = for name <- ["one", "two"], do: %{id: name, prompt: name, options: opts}
    assert {:ok, %{"one" => "one", "two" => "two"}} = Norn.Team.run(jobs, max_concurrency: 1)
    assert_receive {:DOWN, ^ref, _, _, :normal}, 1000
  end
end
