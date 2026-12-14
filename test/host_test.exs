defmodule Norn.HostTest do
  use ExUnit.Case, async: true
  alias Norn.Tools.Host
  @moduletag :tmp_dir

  test "host commands require explicit grants and an exact, non-reusable decision" do
    printf = System.find_executable("printf")
    {:ok, tools} = Host.configure([printf])
    args = %{program: printf, arguments: ["%s", "literal $HOME ; echo ignored"]}

    {:ok, id} =
      Norn.session(model: TestModel, tools: tools, policy: %{"run_host_command" => :allow})

    on_exit(fn -> Norn.close(id) end)
    Norn.attach(id)

    for choice <- [:deny, :allow] do
      task = Task.async(fn -> TestModel.ask(id, "run_host_command", args) end)
      assert_receive {:norn, ^id, _, {:approval, key, "run_host_command", actual}}, 1500
      assert actual["program"] == printf
      assert actual["arguments"] == args.arguments
      assert Host.decision("run_host_command", key, "y") == :deny
      assert Host.decision("run_host_command", key, "allow " <> key) == :allow
      assert :ok = Norn.decide(id, key, choice)
      assert {:error, :stale_request} = Norn.decide(id, key, :allow)

      case choice do
        :deny -> assert {:ok, "Error: :denied"} = Task.await(task)
        :allow -> assert {:ok, "literal $HOME ; echo ignored\nexit status 0"} = Task.await(task)
      end
    end

    assert {:ok, "Error: :invalid_arguments"} =
             TestModel.ask(id, "run_host_command", %{args | program: "/other"})
  end

  test "CLI policy cannot auto-approve the host, and isolation excludes host programs", c do
    {:ok, flags, []} =
      Norn.Options.parse([
        "--host-command",
        "printf",
        "--host-command",
        "true",
        "--policy",
        ~s({"run_host_command":"allow"}),
        "--no-skills"
      ])

    assert {:ok, opts, nil} = Norn.Options.build(flags, nil)
    assert opts[:policy]["run_host_command"] == :ask

    assert {:error, :host_requires_local_session} =
             Norn.Options.build(Map.put(flags, "podman", true), nil)

    assert {:ok, opts, nil} = Norn.Options.build(Map.put(flags, "policy", %{"*" => "deny"}), nil)
    assert opts[:policy]["run_host_command"] == :deny
    {:ok, env} = Norn.environment(Path.join(c.tmp_dir, "source") |> mkdir())
    {:ok, id} = Norn.session(model: TestModel, tools: opts[:tools], environment: env)
    {:ok, child} = Norn.fork(id, into: Path.join(c.tmp_dir, "fork"))
    refute "run_host_command" in Norn.info(child).tools
    Norn.close_environment(Norn.info(child).environment)
    Norn.close_environment(env)
  end

  defp mkdir(path) do
    File.mkdir!(path)
    path
  end
end
