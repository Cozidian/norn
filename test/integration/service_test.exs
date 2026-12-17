defmodule Norn.ServiceTest do
  use ExUnit.Case, async: false
  alias Norn.{Client, Server, Journal}

  defmodule Streaming do
    def chat(_, _, _), do: raise("streaming expected")

    def chat_stream(messages, _, _, emit) do
      emit.("Hel")
      emit.("lo")
      {:ok, "Hello " <> List.last(messages).content}
    end
  end

  setup do
    previous = Application.get_env(:norn, :providers, %{})
    Application.put_env(:norn, :providers, %{"test" => TestModel, "stream" => Streaming})
    root = Path.join(System.tmp_dir!(), "norn-" <> Journal.id())

    on_exit(fn ->
      for id <- Journal.list(Path.join(root, "sessions")), do: Norn.close(id)
      Application.put_env(:norn, :providers, previous)
      File.rm_rf!(root)
    end)

    %{root: root}
  end

  defp start(root) do
    task = Task.async(fn -> Server.serve(root) end)

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(10)
             match?({:ok, %{}}, Server.request(%{op: "status"}, root))
           end)

    task
  end

  defp stop(root, task) do
    assert {:ok, _} = Server.request(%{op: "stop"}, root)
    assert :ok = Task.await(task)
  end

  test "a failed approval connection returns an error even for a long socket path", %{root: root} do
    request = %{op: "always", id: "unavailable", request: "missing"}
    assert {:error, :runtime_unavailable} = Server.request(request, root)

    assert {:error, :invalid_socket_path} =
             Server.request(request, Path.join(root, String.duplicate("x", 160)))
  end

  test "cold clients share workspaces, never capabilities, and only explicit resume recovers", %{
    root: root
  } do
    task = start(root)
    endpoint = {:socket, root}
    path = Path.join(root, "project")
    File.mkdir!(path)

    options = %{
      "workspace" => path,
      "mode" => "read",
      "provider" => "test",
      "model" => "offline",
      "skills" => false
    }

    assert {:ok, []} = Client.directory(endpoint)
    assert {:ok, []} = Client.saved(endpoint, nil)
    assert {:ok, first} = Client.create(endpoint, options)
    assert {:ok, _, watch} = Client.subscribe(endpoint, first, activity: true, live_only: true)
    assert {:ok, second} = Client.create(endpoint, %{options | "mode" => "agent"})
    assert_receive {:norn, ^first, nil, :sessions_changed}, 2000

    assert {:ok, "private first line"} =
             Server.request(%{op: "ask", id: first, prompt: "private first line"}, root)

    assert {:ok,
            [
              %{id: ^first, workspace: w, root: ^path, title: "private first line"},
              %{id: ^second, workspace: w, root: ^path, title: nil}
            ]} = Client.directory(endpoint)

    assert is_binary(w)
    assert {:ok, rows} = Client.graph(endpoint)
    refute JSON.encode!(rows) =~ "private first line"
    refute JSON.encode!(rows) =~ path
    assert {:ok, reader} = Client.live(endpoint, first, "info")
    assert {:ok, writer} = Client.live(endpoint, second, "info")
    refute Map.has_key?(reader.permissions, "create_file")
    assert Map.has_key?(writer.permissions, "create_file")
    assert {:ok, ^first} = Client.resume(endpoint, nil, first)
    Client.unsubscribe(watch)
    assert :ok = Client.live(endpoint, first, "archive")
    assert {:error, "not_found"} = Client.subscribe(endpoint, first, live_only: true)
    assert {:error, "not_found"} = Client.live(endpoint, first, "rename", %{"name" => "no"})
    assert {:ok, [%{id: ^first, title: "private first line"}]} = Client.saved(endpoint, nil)
    assert {:ok, [%{id: ^second}]} = Client.directory(endpoint)
    assert {:ok, ^first} = Client.resume(endpoint, nil, first)

    assert {:ok, %{tools: [], environment: nil, history: history}} =
             Client.live(endpoint, first, "info")

    assert List.last(history).content == "private first line"

    assert {:ok, [%{id: ^second, workspace: ^w}, %{id: ^first, root: nil}]} =
             Client.directory(endpoint)

    stop(root, task)
  end

  test "standalone history joins the service by copy and cannot select another store", %{
    root: root
  } do
    task = start(root)
    endpoint = {:socket, root}
    history = Path.join(root, "history")
    {:ok, old} = Norn.session(provider: "test", model: "offline", store: history)
    {:ok, "kept"} = Norn.prompt(old, "kept")
    :ok = Norn.close(old)
    original = File.read!(Path.join(history, old <> ".jsonl"))
    assert {:ok, [%{id: ^old, source: "history"}]} = Client.saved(endpoint, nil)
    assert {:error, "not_found"} = Client.resume(endpoint, nil, "../history/" <> old)
    assert {:ok, copy} = Client.resume(endpoint, nil, old)
    refute copy == old

    assert {:ok, %{tools: [], environment: nil, parent: ^old, history: messages}} =
             Client.live(endpoint, copy, "info")

    assert List.last(messages).content == "kept"
    assert :ok = Client.live(endpoint, copy, "rename", %{"name" => "new title"})
    assert original == File.read!(Path.join(history, old <> ".jsonl"))
    assert [^copy] = Journal.list(Path.join(root, "sessions"))
    stop(root, task)
  end

  test "archive cannot interrupt work, drop a queue or orphan a fork", %{root: root} do
    task = start(root)
    endpoint = {:socket, root}
    work = Path.join(root, "work")
    File.mkdir!(work)

    {:ok, id} =
      Client.create(endpoint, %{
        "provider" => "test",
        "model" => "offline",
        "workspace" => work,
        "mode" => "agent",
        "skills" => false
      })

    {:ok, run} = Client.live(endpoint, id, "submit", %{"prompt" => "wait"})
    assert {:error, "busy"} = Client.live(endpoint, id, "archive")
    {:ok, _} = Client.live(endpoint, id, "enqueue", %{"prompt" => "next"})
    :ok = Client.live(endpoint, id, "cancel", %{"run" => run})
    assert {:error, "queue_pending"} = Client.live(endpoint, id, "archive")
    :ok = Client.live(endpoint, id, "clear_queue")
    {:ok, child} = Client.live(endpoint, id, "fork", %{"into" => Path.join(root, "child")})
    assert {:error, "live_forks"} = Client.live(endpoint, id, "archive")
    assert :ok = Client.live(endpoint, child, "archive")
    assert :ok = Client.live(endpoint, id, "archive")
    assert {:ok, []} = Client.directory(endpoint)
    stop(root, task)
  end

  test "graph and timeline stay scoped to live sessions without journal recovery", %{root: root} do
    task = start(root)
    endpoint = {:socket, root}
    assert {:ok, []} = Norn.Client.graph(endpoint)
    opts = %{provider: "test", model: "offline", name: "Notes"}
    {:ok, id} = Server.request(%{op: "new", options: opts}, root)
    {:ok, _} = Server.request(%{op: "ask", id: id, prompt: "hidden dialogue"}, root)
    {:ok, peer} = Norn.Client.live(endpoint, id, "branch")

    assert {:ok, [%{id: ^id}, %{id: ^peer, parent: ^id, relation: "branch"}] = rows} =
             Norn.Client.graph(endpoint)

    refute JSON.encode!(rows) =~ "hidden"
    assert {:ok, page} = Norn.Client.live(endpoint, id, "timeline")
    assert List.last(page.events).ok
    refute JSON.encode!(page) =~ "hidden"
    :ok = Norn.close(id)
    assert {:error, "not_found"} = Norn.Client.command(endpoint, id, "timeline")
    assert {:error, "not_found"} = Norn.Client.live(endpoint, id, "info")
    assert {:error, "not_found"} = Norn.Client.live(endpoint, id, "submit", %{"prompt" => "test"})
    assert {:ok, [%{id: ^peer, parent: ^id}]} = Norn.Client.graph(endpoint)
    assert {:error, :not_found} = Norn.info(id)
    stop(root, task)
  end

  test "independent sockets share one session, cancel, recover and branch", %{root: root} do
    task = start(root)
    send_request = fn q -> Server.request(q, root) end
    assert {:error, :already_running} = Server.serve(root)

    assert {:error, _} =
             send_request.(%{
               op: "new",
               options: %{ephemeral: true, provider: "test", model: "offline"}
             })

    assert {:ok, id} =
             send_request.(%{
               op: "new",
               options: %{provider: "test", model: "offline", name: "demo"}
             })

    assert {:ok, "hi"} = send_request.(%{op: "ask", id: id, prompt: "hi"})
    assert {:ok, run} = send_request.(%{op: "submit", id: id, prompt: "wait"})
    client = Task.async(fn -> send_request.(%{op: "info", id: id}) end)
    assert {:ok, %{"active" => %{"id" => ^run}}} = Task.await(client)
    assert {:ok, true} = send_request.(%{op: "cancel", id: id})
    assert {:ok, true} = send_request.(%{op: "close", id: id})
    stop(root, task)
    task = start(root)

    assert {:ok, %{"history" => [_, %{"content" => "hi"}], "tools" => [], "error" => "cancelled"}} =
             send_request.(%{op: "info", id: id})

    assert {:ok, branch} = send_request.(%{op: "branch", id: id, turn: 0})
    assert {:ok, %{"history" => []}} = send_request.(%{op: "info", id: branch})
    assert {:error, _} = send_request.(%{op: "info", id: "../escape"})
    stop(root, task)
  end

  test "a managed environment survives a peer crash and closes after its final session", %{
    root: root
  } do
    task = start(root)
    dir = Path.join(root, "files")
    File.mkdir!(dir)

    {:ok, id} =
      Server.request(
        %{op: "new", options: %{provider: "test", model: "test", workspace: dir}},
        root
      )

    {:ok, other} = Server.request(%{op: "branch", id: id}, root)
    env = Norn.info(id).environment
    ref = Process.monitor(env)

    for session <- [id, other] do
      assert Process.alive?(env)
      [{pid, _}] = Registry.lookup(Norn.Registry, {:session, session})
      m = Process.monitor(pid)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^m, _, _, _}, 1000
    end

    assert_receive {:DOWN, ^ref, _, _, _}, 1000
    stop(root, task)
  end

  test "stream events arrive before the final response", %{root: root} do
    task = start(root)
    {:ok, id} = Server.request(%{op: "new", options: %{provider: "stream", model: "test"}}, root)

    assert {:ok, "Hello there"} =
             Server.request(%{op: "ask", id: id, prompt: "there"}, root, &send(self(), &1))

    assert_received %{"delta" => "Hel"}
    assert_received %{"delta" => "lo"}
    stop(root, task)
  end

  test "a separate client can resolve an approval and share files without sharing history", %{
    root: root
  } do
    task = start(root)
    workspace = Path.join(root, "workspace")
    File.mkdir!(workspace)
    flags = %{provider: "test", model: "test"}

    {:ok, id} =
      Server.request(
        %{
          op: "new",
          options: Map.merge(flags, %{workspace: workspace, write: true, approve: true})
        },
        root
      )

    {:ok, reader} = Server.request(%{op: "new", options: Map.put(flags, :share, id)}, root)
    p = "call:" <> JSON.encode!(["create_file", %{path: "a", content: "hi"}])

    callback = fn
      %{"request" => key} ->
        assert {:ok, true} = Server.request(%{op: "allow", id: id, request: key}, root)

      _ ->
        :ok
    end

    assert {:ok, "Created a"} = Server.request(%{op: "ask", id: id, prompt: p}, root, callback)

    assert {:ok, %{"history" => [], "tools" => tools}} =
             Server.request(%{op: "info", id: reader}, root)

    refute "create_file" in tools
    assert File.read!(Path.join(workspace, "a")) == "hi"
    for sid <- [id, reader], do: Server.request(%{op: "close", id: sid}, root)
    stop(root, task)
  end

  test "per-turn files, skills and full tool events survive the wire", %{root: root} do
    task = start(root)
    dir = Path.join(root, "docs")
    File.mkdir!(dir)
    File.write!(Path.join(dir, "memo.md"), "sample text")
    skills = Path.join(root, "skills")
    File.mkdir_p!(Path.join(skills, "manual"))

    File.write!(Path.join([skills, "manual", "SKILL.md"]), """
    ---
    name: manual
    description: Example
    disable-model-invocation: true
    ---
    Use this skill.
    """)

    opts = %{
      provider: "test",
      model: "offline",
      workspace: dir,
      mode: "agent",
      skill_dirs: [skills]
    }

    {:ok, id} = Server.request(%{op: "new", options: opts}, root)
    query = %{op: "ask", id: id, prompt: "inspect", files: ["memo.md"], skills: ["manual"]}
    assert {:ok, echoed} = Server.request(query, root, &send(self(), &1))
    assert echoed =~ "sample text"

    assert_received %{
      "type" => "skills_selected",
      "skills" => [%{"name" => "manual"}],
      "run" => run
    }

    assert_received %{"type" => "files_selected", "paths" => ["memo.md"], "run" => ^run}
    assert {:error, "unknown_skill"} = Server.request(%{query | skills: ["unknown"]}, root)

    assert {:error, "invalid_attachments"} =
             Server.request(%{query | op: "submit", files: "bad"}, root)

    assert {:ok, "inspect"} = Server.request(%{op: "ask", id: id, prompt: "inspect"}, root)
    read = "call:" <> JSON.encode!(["read_file", %{path: "memo.md"}])

    assert {:ok, "sample text"} =
             Server.request(%{op: "ask", id: id, prompt: read}, root, &send(self(), &1))

    assert_received %{
      "type" => "tool_started",
      "tool" => "read_file",
      "arguments" => %{"path" => "memo.md"}
    }

    assert_received %{
      "type" => "tool_finished",
      "name" => "read_file",
      "ok" => true,
      "output" => "sample text"
    }

    stop(root, task)
  end

  test "a disconnected client can recover the same approval and finish a run", %{root: root} do
    task = start(root)
    endpoint = {:socket, root}
    opts = %{provider: "test", model: "offline", skills: false, approve: true}
    {:ok, id} = Server.request(%{op: "new", options: opts}, root)
    dir = Path.join(root, "project")

    assert {:ok, ^id} =
             Norn.Client.command(endpoint, id, "permissions", %{
               "workspace" => dir,
               "mode" => "agent"
             })

    prompt = "call:" <> JSON.encode!(["create_file", %{path: "sample", content: "hello"}])
    {:ok, sub} = Norn.Client.submit(endpoint, id, %{"prompt" => prompt})
    assert_receive {:norn, ^id, ^sub, {:approval, key, "create_file", _}}, 2000
    Norn.Client.detach(endpoint, id, sub)

    {:ok, %{active: %{id: run}, approval: %{id: ^key}}} =
      Norn.Client.command(endpoint, id, "info")

    {:ok, client} = Norn.Client.watch(endpoint, id, run)
    assert_receive {:norn, ^id, ^client, {:approval, ^key, "create_file", _}}, 2000
    assert :ok = Norn.Client.command(endpoint, id, "allow", %{"request" => key})
    assert_receive {:norn, ^id, ^client, {:approval_resolved, ^key, _}}, 2000

    assert_receive {:norn, ^id, ^client,
                    {:tool_finished, "create_file", {:ok, "Created sample"}}},
                   2000

    assert_receive {:norn, ^id, ^client, {:finished, {:ok, "Created sample"}}}, 2000
    assert File.read!(Path.join(dir, "sample")) == "hello"

    assert {:error, "stale_request"} =
             Norn.Client.command(endpoint, id, "allow", %{"request" => key})

    stop(root, task)
  end

  test "another socket client can inspect and grant the folder on the live ticket", %{root: root} do
    task = start(root)
    endpoint = {:socket, root}
    workspace = Path.join(root, "workspace")
    outputs = Path.join(root, "exports")
    File.mkdir!(workspace)
    File.mkdir!(outputs)
    File.write!(Path.join(workspace, "page.html"), "sample")
    inspect_opts = %{roots: [], variables: [], directory_roots: [outputs]}

    opts = %{
      provider: "test",
      model: "offline",
      mode: "agent",
      workspace: workspace,
      inspection: inspect_opts
    }

    {:ok, id} = Server.request(%{op: "new", options: opts}, root)
    {:ok, _, observer} = Norn.Client.subscribe(endpoint, id)
    dst = Path.join(outputs, "demo/page.html")
    args = %{"path" => "page.html", "destination" => dst}

    {:ok, run} =
      Norn.Client.command(endpoint, id, "invoke", %{"name" => "export_file", "arguments" => args})

    assert_receive {:norn, ^id, ^run, {:approval, key, "export_file", _}}, 2000
    {:ok, info} = Norn.Client.command(endpoint, id, "info", %{"history" => "none"})

    assert info.approval.grant == %{
             "kind" => "export",
             "directory" => Path.dirname(dst),
             "source" => workspace
           }

    assert :ok = Norn.Client.command(endpoint, id, "grant", %{"request" => key})
    assert_receive {:norn, ^id, ^run, {:finished, {:ok, _}}}, 2000
    assert File.read!(dst) == "sample"
    {:ok, snapshot} = Norn.Client.command(endpoint, id, "info", %{"history" => "none"})
    assert snapshot.folder_grants == [info.approval.grant]
    assert :ok = Norn.Client.unsubscribe(observer)
    stop(root, task)
  end

  test "socket clients share Auto and the same exact exceptions until reset", %{root: root} do
    task = start(root)
    endpoint = {:socket, root}
    workspace = Path.join(root, "auto")
    File.mkdir!(workspace)
    opts = %{provider: "test", model: "offline", mode: "agent", workspace: workspace}
    {:ok, id} = Server.request(%{op: "new", options: opts}, root)

    assert {:ok, %{auto: true, permissions: %{"bash" => "auto"}}, observer} =
             Norn.Client.subscribe(endpoint, id)

    call = fn command ->
      Norn.Client.command(endpoint, id, "invoke", %{
        "name" => "bash",
        "arguments" => %{"command" => command}
      })
    end

    {:ok, first} = call.("sh -c 'printf checked'")
    assert_receive {:norn, ^id, ^first, {:approval, key, "bash", _}}, 2000
    assert :ok = Norn.Client.command(endpoint, id, "always", %{"request" => key})
    assert_receive {:norn, ^id, ^first, :settings_changed}, 2000
    assert_receive {:norn, ^id, ^first, {:approval_resolved, ^key, "always"}}, 2000
    assert_receive {:norn, ^id, ^first, {:finished, {:ok, "checked\nexit status 0"}}}, 2000
    assert :ok = Norn.Client.unsubscribe(observer)

    assert {:ok, %{remembered: %{"bash" => 1}}, next} = Norn.Client.subscribe(endpoint, id)
    {:ok, second} = call.("sh -c 'printf checked'")
    assert_receive {:norn, ^id, ^second, {:finished, {:ok, _}}}, 2000
    refute_received {:norn, ^id, ^second, {:approval, _, _, _}}
    assert :ok = Norn.Client.command(endpoint, id, "approvals", %{"mode" => "reset"})
    assert_receive {:norn, ^id, nil, :settings_changed}, 1000

    assert {:error, "invalid_request"} =
             Norn.Client.command(endpoint, id, "approvals", %{"mode" => "all"})

    {:ok, third} = call.("sh -c 'printf checked'")
    assert_receive {:norn, ^id, ^third, {:approval, fresh, "bash", _}}, 1000

    assert {:error, "stale_request"} =
             Norn.Client.command(endpoint, id, "always", %{"request" => key})

    assert :ok = Norn.Client.command(endpoint, id, "deny", %{"request" => fresh})
    assert_receive {:norn, ^id, ^third, {:finished, {:error, "denied"}}}, 1000

    assert {:ok,
            %{
              decisions: [
                %{source: "once", scope: "host", action: "deny"},
                %{source: "always"} | _
              ]
            }} =
             Norn.Client.command(endpoint, id, "info", %{"history" => "none"})

    assert :ok = Norn.Client.unsubscribe(next)
    stop(root, task)
  end

  test "SDK and socket imports honor the parent even after a downgrade", %{root: root} do
    task = start(root)
    dir = Path.join(root, "work")
    fork = Path.join(root, "alternative")
    File.mkdir!(dir)
    opts = %{provider: "test", model: "offline", workspace: dir, mode: "agent", skills: false}
    {:ok, parent} = Server.request(%{op: "new", options: opts}, root)
    {:ok, other} = Norn.branch(parent)
    {:ok, child} = Server.request(%{op: "fork", id: parent, into: fork}, root)
    File.write!(Path.join(fork, "note"), "example")
    assert {:ok, [%{"id" => ^child}]} = Server.request(%{op: "children", id: parent}, root)
    assert {:ok, ^parent} = Server.request(%{op: "permissions", id: parent, mode: "read"}, root)
    assert {:error, :not_a_child} = Norn.merge(other, child, ["note"])
    assert {:error, :parent_read_only} = Norn.merge(child, ["note"])

    assert {:error, "parent_read_only"} =
             Server.request(%{op: "merge", id: child, paths: ["note"]}, root)

    refute File.exists?(Path.join(dir, "note"))
    assert {:ok, ^parent} = Norn.Runtime.command(parent, "permissions", %{"mode" => "agent"})

    assert {:ok, ["note"]} =
             Server.request(%{op: "merge", id: parent, child: child, paths: ["note"]}, root)

    assert File.read!(Path.join(dir, "note")) == "example"
    stop(root, task)
  end

  test "session subscriptions cross run boundaries and recover a pending approval without gaps",
       %{root: root} do
    task = start(root)
    endpoint = {:socket, root}
    workspace = Path.join(root, "docs")
    File.mkdir!(workspace)

    opts = %{
      provider: "test",
      model: "offline",
      mode: "agent",
      workspace: workspace,
      approve: true
    }

    {:ok, id} = Server.request(%{op: "new", options: opts}, root)
    {:ok, %{active: nil, queue: %{items: []}}, handle} = Norn.Client.subscribe(endpoint, id)
    text = "call:" <> JSON.encode!(["create_file", %{path: "draft.md", content: "x"}])
    {:ok, a} = Norn.Client.command(endpoint, id, "submit", %{"prompt" => text})
    assert_receive {:norn, ^id, ^a, {:started, ^text}}, 1000
    assert_receive {:norn, ^id, ^a, {:approval, key, "create_file", _}}, 1000
    assert :ok = Norn.Client.unsubscribe(handle)
    {:ok, b} = Norn.Client.command(endpoint, id, "enqueue", %{"prompt" => "next"})

    assert {:ok, %{items: [%{id: ^b, kind: :follow_up}]}} =
             Norn.Client.command(endpoint, id, "queue")

    assert {:ok, %{active: %{id: ^a}, approval: %{id: ^key}}, handle} =
             Norn.Client.subscribe(endpoint, id)

    assert {:error, "stale_run"} = Norn.Client.command(endpoint, id, "cancel", %{"run" => b})
    {:ok, item} = Norn.Client.command(endpoint, id, "steer", %{"run" => a, "prompt" => "outline"})

    assert_receive {:norn, ^id, ^a, {:queue, %{items: [%{id: ^item, kind: :steer}, %{id: ^b}]}}},
                   1000

    assert_receive {:norn, ^id, ^a, {:approval_resolved, ^key, "deny"}}, 1000
    assert_receive {:norn, ^id, ^a, {:steered, ^item, "outline"}}, 1000
    assert_receive {:norn, ^id, ^a, {:finished, {:ok, "outline"}}}, 1000
    assert_receive {:norn, ^id, ^b, {:started, "next"}}, 1000
    assert_receive {:norn, ^id, ^b, {:queue, %{items: []}}}, 1000
    assert_receive {:norn, ^id, ^b, {:finished, {:ok, "next"}}}, 1000
    refute File.exists?(Path.join(workspace, "draft.md"))
    assert :ok = Norn.Client.unsubscribe(handle)
    stop(root, task)
  end

  test "the socket reader exits when an idle subscriber dies", %{root: root} do
    task = start(root)
    {:ok, id} = Server.request(%{op: "new", options: %{provider: "test", model: "offline"}}, root)
    owner = self()

    client =
      spawn(fn ->
        {:ok, _, handle} = Norn.Client.subscribe({:socket, root}, id)
        send(owner, {:reader, handle.task.pid})

        receive do
          :exit -> :ok
        end
      end)

    assert_receive {:reader, reader}, 1000
    ref = Process.monitor(reader)
    send(client, :exit)
    assert_receive {:DOWN, ^ref, _, _, _}, 1000
    assert %{active: nil} = Norn.info(id)
    stop(root, task)
  end

  test "a direct background action outlives its launching client without crossing sessions", %{
    root: root
  } do
    task = start(root)
    endpoint = {:socket, root}
    workspace = Path.join(root, "notes")
    File.mkdir!(workspace)
    opts = %{provider: "test", model: "offline", mode: "agent", workspace: workspace}
    {:ok, id} = Server.request(%{op: "new", options: opts}, root)
    {:ok, peer} = Server.request(%{op: "branch", id: id}, root)
    command = "printf ready; sleep 12"
    args = %{"name" => "start_job", "arguments" => %{"command" => command}}
    assert {:ok, run} = Norn.Client.command(endpoint, id, "invoke", args)

    assert {:ok, %{active: %{id: ^run, tool: "start_job"}, approval: approval}, sub} =
             Norn.Client.subscribe(endpoint, id)

    key =
      if approval do
        approval.id
      else
        assert_receive {:norn, ^id, ^run, {:approval, key, "start_job", _}}, 1000
        key
      end

    assert :ok = Norn.Client.command(endpoint, id, "allow", %{"request" => key})
    assert_receive {:norn, ^id, ^run, {:job, %{id: job, status: "running"}}}, 1500
    assert :ok = Norn.Client.unsubscribe(sub)
    assert {:error, "unknown_job"} = Norn.Client.command(endpoint, peer, "job", %{"job" => job})

    assert {:error, "invalid_request"} =
             Norn.Client.command(endpoint, id, "job", %{"job" => job, "wait_ms" => 10_001})

    assert {:ok, %{jobs: [%{id: ^job}], history: []}, sub} = Norn.Client.subscribe(endpoint, id)

    assert {:ok, %{status: "running", output: "ready"}} =
             Norn.Client.command(endpoint, id, "job", %{"job" => job, "wait_ms" => 500})

    assert :ok = Norn.Client.command(endpoint, id, "stop_job", %{"job" => job})
    assert_receive {:norn, ^id, ^run, {:job, %{id: ^job, status: "cancelled"}}}, 3000
    assert :ok = Norn.Client.unsubscribe(sub)
    stop(root, task)
  end

  test "subscribers see workspace peers waiting for approval and can resume saved sessions", %{
    root: root
  } do
    task = start(root)
    workspace = Path.join(root, "work")
    File.mkdir!(workspace)
    endpoint = {:socket, root}

    flags = %{
      provider: "test",
      model: "offline",
      workspace: workspace,
      mode: "agent",
      approve: true
    }

    {:ok, id} = Server.request(%{op: "new", options: flags}, root)
    {:ok, _, sub} = Norn.Client.subscribe(endpoint, id, activity: true)
    {:ok, peer} = Norn.Client.command(endpoint, id, "branch")
    assert_receive {:norn, ^id, nil, :sessions_changed}, 1000
    assert :ok = Norn.Client.command(endpoint, peer, "rename", %{"name" => "Research"})
    assert_receive {:norn, ^id, nil, :sessions_changed}, 1000

    {:ok, _} =
      Norn.Client.command(endpoint, peer, "invoke", %{
        "name" => "create_file",
        "arguments" => %{"path" => "notes", "content" => "x"}
      })

    assert_receive {:norn, ^id, nil, :sessions_changed}, 1000
    assert_receive {:norn, ^id, nil, :sessions_changed}, 1000

    assert {:ok, [_, %{id: ^peer, name: "Research", status: "approval"}]} =
             Norn.Client.command(endpoint, id, "sessions")

    assert {:ok, %{approval: %{id: ticket}}, follow} = Norn.Client.subscribe(endpoint, peer)
    :ok = Norn.Client.command(endpoint, peer, "deny", %{"request" => ticket})
    assert_receive {:norn, ^peer, _, {:finished, {:error, "denied"}}}, 1000
    :ok = Norn.Client.unsubscribe(follow)
    :ok = Norn.Client.command(endpoint, peer, "close")

    assert {:ok, [%{id: ^peer, name: "Research", turns: 0}]} =
             Norn.Client.command(endpoint, id, "saved")

    assert {:ok, ^peer} = Norn.Client.command(endpoint, id, "resume", %{"target" => peer})

    assert {:ok, %{name: "Research", environment: nil, tools: []}} =
             Norn.Client.command(endpoint, peer, "info")

    :ok = Norn.Client.unsubscribe(sub)
    stop(root, task)
  end

  test "two clients review shared edits and only one can consume the undo", %{root: root} do
    task = start(root)
    workspace = Path.join(root, "work")
    File.mkdir!(workspace)
    file = Path.join(workspace, "draft.md")
    File.write!(file, "Private first line\ninitial\n")
    endpoint = {:socket, root}

    flags = %{
      provider: "test",
      model: "offline",
      workspace: workspace,
      mode: "agent",
      policy: %{replace_text: "ask"}
    }

    {:ok, id} = Server.request(%{op: "new", options: flags}, root)
    {:ok, _, sub} = Norn.Client.subscribe(endpoint, id)

    {:ok, run} =
      Norn.Client.command(endpoint, id, "invoke", %{
        "name" => "replace_text",
        "arguments" => %{"path" => "draft.md", "old" => "initial", "new" => "final"}
      })

    assert_receive {:norn, ^id, ^run, {:approval, ticket, "replace_text", _}}, 1000

    assert {:ok, %{preview: proposal}} =
             Norn.Client.command(endpoint, id, "proposal", %{"request" => ticket})

    assert proposal =~ "Private first line"
    assert :ok = Norn.Client.command(endpoint, id, "allow", %{"request" => ticket})
    assert_receive {:norn, ^id, ^run, {:edited, %{id: key, created: false} = meta}}, 1000
    assert_receive {:norn, ^id, ^run, {:finished, {:ok, "Updated draft.md"}}}, 1000
    assert {:ok, [^meta]} = Norn.Client.command(endpoint, id, "edits")
    refute inspect(meta) =~ "Private first line"

    assert {:ok, %{preview: preview}} =
             Norn.Client.command(endpoint, id, "edit", %{"edit" => key})

    assert preview =~ "- initial\n+ final"
    assert preview == proposal

    results =
      1..2
      |> Task.async_stream(fn _ ->
        Norn.Client.command(endpoint, id, "undo", %{"edit" => key})
      end)
      |> Enum.map(&elem(&1, 1))
      |> Enum.sort()

    assert results == [:ok, {:error, "unknown_edit"}]
    assert_receive {:norn, ^id, nil, {:undone, ^meta}}, 1000
    assert File.read!(file) == "Private first line\ninitial\n"
    :ok = Norn.Client.unsubscribe(sub)
    stop(root, task)
  end

  defmodule PausedStream do
    def chat(_, _, _), do: raise("streaming expected")

    def chat_stream(_, _, opts, emit) do
      emit.("Already visible")
      send(opts[:owner], {:waiting, self()})

      receive do
        :continue ->
          emit.(" and complete")
          {:ok, "Already visible and complete"}
      end
    end
  end

  test "late subscribers see the current stream once and receive the remainder", %{root: root} do
    task = start(root)

    {:ok, id} =
      Norn.session(model: {PausedStream, owner: self()}, store: Path.join(root, "sessions"))

    {:ok, _} = Norn.attach(id, history: :none)
    {:ok, run} = Norn.submit(id, "Explain")
    assert_receive {:norn, ^id, ^run, {:delta, "Already visible"}}, 1000
    assert_receive {:waiting, worker}, 1000
    :ok = Norn.detach(id)
    {:ok, snapshot, sub} = Norn.Client.subscribe({:socket, root}, id, history: :recent)
    assert snapshot.active.id == run
    assert snapshot.active.elapsed_ms >= 0
    assert snapshot.active.activity.steps == 1
    assert snapshot.active.activity.partial == "Already visible"
    refute_received {:norn, ^id, ^run, {:delta, "Already visible"}}
    send(worker, :continue)
    assert_receive {:norn, ^id, ^run, {:delta, " and complete"}}, 1000
    assert_receive {:norn, ^id, ^run, {:finished, {:ok, "Already visible and complete"}}}, 1000
    assert Norn.info(id).active == nil

    assert {:ok, %{history: []}} =
             Norn.Client.command({:socket, root}, id, "info", %{"history" => "none"})

    assert {:ok, %{messages: [%{turn: 1, role: "user"}, %{turn: 1, role: "assistant"}]}} =
             Norn.Client.command({:socket, root}, id, "transcript")

    :ok = Norn.Client.unsubscribe(sub)
    stop(root, task)
  end

  test "large JSON lines survive socket buffering in commands, events and snapshots", %{
    root: root
  } do
    task = start(root)
    endpoint = {:socket, root}
    {:ok, id} = Norn.session(model: TestModel, store: Path.join(root, "sessions"))
    {:ok, _, handle} = Norn.Client.subscribe(endpoint, id)
    text = String.duplicate("ᚱ🌊\n", 12_000)
    assert {:ok, run} = Norn.Client.live(endpoint, id, "submit", %{"prompt" => text})
    assert_receive {:norn, ^id, ^run, {:started, ^text}}, 3000
    assert_receive {:norn, ^id, ^run, {:finished, {:ok, ^text}}}, 3000
    :ok = Norn.Client.unsubscribe(handle)

    assert {:ok, %{messages: [%{content: ^text}, %{content: ^text}]}} =
             Norn.Client.live(endpoint, id, "transcript")

    assert {:ok, %{history: [%{content: ^text}, %{content: ^text}]}, second} =
             Norn.Client.subscribe(endpoint, id, history: :recent)

    :ok = Norn.Client.unsubscribe(second)
    stop(root, task)
  end

  test "the service can reconnect to a transcript larger than one socket packet", %{root: root} do
    task = start(root)
    file = Path.join(root, "large.json")
    chunk = String.duplicate("Z", 256 * 1024)

    turns =
      for n <- 1..33 do
        [
          %{role: :user, content: "inspect #{n}"},
          %{
            role: :assistant,
            content: "",
            calls: [%{name: "read_file", arguments: %{"path" => "sample"}}]
          },
          %{role: :tool, name: "read_file", content: chunk},
          %{role: :assistant, content: "complete #{n}"}
        ]
      end

    :ok = Norn.Checkpoint.save(file, List.flatten(turns))
    assert File.stat!(file).size > 8 * 1024 * 1024
    {:ok, id} = Norn.resume(file, model: TestModel, store: Path.join(root, "sessions"))
    endpoint = {:socket, root}
    assert {:error, "message_too_large"} = Norn.Client.command(endpoint, id, "info")
    assert {:ok, snapshot, sub} = Norn.Client.subscribe(endpoint, id, history: :recent)
    assert length(snapshot.history) == 66
    assert snapshot.history_window.turns == 33
    assert snapshot.history_window.total == 132
    assert List.last(snapshot.history).content == "complete 33"
    assert :erlang.external_size(snapshot) < 64_000

    assert {:error, "invalid_history_mode"} =
             Norn.Client.command(endpoint, id, "info", %{"history" => 42})

    assert {:error, "invalid_cursor"} =
             Norn.Client.command(endpoint, id, "transcript", %{"before" => 1000})

    assert length(Norn.info(id).history) == 132
    assert :ok = Norn.Client.unsubscribe(sub)
    stop(root, task)
  end

  test "context reports stay consistent across events, metadata, budgets and recovery", %{
    root: root
  } do
    task = start(root)
    endpoint = {:socket, root}
    opts = %{provider: "test", model: "offline", context_bytes: 550, max_tokens: 12, max_steps: 5}
    assert {:ok, id} = Server.request(%{op: "new", options: opts}, root)

    assert {:ok, %{context: nil, limits: %{tokens: 12, steps: 5}}, handle} =
             Norn.Client.subscribe(endpoint, id)

    assert {:ok, "hello"} = Server.request(%{op: "ask", id: id, prompt: "hello"}, root)
    assert_receive {:norn, ^id, _, {:context, %{limit: 550, clipped: 0} = report}}, 1000
    assert report.bytes == byte_size(JSON.encode!([%{role: :user, content: "hello"}]))

    assert {:ok, %{context: ^report, usage: %{reports: 1}} = data} =
             Norn.Client.command(endpoint, id, "context")

    refute Map.has_key?(data, :history)
    Norn.Client.unsubscribe(handle)
    assert {:ok, true} = Server.request(%{op: "close", id: id}, root)

    assert {:ok, %{context: ^report, limits: %{context: 550, tokens: 12}}} =
             Norn.Client.command(endpoint, id, "info", %{"history" => "none"})

    assert {:error, "unreported_usage tokens"} =
             Server.request(%{op: "ask", id: id, prompt: "again"}, root)

    stop(root, task)
  end

  defmodule Catalog do
    @behaviour Norn.Model

    @impl true
    def models(timeout: 15_000), do: {:ok, ["review", "review", "plan"]}

    @impl true
    def chat_stream(_, _, opts, emit) do
      emit.("working")
      {:ok, opts[:model]}
    end
  end

  defmodule BrokenCatalog do
    def models(_), do: {:ok, ["\e[1mmodel", 123]}
    def chat(_, _, _), do: {:ok, "unused"}
  end

  test "a service exposes its own provider registry and stream-only extensions before opening a session",
       %{root: root} do
    Application.put_env(:norn, :providers, %{"offline" => Catalog, "broken" => BrokenCatalog})
    task = start(root)

    for {endpoint, unknown, invalid} <- [
          {:local, :unknown_provider, :invalid_catalog},
          {{:socket, root}, "unknown_provider", "invalid_catalog"}
        ] do
      assert {:ok, providers} = Norn.Client.command(endpoint, nil, "providers")
      assert "offline" in providers

      assert {:ok, ["review", "plan"]} =
               Norn.Client.command(endpoint, nil, "models", %{
                 "provider" => "offline",
                 "api_key" => "ignored",
                 "timeout" => 1
               })

      assert {:error, ^unknown} =
               Norn.Client.command(endpoint, nil, "models", %{"provider" => "missing"})

      assert {:error, ^invalid} =
               Norn.Client.command(endpoint, nil, "models", %{"provider" => "broken"})
    end

    assert Journal.list(Path.join(root, "sessions")) == []

    assert {:ok, id} =
             Server.request(%{op: "new", options: %{provider: "offline", model: "plan"}}, root)

    assert {:ok, "plan"} =
             Server.request(%{op: "ask", id: id, prompt: "outline"}, root, &send(self(), &1))

    assert_received %{"type" => "delta", "delta" => "working"}
    stop(root, task)
  end

  test "the enumerable socket client sees a snapshot, consecutive turns and a clean close", %{
    root: root
  } do
    task = start(root)
    endpoint = {:socket, root}

    assert {:ok, id} =
             Server.request(%{op: "new", options: %{provider: "test", model: "fixture"}}, root)

    read =
      Task.async(fn ->
        Norn.Client.events(endpoint, id)
        |> Enum.map(fn item ->
          case item do
            {:snapshot, %{history: []}} ->
              assert {:ok, _} = Norn.Client.command(endpoint, id, "submit", %{"prompt" => "one"})

            {:event, _, {:finished, {:ok, "one"}}} ->
              assert {:ok, _} = Norn.Client.command(endpoint, id, "submit", %{"prompt" => "two"})

            {:event, _, {:finished, {:ok, "two"}}} ->
              assert :ok = Norn.Client.command(endpoint, id, "close")

            _ ->
              :ok
          end

          item
        end)
      end)

    items = Task.await(read, 5000)
    assert match?({:snapshot, _}, hd(items))
    assert for({:event, _, {:started, msg}} <- items, do: msg) == ["one", "two"]
    assert for({:event, _, {:finished, result}} <- items, do: result) == [ok: "one", ok: "two"]
    assert List.last(items) == :closed
    stop(root, task)
  end

  test "doctor reads only live grants in this service without reopening a journal", %{root: root} do
    task = start(root)
    endpoint = {:socket, root}
    assert {:ok, %{"session" => nil}} = Norn.Client.command(endpoint, nil, "doctor")
    opts = %{"provider" => "test", "model" => "offline", "skills" => false, "mode" => "chat"}
    assert {:ok, id} = Server.request(%{op: "new", options: opts}, root)
    assert {:ok, report} = Norn.Client.command(endpoint, id, "doctor")

    assert %{"mode" => "chat", "workspace" => nil, "grants" => %{}, "skills" => 0} =
             report["session"]

    assert {:ok, ^report} = Norn.Client.command(:local, id, "doctor")
    assert :ok = Norn.close(id)
    file = Path.join([root, "sessions", id <> ".jsonl"])
    File.write!(file, "partial", [:append])
    bytes = File.read!(file)
    assert {:error, "not_found"} = Norn.Client.command(endpoint, id, "doctor")
    assert {:error, :not_found} = Norn.info(id)
    assert File.read!(file) == bytes
    stop(root, task)
  end

  test "a burst of reconnecting readers sees the same session snapshot", %{root: root} do
    task = start(root)
    opts = %{"provider" => "test", "model" => "offline", "skills" => false}
    assert {:ok, id} = Server.request(%{op: "new", options: opts}, root)
    assert :ok = Norn.pause_queue(id)
    assert {:ok, run} = Norn.enqueue(id, "next")

    readers =
      for _ <- 1..24 do
        Task.async(fn ->
          receive do
            :connect -> Norn.Client.events({:socket, root}, id) |> Enum.take(1)
          end
        end)
      end

    for reader <- readers, do: send(reader.pid, :connect)

    for result <- Task.await_many(readers, 5000) do
      assert [{:snapshot, %{id: ^id, queue: %{paused: true, items: [%{id: ^run}]}}}] = result
    end

    assert %{active: nil, history: []} = Norn.info(id)
    stop(root, task)
  end
end
