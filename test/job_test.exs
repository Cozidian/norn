defmodule Norn.JobTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "work")
    File.mkdir!(root)
    store = Path.join(dir, "store")
    {:ok, env} = Norn.environment(root)
    {:ok, id} = Norn.session(model: TestModel, mode: "agent", environment: env, store: store)
    {:ok, _} = Norn.attach(id)

    on_exit(fn ->
      Norn.close(id)
      if Process.alive?(env), do: Norn.close_environment(env)
    end)

    %{id: id, root: root, env: env, store: store}
  end

  defp start(id, command, timeout \\ 10_000) do
    args = %{"command" => command, "timeout_ms" => timeout}
    {:ok, run} = Norn.invoke(id, "start_job", args)
    assert_receive {:norn, ^id, ^run, {:approval, ticket, "start_job", ^args}}, 1000
    assert :ok = Norn.decide(id, ticket, :allow)
    assert_receive {:norn, ^id, ^run, {:finished, {:ok, json}}}, 2000
    JSON.decode!(json)["id"]
  end

  defp eventually(fun, attempts \\ 150)
  defp eventually(_, 0), do: flunk("Condition was never observed")

  defp eventually(fun, left) do
    if fun.() do
      :ok
    else
      Process.sleep(15)
      eventually(fun, left - 1)
    end
  end

  test "standalone tools use normal validation and approvals without calling the model", c do
    id = c.id
    args = %{"command" => "printf should-never-run > file"}

    assert {:error, :invalid_arguments} =
             Norn.invoke(id, "start_job", Map.put(args, "timeout_ms", -1))

    assert {:error, :unknown_tool} = Norn.invoke(id, "absent", %{})
    assert {:ok, run} = Norn.invoke(id, "start_job", args)
    assert_receive {:norn, ^id, ^run, {:approval, ticket, "start_job", ^args}}, 1000
    assert {:error, :denied} = Norn.launch_job(id, run, args)
    assert {:error, :tool_only} = Norn.steer(id, "please run")
    assert {:error, :busy} = Norn.invoke(id, "list_jobs", %{})
    assert :ok = Norn.decide(id, ticket, :deny)
    assert_receive {:norn, ^id, ^run, {:finished, {:error, :denied}}}, 1000
    assert {:error, :stale_request} = Norn.decide(id, ticket, :allow)
    assert {:error, :denied} = Norn.launch_job(id, run, args)
    assert {:ok, []} = Norn.jobs(id)
    assert %{history: [], usage: %{reports: 0}} = Norn.info(id)
    refute File.exists?(Path.join(c.root, "file"))
  end

  test "background work leaves the session and shared workspace responsive", c do
    id = c.id
    job = start(id, "printf working; while [ ! -e go ]; do sleep .05; done; echo done")

    eventually(fn ->
      match?({:ok, %{status: "running", output: "working"}}, Norn.job(id, job))
    end)

    assert :ok = Norn.detach(id)
    assert {:ok, %{jobs: [%{id: ^job, status: "running"}]}} = Norn.attach(id)
    assert {:ok, "separate request"} = Norn.prompt(id, "separate request")
    assert {:ok, other} = Norn.branch(id)
    assert {:error, :unknown_job} = Norn.job(other, job)
    assert {:error, :unknown_job} = Norn.stop_job(other, job)
    assert {:error, :jobs_running} = Norn.permissions(id, environment: c.env, mode: "read")

    assert {:ok, "Created go"} =
             Norn.Environment.execute(c.env, "create_file", %{"path" => "go", "content" => ""})

    assert_receive {:norn, ^id, _, {:job, %{id: ^job, status: "completed", exit_code: 0}}}, 3000
    assert {:ok, %{clipped: false, output: "workingdone\n"}} = Norn.job(id, job)
    assert :ok = Norn.permissions(id, environment: c.env, mode: "read")
    assert {:error, :unknown_tool} = Norn.invoke(id, "start_job", %{"command" => "true"})
    assert {:error, :job_finished} = Norn.stop_job(id, job)
  end

  test "jobs respect explicit denials and never cross workspace forks", c do
    {:ok, id} =
      Norn.session(
        model: TestModel,
        mode: "agent",
        environment: c.env,
        policy: %{"bash" => :deny, "start_job" => :allow}
      )

    assert Norn.info(id).permissions["start_job"] == :deny
    assert {:ok, "Error: :denied"} = TestModel.ask(id, "start_job", %{command: "true"})
    {:ok, child} = Norn.fork(c.id, into: Path.join(c.tmp_dir, "fork"))
    info = Norn.info(child)
    on_exit(fn -> Norn.close_environment(info.environment) end)
    refute "start_job" in info.tools
    assert {:error, :unknown_tool} = Norn.invoke(child, "start_job", %{"command" => "true"})
  end

  test "a failed command retains a bounded tail and exit code without automatic journal output",
       c do
    File.write!(
      Path.join(c.root, "sample"),
      String.duplicate("x", 1_000_000) <> "private fixture tail"
    )

    job = start(c.id, "cat sample; printf 'late stderr' >&2; exit 17")

    assert {:ok, %{output: text, bytes: n, clipped: true, status: "failed", exit_code: 17}} =
             Norn.job(c.id, job, 4000)

    assert byte_size(text) == 65_536
    assert n == 1_000_031
    assert String.ends_with?(text, "private fixture taillate stderr")
    assert %{history: [], command_count: 1} = Norn.info(c.id)
    refute File.read!(Path.join(c.store, c.id <> ".jsonl")) =~ "private fixture tail"
    assert :ok = Norn.close(c.id)
    assert {:ok, id} = Norn.recover(c.id, model: TestModel, store: c.store)
    assert {:ok, %{status: "failed", exit_code: 17} = summary} = Norn.job(id, job)
    refute Map.has_key?(summary, :output)
    assert Norn.info(id).history == []
  end

  test "model tools can launch, list, inspect and request cancellation", c do
    id = c.id

    task =
      Task.async(fn -> TestModel.ask(id, "start_job", %{command: "echo ready; sleep 30"}) end)

    assert_receive {:norn, ^id, _, {:approval, key, "start_job", _}}, 1000
    :ok = Norn.decide(id, key, :allow)
    {:ok, response} = Task.await(task)
    %{"id" => job} = JSON.decode!(response)
    {:ok, json} = TestModel.ask(id, "list_jobs", %{})
    assert [%{"id" => ^job, "status" => "running"}] = JSON.decode!(json)

    eventually(fn ->
      {:ok, json} = TestModel.ask(id, "job_output", %{id: job, wait_ms: 100})
      JSON.decode!(json)["output"] == "ready\n"
    end)

    stop = Task.async(fn -> TestModel.ask(id, "stop_job", %{id: job}) end)
    assert_receive {:norn, ^id, _, {:approval, ticket, "stop_job", %{"id" => ^job}}}, 1000
    :ok = Norn.decide(id, ticket, :allow)
    assert {:ok, "Stopping " <> ^job} = Task.await(stop)
    assert {:ok, %{status: "cancelled"}} = Norn.job(id, job, 3000)
  end

  test "timeouts and explicit cancellation end the command's process group", c do
    for mode <- [:timeout, :cancel] do
      name = to_string(mode)
      command = "(trap '' TERM; sleep 0.9; echo survived > #{name}) & echo ready; wait"
      job = start(c.id, command, if(mode == :timeout, do: 400, else: 5000))
      eventually(fn -> match?({:ok, %{output: "ready\n"}}, Norn.job(c.id, job)) end)
      if mode == :cancel, do: assert(:ok = Norn.stop_job(c.id, job))
      status = if mode == :timeout, do: "timed_out", else: "cancelled"
      assert {:ok, %{status: ^status, exit_code: nil}} = Norn.job(c.id, job, 3000)
    end

    Process.sleep(1000)
    refute File.exists?(Path.join(c.root, "timeout"))
    refute File.exists?(Path.join(c.root, "cancel"))
  end

  test "a killed session releases its jobs and recovery never replays the commands", c do
    job = start(c.id, "echo ready; sleep .9; echo survived > orphan")
    eventually(fn -> match?({:ok, %{output: "ready\n"}}, Norn.job(c.id, job)) end)
    [{pid, _}] = Registry.lookup(Norn.Registry, {:session, c.id})
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}, 1000
    assert {:ok, id} = Norn.recover(c.id, model: TestModel, store: c.store)
    assert {:ok, [%{id: ^job, status: "interrupted"}]} = Norn.jobs(id)
    assert {:ok, "ok"} = Norn.prompt(id, "ok")
    Process.sleep(1100)
    refute File.exists?(Path.join(c.root, "orphan"))
  end

  test "four active jobs are bounded and a crashed worker cannot take its session down", c do
    id = c.id
    jobs = for _ <- 1..4, do: start(id, "echo ready; sleep 20")
    assert {:ok, run} = Norn.invoke(id, "start_job", %{"command" => "echo overflow"})
    assert_receive {:norn, ^id, ^run, {:approval, key, "start_job", _}}, 1000
    assert :ok = Norn.decide(id, key, :allow)
    assert_receive {:norn, ^id, ^run, {:finished, {:error, :job_limit}}}, 1000
    [victim | rest] = jobs
    [{pid, _}] = Registry.lookup(Norn.Registry, {:session, id})
    worker = GenServer.call(pid, {:job_pid, victim})
    Process.exit(worker, :kill)
    assert_receive {:norn, ^id, _, {:job, %{id: ^victim, status: "interrupted"}}}, 2000
    assert {:ok, "here"} = Norn.prompt(id, "here")
    assert {:ok, list} = Norn.jobs(id)
    assert length(list) == 4
    assert Enum.count(list, &(&1.status == "running")) == 3
    for job <- rest, do: assert(:ok = Norn.stop_job(id, job))
    for job <- rest, do: assert({:ok, %{status: "cancelled"}} = Norn.job(id, job, 3000))
  end

  test "a fast exit always leaves a readable result during the handoff", c do
    for i <- 1..18 do
      job = start(c.id, "printf '#{i}'")
      waiter = Task.async(fn -> Norn.job(c.id, job, 1500) end)

      eventually(fn ->
        assert {:ok, result} = Norn.job(c.id, job)
        result.status == "completed"
      end)

      expected = to_string(i)
      assert {:ok, %{status: "completed", output: ^expected}} = Task.await(waiter)
    end

    assert {:ok, recent} = Norn.jobs(c.id)
    assert length(recent) == 16
    assert {:ok, recovered} = Norn.Journal.restore(c.store, c.id)
    assert Norn.JobSet.list(recovered.jobs) == recent
  end
end
