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

  test "a large change needs an uninterrupted chain back to creation", c do
    id = session(c.opts)
    path = "draft.md"
    assert {:ok, _} = automatic(id, "create_file", %{"path" => path, "content" => "start"})
    large = %{"path" => path, "old" => "start", "new" => String.duplicate("content", 6000)}
    assert {:ok, _} = automatic(id, "replace_text", large)
    File.write!(Path.join(c.root, path), "manual update from another user")

    assert {:ok, _} =
             automatic(id, "replace_text", %{
               "path" => path,
               "old" => "manual",
               "new" => "outside"
             })

    assert {:error, :denied} = review(id, "replace_text", %{large | "old" => "outside"}, :deny)
    assert File.read!(Path.join(c.root, path)) == "outside update from another user"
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

  test "literal inspections and safe sequences run without shell approval", c do
    id = session(c.opts)
    File.write!(Path.join(c.root, "note"), "draft")
    assert {:ok, pwd} = automatic(id, "bash", %{"command" => "pwd"})
    assert pwd == c.root <> "\n\nexit status 0"
    assert {:ok, listing} = automatic(id, "bash", %{"command" => "ls ."})
    assert listing =~ "note"
    assert {:ok, "note\n\nexit status 0"} = automatic(id, "bash", %{"command" => "ls | head"})
    assert {:ok, "5\n\nexit status 0"} = automatic(id, "bash", %{"command" => "cat note | wc -c"})
    assert {:ok, "draft\nexit status 0"} = automatic(id, "bash", %{"command" => "cat note"})
    assert {:ok, program} = automatic(id, "bash", %{"command" => "command -v bash"})
    assert program =~ System.find_executable("bash")
    assert {:error, :enoent} = automatic(id, "bash", %{"command" => "cat missing"})
    File.ln_s!("note", Path.join(c.root, "alias"))
    assert {:error, :symlink} = automatic(id, "bash", %{"command" => "cat alias"})

    for command <- ["pwd\nls", "pwd; ls", "pwd && ls -la"] do
      assert {:ok, text} = automatic(id, "bash", %{"command" => command})
      assert text =~ c.root
      assert text =~ "note"
    end

    for command <- [
          "ls > out",
          "cat ../note",
          "cat /etc/hosts",
          "cat $HOME/file",
          "ls | head /etc/hosts",
          "touch new | head",
          "cat .env | wc -l",
          "ls | head | bash",
          "ls $(pwd)",
          "command -v ./program",
          "mix test --only network"
        ] do
      assert {:error, :denied} = review(id, "bash", %{"command" => command}, :deny)
    end

    refute File.exists?(Path.join(c.root, "out"))
  end

  test "Auto creates new files without a shell, keeps undo and honors command ordering", c do
    id = session(c.opts)
    auto = fn command -> automatic(id, "bash", %{"command" => command}) end
    assert {:ok, _} = auto.("mkdir -p notes && touch 'notes/first draft.txt'")
    assert {:ok, _} = auto.("echo 'one two' > notes/words.txt && cp notes/words.txt copy")
    assert {:ok, _} = auto.("printf '%s\\n' alpha beta > lines")

    assert {:ok, "alpha\nbeta\n2 lines\n\nexit status 0"} =
             auto.("head -1 lines; tail -n 1 lines; wc -l lines")

    assert {:ok, "beta\n\nexit status 0"} = auto.("sed -n '2,3p' lines")
    assert {:ok, _} = auto.("cat > index.html <<'HTML'\n<main>$(touch marker)</main>\nHTML")
    assert {:ok, _} = auto.("cat <<'EOF' > helper\nfirst\nsecond\nEOF")
    assert {:ok, _} = auto.("true || touch wrong")
    assert {:error, :enoent} = auto.("cat missing && touch wrong")
    assert {:ok, _} = auto.("touch " <> Path.join(c.root, "absolute"))
    assert {:ok, "one two\n\nexit status 0"} = auto.("cat \"$PWD/notes/words.txt\"")
    assert {:ok, "one two\n\nexit status 0"} = auto.("cat $PWD/copy")
    assert File.read!(Path.join(c.root, "index.html")) == "<main>$(touch marker)</main>\n"
    assert File.read!(Path.join(c.root, "helper")) == "first\nsecond\n"
    assert File.read!(Path.join(c.root, "copy")) == "one two\n"
    assert File.read!(Path.join(c.root, "notes/first draft.txt")) == ""
    refute File.exists?(Path.join(c.root, "marker"))
    refute File.exists?(Path.join(c.root, "wrong"))
    assert {:ok, edits} = Norn.edits(id)
    assert length(edits) == 7
    for edit <- edits, do: assert(:ok = Norn.undo(id, edit.id))
    assert File.ls!(c.root) == ["notes"]
    assert File.ls!(Path.join(c.root, "notes")) == []
  end

  test "multi-file commands and searches respect workspace grants", c do
    id = session(c.opts)

    assert {:ok, _} =
             automatic(id, "bash", %{"command" => "touch a b; printf \"%s\\n\" hello test > file"})

    assert {:ok, "2:test\n\nexit status 0"} =
             automatic(id, "bash", %{"command" => "rg -n test file"})

    assert {:ok, "hello\ntest\n\nexit status 0"} =
             automatic(id, "bash", %{"command" => "cat a b file"})

    assert {:ok, files} = automatic(id, "bash", %{"command" => "find . -type f"})
    assert files =~ "./file"
    assert {:ok, files} = automatic(id, "bash", %{"command" => "rg --files"})
    assert files =~ "file"
    protected = session(Keyword.put(c.opts, :policy, %{"search" => :ask}))

    assert {:error, :denied} =
             review(protected, "bash", %{"command" => "grep -n test file"}, :deny)
  end

  test "an automatic redirect never replaces a file created after planning", c do
    {:ok, catalog} = Norn.Tool.catalog([Norn.Tools.Bash, Norn.Tools.Read, Norn.Tools.Write])

    config = %{
      environment: c.opts[:environment],
      mode: "agent",
      policy: %{},
      auto: true,
      catalog: catalog,
      edit_owner: {self(), make_ref(), "test"}
    }

    args = %{"command" => "echo automatic > new.txt"}
    assert {:probe, ops} = Norn.Tools.ShellPlan.plan(config, "bash", args)
    file = Path.join(c.root, "new.txt")
    File.write!(file, "concurrent work")
    assert {:error, :eexist} = Norn.Tools.Probe.execute(config, ops)
    assert File.read!(file) == "concurrent work"
    refute_received {:edited, _, _}
  end

  test "review the entire request before touching files when any step needs approval", c do
    id = session(c.opts)
    File.write!(Path.join(c.root, "original"), "keep")
    File.ln_s!(c.tmp_dir, Path.join(c.root, "link"))

    for cmd <- [
          "touch first && rm original",
          "touch first .env",
          "cat original .env",
          "touch first\nchmod +x original",
          "touch first && curl example.invalid",
          "mkdir -p x; touch ../outside",
          "echo ok > \"$PWD/../outside\"",
          "echo ok > \"$HOME/.config/norn-test\"",
          "echo \"$PRIVATE\" > file",
          "echo ok > original",
          "echo ok >> original",
          "echo ok > .env",
          "touch link/escaped",
          "echo ok > .git/config",
          "touch makefile",
          "touch /tmp/norn-outside",
          "echo $(touch first) > file",
          "echo hi > file | sh",
          "cat <<'EOF' > file\ntext\nEOF\ntouch first",
          "echo ok > file; cat .env",
          "touch first || bash -c 'exit 0'",
          "cp ../src first",
          "echo ok > file 2>&1"
        ] do
      assert {:error, :denied} = review(id, "bash", %{"command" => cmd}, :deny)
    end

    assert {:error, :denied} =
             automatic(id, "bash", %{"command" => "touch first; rm -f /etc/norn-test-marker"})

    assert [%{source: :protected_system_path, action: :deny} | _] = Norn.info(id).decisions
    assert Enum.sort(File.ls!(c.root)) == ["link", "original"]
    assert File.read!(Path.join(c.root, "original")) == "keep"
    refute File.exists?(Path.join(c.tmp_dir, "escaped"))

    for policy <- [%{"create_file" => :ask}, %{"create_file" => :deny}] do
      guarded = session(Keyword.put(c.opts, :policy, policy))
      assert {:error, :denied} = review(guarded, "bash", %{"command" => "touch first"}, :deny)
    end

    refute File.exists?(Path.join(c.root, "first"))
  end

  test "Always remembers the exact command only in the original live session", c do
    id = session(c.opts)
    args = %{"command" => "sh -c 'printf hello'"}
    assert {:ok, "hello\nexit status 0"} = review(id, "bash", args, :always)
    assert Norn.info(id).remembered == %{"bash" => 1}
    assert {:ok, "hello\nexit status 0"} = TestModel.ask(id, "bash", args)

    assert {:error, :denied} =
             review(id, "bash", %{"command" => "sh -c 'printf different'"}, :deny)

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
