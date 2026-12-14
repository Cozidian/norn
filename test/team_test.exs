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
end
