defmodule Norn.PodmanTest do
  use ExUnit.Case
  @moduletag :podman
  @moduletag :tmp_dir
  alias Norn.Tools
  import TestModel, only: [ask: 3]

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
