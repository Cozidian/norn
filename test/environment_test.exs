defmodule Norn.EnvironmentTest do
  use ExUnit.Case, async: true
  alias Norn.{Environment, Tools}
  import TestModel, only: [ask: 3]
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "source")
    File.mkdir!(root)
    {:ok, env} = Norn.environment(root)
    {:ok, id} = Norn.session(model: TestModel, environment: env, tools: [Tools.Read, Tools.Write])
    on_exit(fn -> if Process.alive?(env), do: Norn.close_environment(env) end)
    %{env: env, id: id, root: root, dest: Path.join(tmp, "dest")}
  end

  test "two conversations share a workspace and closing one leaves the other running", c do
    assert {:error, {:already_started, env}} = Norn.environment(c.root)
    assert env == c.env
    {:ok, reader} = Norn.session(model: TestModel, environment: env, tools: [Tools.Read])
    assert {:ok, "Created a/b.md"} = ask(c.id, "create_file", %{path: "a/b.md", content: "Norn"})
    assert [] = Norn.info(reader).history
    assert :ok = Norn.close(c.id)
    assert {:ok, "Norn"} = ask(reader, "read_file", %{path: "a/b.md"})
    assert {:ok, "Error: :unknown_tool"} = ask(reader, "create_file", %{path: "x", content: "y"})
    {:ok, _} = Norn.attach(reader)
    Norn.close_environment(env)
    assert_receive {:norn, ^reader, nil, :closed}
  end

  test "fork inherits completed conversation and uncommitted files, then diverges", c do
    File.mkdir!(Path.join(c.root, ".git"))
    File.ln_s!("/tmp", Path.join(c.root, "link"))
    ask(c.id, "create_file", %{path: "brief.md", content: "Hello Åse"})
    {:ok, alt} = Norn.fork(c.id, into: c.dest)
    assert Norn.info(c.id).history == Norn.info(alt).history
    assert {:ok, "brief.md"} = ask(alt, "list_files", %{path: "."})

    assert {:ok, "Updated brief.md"} =
             ask(alt, "replace_text", %{path: "brief.md", old: "Åse", new: "Zoë"})

    assert {:ok, "Hello Åse"} = ask(c.id, "read_file", %{path: "brief.md"})
    assert {:ok, "Hello Zoë"} = ask(alt, "read_file", %{path: "brief.md"})
    Norn.close_environment(Norn.info(alt).environment)
    assert File.read!(Path.join(c.dest, "brief.md")) == "Hello Zoë"
  end

  test "an empty fork retains system instructions and no user transcript", c do
    {:ok, id} = Norn.session(model: TestModel, system: "editor", environment: c.env)
    Norn.prompt(id, "original")
    {:ok, fork} = Norn.fork(id, context: :empty, into: c.dest)
    assert [%{role: :system, content: "editor"}] = Norn.info(fork).history
    Norn.close_environment(Norn.info(fork).environment)
  end

  test "no clobbering, ambiguous edits or stale writes", c do
    args = %{path: "a.txt", content: "cat cat"}
    ask(c.id, "create_file", args)
    assert {:ok, "Error: :eexist"} = ask(c.id, "create_file", args)

    assert {:ok, "Error: :ambiguous_match"} =
             ask(c.id, "replace_text", %{path: "a.txt", old: "cat", new: "z"})

    calls =
      for _ <- 1..2 do
        Task.async(fn ->
          Environment.execute(c.env, "replace_text", %{
            "path" => "a.txt",
            "old" => "cat cat",
            "new" => "bat"
          })
        end)
      end

    assert Enum.sort(Task.await_many(calls)) == [
             {:error, :text_not_found},
             {:ok, "Updated a.txt"}
           ]
  end

  test "directory boundaries, special cases and host shell", c do
    File.ln_s!(c.tmp_dir, Path.join(c.root, "escape"))

    for path <- ["../escape.txt", "/etc/hosts", "escape/other", "a/../../x"] do
      assert {:error, _} =
               Environment.execute(c.env, "create_file", %{"path" => path, "content" => "x"})

      assert {:error, _} = Environment.execute(c.env, "read_file", %{"path" => path})
    end

    File.write!(Path.join(c.root, "binary"), <<0, 255>>)
    assert {:ok, "Error: :not_text"} = ask(c.id, "read_file", %{path: "binary"})

    assert {:error, :podman_required} =
             Tools.Shell.call("run_command", %{"command" => "pwd"}, c.env)

    assert {:error, :recursive_snapshot} = Norn.fork(c.id, into: Path.join(c.root, "child"))
    assert {:error, :eexist} = Norn.fork(c.id, into: c.tmp_dir)
    assert {:error, :symlink} = Norn.fork(c.id, into: Path.join(c.root, "escape/copy"))
  end

  test "a newly joined managed chat cannot take over the SDK workspace", c do
    File.write!(Path.join(c.root, "existing"), "still here")
    {:ok, chat} = Norn.session(model: TestModel)

    assert {:ok, ^chat} =
             Norn.Runtime.command(chat, "permissions", %{"mode" => "read", "workspace" => c.root})

    assert Norn.info(chat).environment == c.env
    assert :ok = Environment.close_if_unused(c.env)
    :ok = Norn.close(chat)
    assert {:ok, "still here"} = ask(c.id, "read_file", %{path: "existing"})
    :ok = Norn.close(c.id)
    assert Environment.info(c.env).root == Path.expand(c.root)
    assert Process.alive?(c.env)
  end

  test "a reader holds an auto-closing workspace after the original chat leaves", c do
    path = Path.join(c.tmp_dir, "shared")
    File.mkdir!(path)
    File.write!(Path.join(path, "hello"), "shared")
    {:ok, env} = Norn.environment(path)
    ref = Process.monitor(env)
    {:ok, owner} = Norn.session(model: TestModel, environment: env, managed_environment: true)
    {:ok, reader} = Norn.session(model: TestModel, environment: env, tools: [Tools.Read])
    assert :ok = Environment.close_if_unused(env)
    assert :ok = Norn.close(owner)
    assert {:ok, "shared"} = ask(reader, "read_file", %{path: "hello"})
    assert :ok = Norn.close(reader)
    assert_receive {:DOWN, ^ref, _, _, :normal}, 1000
    assert :ok = Norn.close_environment(env)
  end

  test "subscribing to a busy workspace never waits on its command mailbox", c do
    :ok = :sys.suspend(c.env)

    try do
      caller = Task.async(fn -> Norn.Client.subscribe(:local, c.id, history: :recent) end)
      assert {:ok, %{environment: %{backend: :local, root: root}}, _} = Task.await(caller, 1000)
      assert root == Path.expand(c.root)
    after
      :sys.resume(c.env)
    end
  end
end
