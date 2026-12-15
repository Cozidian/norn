defmodule Norn.ApprovalTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "project")
    File.mkdir!(root)
    {:ok, env} = Norn.environment(root)
    on_exit(fn -> if Process.alive?(env), do: Norn.close_environment(env) end)
    opts = [environment: env, model: TestModel, mode: "agent", store: Path.join(tmp, "history")]
    %{root: root, opts: opts}
  end

  defp session(opts) do
    {:ok, id} = Norn.session(opts)
    {:ok, _} = Norn.attach(id)
    id
  end

  defp automatic(id, name, args) do
    assert {:ok, run} = Norn.invoke(id, name, args)
    assert_receive {:norn, ^id, ^run, {:finished, result}}, 2000
    refute_received {:norn, ^id, ^run, {:approval, _, _, _}}
    result
  end

  defp review(id, name, args, choice) do
    assert {:ok, run} = Norn.invoke(id, name, args)
    assert_receive {:norn, ^id, ^run, {:approval, ticket, ^name, ^args}}, 1000
    refute_received {:norn, ^id, ^run, {:tool_started, _, _}}
    assert :ok = Norn.decide(id, ticket, choice)
    assert {:error, :stale_request} = Norn.decide(id, ticket, :always)
    assert_receive {:norn, ^id, ^run, {:approval_resolved, ^ticket, ^choice}}
    assert_receive {:norn, ^id, ^run, {:finished, result}}, 2000
    result
  end

  test "Auto is the default, with bounded undoable edits and exclusive creation", c do
    id = session(c.opts)
    assert %{auto: true, remembered: %{}, permissions: %{"bash" => :auto}} = Norn.info(id)
    text = %{"path" => "src/draft.md", "content" => "version one\n"}
    assert {:ok, _} = automatic(id, "create_file", text)
    assert {:error, :eexist} = automatic(id, "create_file", %{text | "content" => "lost"})
    change = %{"path" => text["path"], "old" => "one", "new" => "two"}
    assert {:ok, _} = automatic(id, "replace_text", change)
    assert {:ok, [edit, _]} = Norn.edits(id)
    assert File.read!(Path.join(c.root, text["path"])) == "version two\n"
    assert :ok = Norn.undo(id, edit.id)
    assert File.read!(Path.join(c.root, text["path"])) == "version one\n"
    assert {:ok, events} = Norn.Journal.events(c.opts[:store], id)
    assert Enum.any?(events, &match?(%{"type" => "permission", "source" => "auto"}, &1))
  end

  test "protected paths, destructive edits and changes without a preimage require review", c do
    id = session(c.opts)

    for path <- [
          ".env",
          ".git/config",
          "sub/.ssh/authorized_keys",
          "run.sh",
          "AGENTS.md",
          "key.pem",
          "secrets.json"
        ] do
      assert {:error, :denied} =
               review(id, "create_file", %{"path" => path, "content" => "new"}, :deny)

      refute File.exists?(Path.join(c.root, path))
    end

    File.write!(Path.join(c.root, "note"), "first line\nsecond")

    for {old, new} <- [
          {"first line", ""},
          {"first line", "x"},
          {"first line\nsecond", "replacement"},
          {"second", String.duplicate("x", 8192)}
        ] do
      args = %{"path" => "note", "edits" => [%{"old" => old, "new" => new}]}
      assert {:error, :denied} = review(id, "apply_patch", args, :deny)
    end

    assert Norn.info(id).remembered == %{}
    id = session(Keyword.put(c.opts, :policy, %{"read_file" => :deny}))
    args = %{"path" => "note", "old" => "first", "new" => "line"}
    assert {:error, :denied} = review(id, "replace_text", args, :deny)
    assert File.read!(Path.join(c.root, "note")) == "first line\nsecond"
  end

  test "credential reads ask, ordinary reads proceed and bulk search skips private paths", c do
    id = session(c.opts)
    File.write!(Path.join(c.root, "notes"), "marker public")

    for path <- [
          ".env",
          ".env.local",
          ".ssh/config",
          "sub/ID_RSA",
          "private.pem",
          "credentials.json"
        ] do
      file = Path.join(c.root, path)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "marker private")
      assert {:error, :denied} = review(id, "read_file", %{"path" => path}, :deny)
      assert {:error, :denied} = review(id, "bash", %{"command" => "cat " <> path}, :deny)
    end

    assert {:error, :denied} = review(id, "read_lines", %{"path" => ".env", "start" => 1}, :deny)
    assert {:error, :denied} = review(id, "diagnose", %{"path" => "credentials.json"}, :deny)
    assert {:ok, "marker public"} = automatic(id, "read_file", %{"path" => "notes"})
    assert {:ok, "notes:1: marker public"} = automatic(id, "search", %{"text" => "marker"})
    assert {:ok, "marker private"} = review(id, "read_file", %{"path" => ".env"}, :always)
    assert {:ok, "marker private"} = automatic(id, "read_file", %{"path" => ".env"})
    assert {:error, :denied} = review(id, "read_file", %{"path" => ".env.local"}, :deny)
    assert {:error, :denied} = review(id, "bash", %{"command" => "cat .env"}, :deny)
  end

  test "only literal inspections run without shell approval", c do
    id = session(c.opts)
    File.write!(Path.join(c.root, "note"), "draft")
    assert {:ok, pwd} = automatic(id, "bash", %{"command" => "pwd"})
    assert pwd == c.root <> "\n\nexit status 0"
    assert {:ok, listing} = automatic(id, "bash", %{"command" => "ls ."})
    assert listing =~ "note"
    assert {:ok, "draft\nexit status 0"} = automatic(id, "bash", %{"command" => "cat note"})
    assert {:ok, program} = automatic(id, "bash", %{"command" => "command -v bash"})
    assert program =~ System.find_executable("bash")
    assert {:error, :enoent} = automatic(id, "bash", %{"command" => "cat missing"})
    File.ln_s!("note", Path.join(c.root, "alias"))
    assert {:error, :symlink} = automatic(id, "bash", %{"command" => "cat alias"})

    for command <- [
          "pwd\nls",
          "pwd; ls",
          "ls > out",
          "cat ../note",
          "cat /etc/hosts",
          "cat $HOME/file",
          "ls | head",
          "ls $(pwd)",
          "command -v ./program",
          "mix test"
        ] do
      assert {:error, :denied} = review(id, "bash", %{"command" => command}, :deny)
    end

    refute File.exists?(Path.join(c.root, "out"))
  end

  test "Always remembers the exact command only in the original live session", c do
    id = session(c.opts)
    args = %{"command" => "printf hello"}
    assert {:ok, "hello\nexit status 0"} = review(id, "bash", args, :always)
    assert Norn.info(id).remembered == %{"bash" => 1}
    assert {:ok, "hello\nexit status 0"} = TestModel.ask(id, "bash", args)
    assert {:error, :denied} = review(id, "bash", %{"command" => "printf different"}, :deny)
    assert {:error, :denied} = review(id, "start_job", args, :deny)

    {:ok, branch} = Norn.branch(id)
    {:ok, %{remembered: stored}} = Norn.attach(branch)
    assert stored == %{}
    assert {:error, :denied} = review(branch, "bash", args, :deny)

    :ok = Norn.close(id)
    assert {:ok, ^id} = Norn.recover(id, c.opts)
    {:ok, _} = Norn.attach(id)
    assert Norn.info(id).remembered == %{}
    assert {:error, :denied} = review(id, "bash", args, :deny)
  end

  test "Ask, explicit policy, cancellation and reset all preserve the request boundary", c do
    opts = Keyword.put(c.opts, :policy, %{"create_file" => :ask, "bash" => :deny})
    id = session(opts)
    args = %{"path" => "note", "content" => "text"}
    assert {:error, :denied} = automatic(id, "bash", %{"command" => "pwd"})
    assert {:error, :denied} = automatic(id, "start_job", %{"command" => "pwd"})
    assert {:error, :denied} = review(id, "create_file", args, :deny)
    assert :ok = Norn.approvals(id, :ask)
    read = %{"path" => "."}
    assert {:ok, _} = review(id, "list_files", read, :always)
    assert {:ok, _} = automatic(id, "list_files", read)
    assert :ok = Norn.approvals(id, :reset)
    refute Norn.info(id).auto
    assert {:ok, run} = Norn.invoke(id, "list_files", read)
    assert_receive {:norn, ^id, ^run, {:approval, key, _, _}}, 1000
    assert :ok = Norn.approvals(id, :auto)
    assert Norn.info(id).approval.id == key
    assert :ok = Norn.cancel(id, run)
    assert {:error, :stale_request} = Norn.decide(id, key, :always)
    assert Norn.info(id).remembered == %{}
    assert {:ok, _} = automatic(id, "list_files", read)
    assert {:error, :denied} = review(id, "create_file", args, :deny)
    assert {:error, :denied} = automatic(id, "bash", %{"command" => "pwd"})
  end

  test "every approved background launch has a new run grant bound to the timeout", c do
    id = session(c.opts)
    args = %{"command" => "printf done", "timeout_ms" => 1000}
    assert {:ok, first} = review(id, "start_job", args, :always)
    assert {:ok, second} = automatic(id, "start_job", args)
    refute JSON.decode!(first)["id"] == JSON.decode!(second)["id"]

    for job <- [first, second] do
      assert {:ok, %{status: "completed", output: "done"}} =
               Norn.job(id, JSON.decode!(job)["id"], 2000)
    end

    assert {:error, :denied} = review(id, "start_job", %{args | "timeout_ms" => 1500}, :deny)
    assert :ok = Norn.permissions(id, environment: c.opts[:environment], mode: "read")
    assert Norn.info(id).remembered == %{}
    assert :ok = Norn.permissions(id, environment: c.opts[:environment], mode: "agent")
    assert {:error, :denied} = review(id, "start_job", args, :deny)
  end
end
