defmodule Norn.ContainerTest do
  use ExUnit.Case
  @moduletag :tmp_dir
  alias Norn.Tools
  import TestModel, only: [ask: 3]

  test "a remote Docker context fails before the workspace path reaches the engine", %{
    tmp_dir: tmp
  } do
    bin = Path.join(tmp, "docker")
    log = Path.join(tmp, "args")

    File.write!(bin, """
    #!/bin/sh
    echo "$*" >> "#{log}"
    echo ssh://remote.invalid
    """)

    File.chmod!(bin, 0o700)
    path = System.fetch_env!("PATH")
    System.put_env("PATH", tmp <> ":" <> path)
    on_exit(fn -> System.put_env("PATH", path) end)
    assert {:error, :local_docker_required} = Norn.environment(tmp, backend: :docker)
    assert File.read!(log) == "context inspect --format {{.Endpoints.docker.Host}}\n"
  end

  for engine <- [:podman, :docker] do
    describe "#{engine}" do
      @describetag engine
      @describetag engine: engine
      test "isolated mode includes worker shell and glob, excludes host programs", %{
        tmp_dir: tmp,
        engine: engine
      } do
        flags = %{
          "mode" => "isolated",
          "workspace" => tmp,
          "skills" => false,
          "container_engine" => to_string(engine)
        }

        assert {:ok, opts, env} = Norn.Options.build(flags, nil)
        on_exit(fn -> Norn.close_environment(env) end)
        {:ok, id} = Norn.session([model: TestModel] ++ opts)

        assert %{backend: ^engine, container: "norn-worker-" <> _ = worker} =
                 Norn.Environment.info(env)

        assert {:ok, %{"session" => %{"container" => ^worker}}} = Norn.Diagnostics.report(id)
        assert {:ok, "/workspace\n\nexit status 0\n"} = ask(id, "run_command", %{command: "pwd"})

        assert {:ok, _, nil} =
                 Norn.Options.build(
                   Map.merge(Map.drop(flags, ["workspace"]), %{"share" => id}),
                   nil
                 )

        other = if engine == :docker, do: "podman", else: "docker"

        assert {:error, :backend_mismatch} =
                 Norn.Options.build(
                   %{"share" => id, "mode" => "isolated", "container_engine" => other},
                   nil
                 )

        tools = Norn.info(id).tools
        assert "run_command" in tools
        refute "bash" in tools
        refute "run_host_command" in tools

        assert {:ok, "Created example.txt"} =
                 ask(id, "create_file", %{path: "example.txt", content: "ready"})

        assert {:ok, "example.txt"} = ask(id, "glob", %{pattern: "**/*.txt"})
        File.write!(Path.join(tmp, ".env"), "ready private")
        assert {:ok, "example.txt:1: ready"} = ask(id, "search", %{text: "ready"})

        assert {:ok, "ready\nexit status 0\n"} =
                 ask(id, "run_command", %{command: "cat example.txt"})

        assert {:ok, output} =
                 ask(id, "run_command", %{
                   command: "mkdir -p docs && echo demo > docs/test && ls -l docs"
                 })

        assert output =~ "test"
        assert File.read!(Path.join(tmp, "docs/test")) == "demo\n"
        assert File.stat!(Path.join(tmp, "docs/test")).uid == File.stat!(tmp).uid
        {:ok, [file | _]} = Norn.edits(id)
        assert :ok = Norn.undo(id, file.id)
        refute File.exists?(Path.join(tmp, "docs/test"))

        assert {:ok, _} =
                 ask(id, "replace_text", %{path: "example.txt", old: "ready", new: "set"})

        assert {:ok, [modified, created]} = Norn.edits(id)
        assert :ok = Norn.undo(id, modified.id)
        assert {:ok, "ready"} = ask(id, "read_file", %{path: "example.txt"})
        assert :ok = Norn.undo(id, created.id)
        refute File.exists?(Path.join(tmp, "example.txt"))
        assert {:error, :use_isolated_mode} = Norn.Access.configure(opts, "agent", false)
      end

      test "fork starts an isolated Elixir worker, shares its files, then stops", %{
        tmp_dir: tmp,
        engine: engine
      } do
        source = Path.join(tmp, "parent")
        File.mkdir!(source)
        {:ok, local} = Norn.environment(source)
        on_exit(fn -> Norn.close_environment(local) end)

        opts = [
          model: TestModel,
          environment: local,
          tools: [Tools.Read, Tools.Write, Tools.Shell]
        ]

        {:ok, id} = Norn.session(opts)
        ask(id, "create_file", %{path: "example.exs", content: ~s(IO.puts "Hei Åse")})
        {:ok, child} = Norn.fork(id, into: Path.join(tmp, "child"), backend: engine)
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
        tmp_dir: tmp,
        engine: engine
      } do
        {:ok, env} = Norn.environment(tmp, backend: engine)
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

        engine_name = Atom.to_string(engine)

        assert_receive {:norn, ^id, ^run,
                        {:job, %{id: job, status: "running", backend: ^engine_name}}},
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

      test "opening Isolated uses the preferred engine without changing existing local files", %{
        tmp_dir: tmp,
        engine: engine
      } do
        {:ok, id} = Norn.session(model: TestModel, container_engine: engine)
        on_exit(fn -> Norn.close(id) end)

        assert {:ok, ^id} =
                 Norn.Runtime.command(id, "permissions", %{
                   "workspace" => tmp,
                   "mode" => "isolated"
                 })

        assert {:ok, %{environment: %{backend: ^engine}}} = Norn.Runtime.command(id, "info", %{})
        assert {:ok, ^id} = Norn.Runtime.command(id, "permissions", %{"mode" => "read"})
        other = if engine == :docker, do: "podman", else: "docker"

        assert {:error, :backend_mismatch} =
                 Norn.Runtime.command(id, "permissions", %{
                   "mode" => "isolated",
                   "container_engine" => other
                 })

        refute "run_command" in Norn.info(id).tools

        assert {:error, :use_isolated_mode} =
                 Norn.Runtime.command(id, "permissions", %{"mode" => "agent"})

        assert {:ok, ^id} = Norn.Runtime.command(id, "permissions", %{"mode" => "isolated"})
        assert "run_command" in Norn.info(id).tools
      end
    end
  end
end
