defmodule Norn.PodmanTest do
  use ExUnit.Case
  @moduletag :podman
  @moduletag :tmp_dir
  alias Norn.Tools
  import TestModel, only: [ask: 3]

  test "isolated mode includes worker shell and glob, excludes host programs", %{tmp_dir: tmp} do
    flags = %{"mode" => "isolated", "workspace" => tmp, "skills" => false}
    assert {:ok, opts, env} = Norn.Options.build(flags, nil)
    on_exit(fn -> Norn.close_environment(env) end)
    {:ok, id} = Norn.session([model: TestModel] ++ opts)
    tools = Norn.info(id).tools
    assert "run_command" in tools
    refute "bash" in tools
    refute "run_host_command" in tools

    assert {:ok, "Created example.txt"} =
             ask(id, "create_file", %{path: "example.txt", content: "ready"})

    assert {:ok, "example.txt"} = ask(id, "glob", %{pattern: "**/*.txt"})
    File.write!(Path.join(tmp, ".env"), "ready private")
    assert {:ok, "example.txt:1: ready"} = ask(id, "search", %{text: "ready"})
    assert {:ok, "ready\nexit status 0\n"} = ask(id, "run_command", %{command: "cat example.txt"})

    assert {:ok, output} =
             ask(id, "run_command", %{
               command: "mkdir -p docs && echo demo > docs/test && ls -l docs"
             })

    assert output =~ "test"
    assert File.read!(Path.join(tmp, "docs/test")) == "demo\n"
    {:ok, [file | _]} = Norn.edits(id)
    assert :ok = Norn.undo(id, file.id)
    refute File.exists?(Path.join(tmp, "docs/test"))
    assert {:ok, _} = ask(id, "replace_text", %{path: "example.txt", old: "ready", new: "set"})
    assert {:ok, [modified, created]} = Norn.edits(id)
    assert :ok = Norn.undo(id, modified.id)
    assert {:ok, "ready"} = ask(id, "read_file", %{path: "example.txt"})
    assert :ok = Norn.undo(id, created.id)
    refute File.exists?(Path.join(tmp, "example.txt"))
    assert {:error, :use_isolated_mode} = Norn.Access.configure(opts, "agent", false)
  end

  test "fork starts an isolated Elixir worker, shares its files, then stops", %{tmp_dir: tmp} do
    source = Path.join(tmp, "parent")
    File.mkdir!(source)
    {:ok, local} = Norn.environment(source)
    on_exit(fn -> Norn.close_environment(local) end)
    opts = [model: TestModel, environment: local, tools: [Tools.Read, Tools.Write, Tools.Shell]]
    {:ok, id} = Norn.session(opts)
    ask(id, "create_file", %{path: "example.exs", content: ~s(IO.puts "Hei Åse")})
    {:ok, child} = Norn.fork(id, into: Path.join(tmp, "child"), backend: :podman)
    worker = Norn.info(child).environment
    on_exit(fn -> if Process.alive?(worker), do: Norn.close_environment(worker) end)
    {:ok, reader} = Norn.session(environment: worker, model: TestModel, tools: [Tools.Read])

    assert {:ok, "Updated example.exs"} =
             ask(child, "replace_text", %{path: "example.exs", old: "Åse", new: "Sølvi"})

    assert {:ok, ~s(IO.puts "Hei Sølvi")} = ask(reader, "read_file", %{path: "example.exs"})
    assert {:ok, "Error: :unknown_tool"} = ask(reader, "run_command", %{command: "pwd"})

    assert {:ok, "Hei Sølvi\n\nexit status 0\n"} =
             ask(child, "run_command", %{command: "elixir example.exs"})

    assert {:ok, ~s(IO.puts "Hei Åse")} = ask(id, "read_file", %{path: "example.exs"})
    Norn.close_environment(worker)
    refute Process.alive?(worker)
  end

  test "an isolated background job uses its own worker and never inherits the host shell", %{
    tmp_dir: tmp
  } do
    {:ok, env} = Norn.environment(tmp, backend: :podman)
    on_exit(fn -> if Process.alive?(env), do: Norn.close_environment(env) end)
    {:ok, id} = Norn.session(model: TestModel, mode: "isolated", environment: env)
    {:ok, info} = Norn.attach(id)
    assert "start_container_job" in info.tools
    refute "start_job" in info.tools
    assert {:error, :unknown_tool} = Norn.invoke(id, "start_job", %{"command" => "true"})

    command =
      "pwd; ls /sys/class/net; echo waiting > ready; while [ ! -f done ]; do sleep .05; done; echo finished"

    assert {:ok, run} = Norn.Runtime.command(id, "start_job", %{"command" => command})

    assert_receive {:norn, ^id, ^run,
                    {:approval, key, "start_container_job", %{"command" => ^command}}},
                   3000

    :ok = Norn.decide(id, key, :allow)

    assert_receive {:norn, ^id, ^run, {:job, %{id: job, status: "running", backend: "podman"}}},
                   3000

    assert_receive {:norn, ^id, ^run, {:finished, {:ok, _}}}, 3000

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(50)
             File.exists?(Path.join(tmp, "ready"))
           end)

    assert {:ok, "waiting\n"} = ask(id, "read_file", %{path: "ready"})
    assert {:ok, "Created done"} = ask(id, "create_file", %{path: "done", content: "yes"})
    assert {:ok, %{status: "completed", output: output}} = Norn.job(id, job, 5000)
    assert output =~ "/workspace\nlo\nfinished"

    cmd = "trap '' TERM; echo ready > cancel; sleep 1.4; echo survived > orphan"
    {:ok, run} = Norn.Runtime.command(id, "start_job", %{"command" => cmd})
    assert_receive {:norn, ^id, ^run, {:approval, key, "start_container_job", _}}, 3000
    :ok = Norn.decide(id, key, :allow)
    assert_receive {:norn, ^id, ^run, {:job, %{id: job, status: "running"}}}, 3000

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(50)
             File.exists?(Path.join(tmp, "cancel"))
           end)

    assert :ok = Norn.stop_job(id, job)
    assert {:ok, %{status: "cancelled"}} = Norn.job(id, job, 5000)
    Process.sleep(1500)
    refute File.exists?(Path.join(tmp, "orphan"))
    assert {:ok, "yes"} = ask(id, "read_file", %{path: "done"})
  end
end
