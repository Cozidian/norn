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
    assert {:ok, "ready\nexit status 0\n"} = ask(id, "run_command", %{command: "cat example.txt"})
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
end
