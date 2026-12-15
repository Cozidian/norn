defmodule Norn.AccessTest do
  use ExUnit.Case
  alias Norn.{Options, Memory}
  @moduletag :tmp_dir

  defmodule Probe do
    def chat(messages, tools, opts) do
      case List.last(messages) do
        %{content: "call:" <> _ = request, role: :user} ->
          [text | _] = String.split(request, "\n\nSaved preferences", parts: 2)
          TestModel.chat([%{content: text, role: :user}], tools, opts)

        _ ->
          TestModel.chat(messages, tools, opts)
      end
    end
  end

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "root")
    File.mkdir!(root)
    previous = System.get_env("NORN_HOME")
    System.put_env("NORN_HOME", Path.join(dir, "private"))

    on_exit(fn ->
      if previous, do: System.put_env("NORN_HOME", previous), else: System.delete_env("NORN_HOME")
    end)

    %{root: root}
  end

  defp session(root, mode, extras \\ %{}) do
    {:ok, opts, env} =
      Options.build(
        Map.merge(%{"mode" => mode, "workspace" => root, "skills" => false}, extras),
        nil
      )

    {:ok, id} = Norn.session([model: Probe] ++ opts)
    on_exit(fn -> if Process.alive?(env), do: Norn.close_environment(env) end)
    Norn.attach(id)
    {id, opts}
  end

  defp decide(id, tool, args, decision) do
    task = Task.async(fn -> TestModel.ask(id, tool, args) end)
    assert_receive {:norn, ^id, _, {:approval, key, ^tool, actual}}, 2000
    assert actual == JSON.decode!(JSON.encode!(args))
    assert :ok = Norn.decide(id, key, decision)
    Task.await(task, 10_000)
  end

  test "agent reads freely, uses bounded globs and reviews sensitive files and shell scripts",
       c do
    File.mkdir_p!(Path.join(c.root, "a/b"))
    File.write!(Path.join(c.root, "a/b/x.md"), "Hi")
    File.write!(Path.join(c.root, "z.md"), "Root")
    File.ln_s!("a", Path.join(c.root, "link"))

    {id, opts} =
      session(c.root, "agent", %{"policy" => %{"bash" => "allow", "create_file" => "allow"}})

    assert {:ok, "a/b/x.md\nz.md"} = TestModel.ask(id, "glob", %{pattern: "**/*.md"})
    assert {:ok, "a/b/x.md"} = TestModel.ask(id, "glob", %{pattern: "a/?/*.md"})
    assert {:ok, "Error: :invalid_path"} = TestModel.ask(id, "glob", %{pattern: "../*"})
    assert {:ok, "Hi"} = TestModel.ask(id, "read_file", %{path: "a/b/x.md"})

    assert {:ok, "Error: :denied"} =
             decide(id, "create_file", %{path: ".env", content: "No"}, :deny)

    refute File.exists?(Path.join(c.root, ".env"))

    assert {:ok, "Created note"} =
             TestModel.ask(id, "create_file", %{path: "note", content: "Yes"})

    assert {:ok, "Error: :denied"} = decide(id, "bash", %{command: "touch denied"}, :deny)
    refute File.exists?(Path.join(c.root, "denied"))
    assert {:ok, "Yes\nexit status 0"} = TestModel.ask(id, "bash", %{command: "cat note"})
    assert Norn.info(id).command_count == 1
    {:ok, read} = Norn.Access.configure(opts, "read", false)
    assert :ok = Norn.permissions(id, read)
    assert {:ok, "Error: :unknown_tool"} = TestModel.ask(id, "bash", %{command: "pwd"})
    assert "create_file" not in Norn.info(id).tools
    {:ok, chat} = Norn.Access.configure(read, "chat", false)
    assert :ok = Norn.permissions(id, chat)
    assert Norn.info(id).tools == []
    assert {:error, :workspace_required} = Norn.submit(id, "x", files: ["note"])
  end

  test "child is discoverable by its parent only, with an independent workspace and explicit import",
       c do
    {id, _} = session(c.root, "agent")
    {:ok, other} = Norn.branch(id)
    assert Norn.children(id) == []
    assert {:ok, "Error: :denied"} = decide(id, "create_environment", %{name: "test"}, :deny)
    assert Norn.children(id) == []
    assert {:ok, response} = decide(id, "create_environment", %{name: "review"}, :allow)
    %{"id" => child} = JSON.decode!(response)
    info = Norn.info(child)
    root = Norn.Environment.info(info.environment).root

    assert Path.dirname(root) == System.tmp_dir!() and
             String.starts_with?(Path.basename(root), "norn-review-n_")

    on_exit(fn ->
      if Process.alive?(info.environment), do: Norn.close_environment(info.environment)
      File.rm_rf!(root)
    end)

    assert info.history == []
    assert info.origin == id
    refute "bash" in info.tools
    assert Norn.children(id) == [child]
    assert {:ok, listing} = TestModel.ask(id, "list_environments", %{})
    assert [%{"id" => ^child, "status" => "idle"}] = JSON.decode!(listing)
    assert {:ok, "Error: :not_a_child"} = TestModel.ask(other, "environment_diff", %{id: child})
    File.write!(Path.join(root, "new.txt"), "example")
    refute File.exists?(Path.join(c.root, "new.txt"))
    assert {:ok, diff} = TestModel.ask(id, "environment_diff", %{id: child})
    assert diff =~ "example"
    assert {:ok, ["new.txt"]} = Norn.merge(child, ["new.txt"])
    assert File.read!(Path.join(c.root, "new.txt")) == "example"
    assert :ok = Norn.close(child)
    assert Norn.children(id) == []
    refute child in Norn.sessions()
  end

  test "persistent memory is private, explicitly enabled, scoped and separate from history", c do
    {id, opts} = session(c.root, "agent", %{"memory" => true})
    env = opts[:environment]
    global = %{scope: "global", key: "format", text: "prefer concise"}
    project = %{scope: "project", key: "tests", text: "run mix"}
    assert {:ok, "Error: :denied"} = decide(id, "memory_write", global, :deny)
    assert {:ok, []} = Memory.recall(env, "")
    assert {:ok, "Saved global note format"} = decide(id, "memory_write", global, :allow)
    assert {:ok, "Saved project note tests"} = decide(id, "memory_write", project, :allow)
    {:ok, dir} = Memory.directory("global", env)
    assert Bitwise.band(File.stat!(Path.join(dir, "format.md")).mode, 0o777) == 0o600
    assert {:error, :invalid_note_key} = Memory.save("global", env, "../escape", "no")

    assert {:error, :invalid_note} =
             Memory.save("global", env, "large", String.duplicate("a", 2049))

    File.ln_s!("format.md", Path.join(dir, "alias.md"))
    assert {:error, :invalid_note} = Memory.save("global", env, "alias", "changed")
    assert {:ok, [%{key: "format"}]} = Memory.recall(nil, "CONCISE")
    {:ok, alt} = Norn.fork(id, into: Path.join(c.tmp_dir, "fork"), context: :empty)
    fork = Norn.info(alt).environment
    on_exit(fn -> Norn.close_environment(fork) end)
    assert {:ok, [%{key: "format"}]} = Memory.recall(fork, "")
    {:ok, again} = Norn.session([model: TestModel] ++ opts)
    assert {:ok, answer} = Norn.prompt(again, "hello")
    assert answer =~ "prefer concise"
    assert answer =~ "run mix"
    assert [%{content: "hello"}, _] = Norn.info(again).history

    assert {:ok, "Forgot project note tests"} =
             decide(id, "memory_forget", %{scope: "project", key: "tests"}, :allow)

    assert {:ok, []} = Memory.recall(env, "run mix")
    {:ok, unaware} = Norn.session(model: TestModel, environment: env)
    assert {:ok, "hello"} = Norn.prompt(unaware, "hello")

    assert {:error, :ephemeral_memory} =
             Options.build(%{"memory" => true, "ephemeral" => true}, nil)
  end

  test "denials cannot be overridden by Agent, attachment reads, or memory recall", c do
    {id, opts} = session(c.root, "agent", %{"memory" => true, "policy" => %{"*" => "deny"}})
    :ok = Memory.save("global", opts[:environment], "note", "hidden")
    assert {:ok, "hi"} = Norn.prompt(id, "hi")
    assert {:ok, "Error: :denied"} = TestModel.ask(id, "bash", %{command: "pwd"})
    assert {:ok, "Error: :denied"} = TestModel.ask(id, "memory_search", %{query: ""})
    refute_received {:norn, _, _, {:approval, _, _, _}}
  end

  test "only the direct writable parent can accept changes, including an explicit deny", c do
    {id, _} = session(c.root, "agent", %{"policy" => %{"apply_patch" => "deny"}})
    path = Path.join(c.tmp_dir, "child")
    {:ok, child} = Norn.fork(id, into: path)
    env = Norn.info(child).environment
    on_exit(fn -> if Process.alive?(env), do: Norn.close_environment(env) end)
    File.write!(Path.join(path, "added"), "new")
    assert {:ok, [%{state: :created}]} = Norn.diff(id, child)
    assert {:error, :parent_read_only} = Norn.merge(id, child, ["added"])
    assert {:error, :parent_read_only} = Norn.merge(child, ["added"])
    assert {:error, :denied} = Norn.Environment.changes(env, ["added"])
    assert {:error, :not_a_child} = Norn.import_changes(id, child, env, ["added"])
    refute File.exists?(Path.join(c.root, "added"))
  end

  test "a new session and memory changes use the actual fork grants", c do
    previous = Application.get_env(:norn, :providers, %{})
    Application.put_env(:norn, :providers, Map.put(previous, "probe", Probe))
    on_exit(fn -> Application.put_env(:norn, :providers, previous) end)
    {:ok, env} = Norn.environment(c.root)
    on_exit(fn -> if Process.alive?(env), do: Norn.close_environment(env) end)

    {:ok, id} =
      Norn.session(model: Probe, mode: "agent", environment: env, store: Norn.Journal.store())

    path = Path.join(c.tmp_dir, "fork")
    {:ok, child} = Norn.fork(id, into: path)
    fork = Norn.info(child).environment
    on_exit(fn -> if Process.alive?(fork), do: Norn.close_environment(fork) end)
    assert {:ok, ^child} = Norn.Runtime.command(child, "memory", %{"enabled" => true})
    assert "memory_search" in Norn.info(child).tools
    refute "bash" in Norn.info(child).tools

    assert {:ok, other} =
             Norn.Runtime.command(child, "new_session", %{
               "provider" => "probe",
               "model" => "test"
             })

    assert Norn.info(other).environment == fork
    assert Norn.info(other).permissions == Norn.info(child).permissions
    assert {:ok, ^other} = Norn.Runtime.command(other, "permissions", %{"mode" => "read"})
    assert {:ok, ^other} = Norn.memory(other, false)
    assert {:ok, ^other} = Norn.memory(other, true)
    refute "create_file" in Norn.info(other).tools
    assert Norn.info(other).permissions["memory_write"] == :deny
  end
end
