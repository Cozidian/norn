defmodule Norn.YggdrasilTest do
  use ExUnit.Case, async: true
  alias Norn.Yggdrasil.{Bridge, Server}
  @moduletag :tmp_dir

  defp viewer(c) do
    store = Path.join(c.tmp_dir, "journals")
    {:ok, id} = Norn.session(model: TestModel, store: store, name: "Shared view")
    on_exit(fn -> for key <- Norn.Journal.list(store), do: Norn.close(key) end)
    bridge = %Bridge{endpoint: :local, anchor: id, access: :control}
    %{bridge: bridge, control: bridge, id: id, store: store}
  end

  describe "browser boundary" do
    setup :viewer

    test "lightweight graph and timeline keep prompts separate from the control surface", c do
      {:ok, _} = Norn.prompt(c.id, "sensitive phrase")
      {:ok, _} = Norn.submit(c.id, "wait")
      {:ok, _} = Norn.enqueue(c.id, "sensitive phrase")
      {:ok, data} = Bridge.request(c.bridge, %{"op" => "graph"})
      assert [%{name: "Shared view", status: "running", queued: 1}] = data.sessions
      {:ok, events} = Bridge.request(c.bridge, %{"op" => "timeline", "id" => c.id})
      refute JSON.encode!([data, events]) =~ "sensitive phrase"
      refute JSON.encode!([data, events]) =~ c.tmp_dir

      assert {:ok, %{active: %{prompt: "wait"}}} =
               Bridge.request(c.bridge, %{"op" => "details", "id" => c.id})

      assert {:ok, %{sessions: [%{title: "sensitive phrase"}]}} =
               Bridge.request(c.bridge, %{"op" => "directory"})

      assert Norn.info(c.id).active
      :ok = Norn.cancel(c.id)
    end

    test "control has no general RPC, service lifecycle or cross-store access", c do
      {:ok, other} = Norn.session(model: TestModel, store: Path.join(c.tmp_dir, "other"))
      on_exit(fn -> Norn.close(other) end)

      for op <- ~w(history info submit details timeline fork) do
        assert {:error, :not_found} = Bridge.request(c.control, %{"op" => op, "id" => other})
      end

      for op <-
            ~w(invoke ask info close merge new resume open new_session memory stop start serve session system) do
        assert {:error, :invalid_request} =
                 Bridge.request(c.control, %{
                   "op" => op,
                   "id" => c.id,
                   "mode" => "agent",
                   "request" => "x"
                 })
      end

      assert {:error, :memory_disabled} =
               Bridge.request(c.control, %{"op" => "notes", "id" => c.id})

      assert {:error, :stale_run} =
               Bridge.request(c.control, %{"op" => "steer", "id" => c.id, "prompt" => "x"})

      assert {:error, :invalid_request} =
               Bridge.request(c.control, %{"op" => "cancel", "id" => c.id})

      assert {:ok, run} = Norn.submit(c.id, "wait")

      for op <- ~w(steer cancel) do
        assert {:error, :stale_run} =
                 Bridge.request(c.control, %{
                   "op" => op,
                   "id" => c.id,
                   "prompt" => "x",
                   "run" => "stale"
                 })
      end

      assert :ok = Bridge.request(c.control, %{"op" => "cancel", "id" => c.id, "run" => run})
    end

    test "a companion disappears with its owner and never closes the session", c do
      caller = self()

      owner =
        spawn(fn ->
          {:ok, viewer} = Norn.Yggdrasil.companion(:local, c.id)
          send(caller, {:viewer, viewer})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:viewer, viewer}, 1000
      ref = Process.monitor(viewer)
      send(owner, :stop)
      assert_receive {:DOWN, ^ref, _, _, :normal}, 1000
      assert Norn.info(c.id).id == c.id
    end

    test "localhost HTTP requires an exact host, origin, token and bounded JSON", c do
      {:ok, viewer} = Server.start_link(c.bridge)
      url = URI.parse(Server.url(viewer))
      assert url.host == "127.0.0.1"
      assert byte_size(url.fragment) == 43
      host = "#{url.host}:#{url.port}"
      origin = "http://" <> host
      token = url.fragment
      get = fn path -> exchange(url.port, "GET #{path} HTTP/1.1\r\nHost: #{host}\r\n\r\n") end
      index = get.("/")
      assert index =~ "200 OK"
      assert index =~ "Content-Security-Policy:"
      assert index =~ "frame-ancestors 'none'"
      assert index =~ "Cache-Control: no-store"
      refute index =~ token
      refute index =~ c.id
      refute index =~ "unsafe-inline"

      for file <-
            ~w(app.js dialogs.js commands.js sessions.js work.js ui.js saga.js tree.js raven.js three.min.js style.css THREE-LICENSE) do
        assert get.("/" <> file) =~ "200 OK"
      end

      for path <- ["/api", "/../../lib/norn.ex", "/index.html?token=x", "/favicon.ico"] do
        assert get.(path) =~ "404 Not Found"
      end

      query = JSON.encode!(%{op: "graph"})

      req =
        "POST /api HTTP/1.1\r\nHost: #{host}\r\nOrigin: #{origin}\r\nX-Norn-Token: #{token}\r\nContent-Type: application/json\r\nContent-Length: #{byte_size(query)}\r\n\r\n#{query}"

      reply = exchange(url.port, req)
      assert reply =~ "200 OK"
      assert reply =~ c.id
      refute reply =~ "Access-Control-Allow-Origin"
      refute reply =~ token

      for {old, invalid} <- [
            {"Host: #{host}", "Host: elsewhere"},
            {"Origin: #{origin}", "Origin: http://localhost:#{url.port}"},
            {"Origin: #{origin}", "Origin: null"},
            {"Origin: #{origin}", "Origin: #{origin}\r\nOrigin: #{origin}"},
            {"Origin: #{origin}\r\n", ""},
            {token, ""},
            {token, String.duplicate("x", 43)},
            {"application/json", "text/plain"},
            {"Content-Length: ", "Content-Length: 999999"},
            {"Content-Length: ", "Transfer-Encoding: chunked\r\nContent-Length: "}
          ] do
        for path <- ["/api", "/events"] do
          bad = req |> String.replace(old, invalid) |> String.replace("/api", path)
          response = exchange(url.port, bad)
          assert String.starts_with?(response, "HTTP/1.1 4")
          refute response =~ c.id
        end
      end

      GenServer.stop(viewer)
    end

    test "event streams leave room for commands, detach and never replay old prompts", c do
      {:ok, _} = Norn.prompt(c.id, "earlier private message")
      {:ok, viewer} = Server.start_link(c.bridge)
      url = URI.parse(Server.url(viewer))
      host = "#{url.host}:#{url.port}"

      req = fn target, data ->
        bytes = JSON.encode!(data)

        "POST /#{target} HTTP/1.1\r\nHost: #{host}\r\nOrigin: http://#{host}\r\nX-Norn-Token: #{url.fragment}\r\nContent-Type: application/json\r\nContent-Length: #{byte_size(bytes)}\r\n\r\n#{bytes}"
      end

      assert exchange(url.port, req.("events", %{})) =~ "invalid_request"
      assert exchange(url.port, req.("events", %{id: "inactive"})) =~ "not_found"

      sockets =
        for _ <- 1..4 do
          {:ok, s} =
            :gen_tcp.connect(
              {127, 0, 0, 1},
              url.port,
              [:binary, active: false, packet: :line],
              2000
            )

          :ok = :gen_tcp.send(s, req.("events", %{id: c.id}))

          lines =
            Stream.repeatedly(fn ->
              {:ok, line} = :gen_tcp.recv(s, 0, 2000)
              line
            end)
            |> Enum.take_while(&(&1 != "\r\n"))

          assert hd(lines) =~ "200 OK"
          assert {:ok, ready} = :gen_tcp.recv(s, 0, 2000)
          assert %{"type" => "ready"} == JSON.decode!(ready)
          refute Enum.join(lines) =~ "earlier private message"
          s
        end

      assert exchange(url.port, req.("events", %{id: c.id})) =~ "stream_limit"

      assert exchange(url.port, req.("api", %{op: "rename", id: c.id, name: "Changed"})) =~
               "200 OK"

      for s <- sockets do
        assert {:ok, data} = :gen_tcp.recv(s, 0, 2000)
        assert JSON.decode!(data)["type"] in ["changed", "directory"]
        :gen_tcp.close(s)
      end

      assert Enum.any?(1..100, fn _ ->
               Process.sleep(10)
               Registry.lookup(Norn.Watchers, Path.expand(c.store)) == []
             end)

      assert Norn.info(c.id).name == "Changed"
      GenServer.stop(viewer)
    end
  end

  test "the demo uses real sessions, a stale decision cannot approve a new request", c do
    assert {:error, :invalid_demo_root} = Norn.Demo.close(c.tmp_dir)
    assert File.dir?(c.tmp_dir)
    {:ok, demo} = Norn.Demo.open()
    on_exit(fn -> Norn.Demo.close(demo.root) end)
    b = %Bridge{access: :demo, endpoint: :local, anchor: demo.anchor, demo_root: demo.root}
    {:ok, %{sessions: [a, b1, fork, other]}} = Bridge.request(b, %{"op" => "graph"})
    assert a.workspace == b1.workspace and b1.workspace == other.workspace
    assert other.parent == nil and fork.workspace != a.workspace
    id = fork.id
    call = fn op, args -> Bridge.request(b, Map.merge(args, %{"id" => id, "op" => op})) end
    {:ok, %{approval: %{id: key}, queue: %{items: [item]}}} = call.("details", %{})
    assert :ok = call.("dequeue", %{"item" => item.id})

    assert {:ok, %{preview: diff, arguments: %{"path" => "map.txt"}}} =
             call.("review", %{"request" => key})

    assert diff =~ "Lighthouse"
    {:ok, _} = Norn.attach(id)
    assert :ok = Norn.decide(id, key, :deny)
    assert_receive {:norn, ^id, _, {:finished, _}}, 2000

    assert {:error, :invalid_attachments} =
             call.("submit", %{"prompt" => "Save my field notes", "files" => ["secret"]})

    {:ok, run} = call.("submit", %{"prompt" => "Save my field notes"})
    assert_receive {:norn, ^id, ^run, {:approval, ticket, "create_file", args}}, 2000
    assert {:error, :stale_request} = call.("allow", %{"request" => key})
    assert {:error, :stale_request} = call.("review", %{"request" => key})
    assert :ok = call.("allow", %{"request" => ticket})
    assert_receive {:norn, ^id, ^run, {:finished, _}}, 2000
    assert File.read!(Path.join([demo.root, "Fjord", args["path"]])) == "Save my field notes"
    refute File.exists?(Path.join([demo.root, "Hearth", args["path"]]))
    external = Path.join(c.tmp_dir, "should-not-exist")
    assert {:ok, child} = call.("fork", %{"name" => "Copy", "into" => external, "docker" => true})
    refute File.exists?(external)
    assert Norn.info(child).relation == "fork"
    assert {:ok, %{workspace: path}} = Bridge.request(b, %{"op" => "details", "id" => child})
    assert Path.dirname(path) == demo.root
    assert {:error, :memory_disabled} = call.("notes", %{})
    Norn.Demo.close(demo.root)
    refute File.exists?(demo.root)
    assert {:error, :not_found} = Norn.info(child)
  end

  defp exchange(port, request) do
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 2000)
    :ok = :gen_tcp.send(socket, request)

    try do
      receive_all(socket, [])
    after
      :gen_tcp.close(socket)
    end
  end

  defp receive_all(socket, acc) do
    case :gen_tcp.recv(socket, 0, 2000) do
      {:ok, part} -> receive_all(socket, [part | acc])
      {:error, :closed} -> IO.iodata_to_binary(Enum.reverse(acc))
    end
  end
end

defmodule Norn.YggdrasilServiceTest do
  use ExUnit.Case
  alias Norn.{Client, Journal, Server, Yggdrasil.Bridge}

  setup do
    previous = System.get_env("NORN_HOME")
    root = Path.join(System.tmp_dir!(), "norn-tree-#{Journal.id()}")
    System.put_env("NORN_HOME", root)

    on_exit(fn ->
      if previous, do: System.put_env("NORN_HOME", previous), else: System.delete_env("NORN_HOME")
      for id <- Journal.list(Path.join(root, "sessions")), do: Norn.close(id)
      File.rm_rf!(root)
    end)

    task = Task.async(fn -> Server.serve(root) end)
    endpoint = Client.service()

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(10)
             Client.graph(endpoint) == {:ok, []}
           end)

    work = Path.join(root, "work")
    File.mkdir!(work)
    {:ok, env} = Norn.environment(work)

    {:ok, id} =
      Norn.session(
        model: TestModel,
        store: Journal.store(),
        mode: "agent",
        managed_environment: true,
        environment: env,
        tools: [Norn.Tools.Read, Norn.Tools.Write],
        policy: %{"create_file" => :ask}
      )

    bridge = %Bridge{endpoint: endpoint, access: :control}
    call = fn op, args -> Bridge.request(bridge, Map.merge(args, %{"op" => op, "id" => id})) end

    %{
      root: root,
      work: work,
      env: env,
      task: task,
      id: id,
      endpoint: endpoint,
      call: call,
      bridge: bridge
    }
  end

  test "the browser can start in any workspace but cannot supply transport or policy", c do
    File.write!(
      Path.join(c.root, "config.json"),
      JSON.encode!(%{
        defaults: %{
          provider: "codex",
          model: "fixture",
          container_engine: "docker",
          auto: false,
          system: "private trusted default",
          skills: false
        }
      })
    )

    {:ok, prefs} = Bridge.request(c.bridge, %{"op" => "preferences"})
    assert prefs.provider == "codex" and prefs.container_engine == "docker"
    refute prefs.auto
    refute JSON.encode!(prefs) =~ "private trusted default"

    request = %{
      "op" => "new",
      "mode" => "read",
      "workspace" => c.work,
      "provider" => "codex",
      "model" => "fixture",
      "name" => "Reader"
    }

    for key <-
          ~w(host_command mcp system policy reviewer store options resume socket base_url key) do
      assert {:error, :invalid_request} =
               Bridge.request(c.bridge, Map.put(request, key, "untrusted"))
    end

    for {key, value} <- [
          {"auto", "yes"},
          {"memory", 1},
          {"container_engine", "unknown"},
          {"create_workspace", "yes"}
        ] do
      assert {:error, :invalid_request} = Bridge.request(c.bridge, Map.put(request, key, value))
    end

    assert {:error, :chat_has_no_tools} = Bridge.request(c.bridge, %{request | "mode" => "chat"})

    assert {:error, :workspace_required} =
             Bridge.request(c.bridge, Map.delete(request, "workspace"))

    assert {:ok, [_]} = Client.graph(c.endpoint)

    assert {:ok, peer} = Bridge.request(c.bridge, request)

    assert {:ok,
            [
              %{root: root, workspace: space},
              %{root: root, workspace: space, id: ^peer, auto: false}
            ]} =
             Client.directory(c.endpoint)

    assert root == c.work and is_binary(space)
    assert {:ok, details} = Client.live(c.endpoint, peer, "info")
    refute Map.has_key?(details.permissions, "create_file")
    assert :ok = Client.live(c.endpoint, peer, "approvals", %{"mode" => "auto"})
    assert {:ok, [_, %{auto: true}]} = Client.directory(c.endpoint)
    assert :ok = c.call.("archive", %{})

    assert {:ok, %{mode: "read", environment: %{root: ^root}}} =
             Client.live(c.endpoint, peer, "info")

    path = Path.join(c.work, "fresh")
    create = Map.put(%{request | "workspace" => path}, "create_workspace", true)
    assert {:error, "enoent"} = Bridge.request(c.bridge, Map.delete(create, "create_workspace"))
    refute File.exists?(path)

    assert {:error, "enoent"} =
             Bridge.request(c.bridge, %{create | "workspace" => Path.join(path, "child")})

    refute File.exists?(path)
    assert {:ok, fresh} = Bridge.request(c.bridge, create)

    assert {:ok, %{mode: "read", environment: %{root: ^path}}} =
             Client.live(c.endpoint, fresh, "info")

    assert Bitwise.band(File.stat!(path).mode, 0o777) == 0o700

    assert {:ok, _} = Server.request(%{op: "stop"}, c.root)
    assert :ok = Task.await(c.task)
  end

  test "demo and ephemeral clients cannot open the shared service or its history", c do
    demo = %{c.bridge | access: :demo}

    for op <- ~w(resume preferences saved models) do
      assert {:error, :invalid_request} = Bridge.request(demo, %{"op" => op, "target" => c.id})
    end

    assert {:error, :invalid_request} =
             Bridge.request(demo, %{"op" => "new", "provider" => "codex", "workspace" => c.work})

    assert {:ok, local} = Norn.session(model: TestModel)
    private = %Bridge{endpoint: :local, anchor: local, access: :control}
    assert {:error, :ephemeral_history} = Bridge.request(private, %{"op" => "saved"})

    assert {:error, :ephemeral_history} =
             Bridge.request(private, %{"op" => "resume", "target" => c.id})

    assert {:error, :not_found} = Bridge.request(private, %{"id" => c.id, "op" => "details"})
    assert {:ok, [%{id: id}]} = Client.directory(c.endpoint)
    assert id == c.id
    :ok = Norn.close(local)
    assert {:ok, _} = Server.request(%{op: "stop"}, c.root)
    assert :ok = Task.await(c.task)
  end

  test "service control and an independent terminal client see the same turn and approval", c do
    id = c.id
    {:ok, _, handle} = Client.subscribe(c.endpoint, id)
    prompt = "call:" <> JSON.encode!(["create_file", %{path: "draft.md", content: "draft"}])
    assert {:ok, run} = c.call.("submit", %{"prompt" => prompt})
    assert_receive {:norn, ^id, ^run, {:approval, ticket, "create_file", _}}, 2000
    assert {:ok, %{active: %{id: ^run}, approval: %{id: ^ticket}}} = c.call.("details", %{})
    assert {:ok, %{preview: preview}} = c.call.("review", %{"request" => ticket})
    assert preview =~ "draft"
    assert :ok = Client.command(c.endpoint, id, "allow", %{"request" => ticket})
    assert_receive {:norn, ^id, ^run, {:finished, {:ok, _}}}, 2000
    assert File.read!(Path.join(c.work, "draft.md")) == "draft"
    assert {:ok, %{messages: [_, _]}} = c.call.("dialogue", %{})
    assert {:error, "stale_request"} = c.call.("allow", %{"request" => ticket})
    assert {:ok, next} = c.call.("submit", %{"prompt" => "wait"})
    assert :ok = c.call.("cancel", %{"run" => next})
    assert_receive {:norn, ^id, ^next, {:finished, {:error, _}}}, 2000
    Client.unsubscribe(handle)
    assert :ok = Norn.close(id)
    assert {:error, :not_found} = c.call.("details", %{})
    assert {:ok, []} = Client.graph(c.endpoint)
    assert {:ok, _} = Server.request(%{op: "stop"}, c.root)
    assert :ok = Task.await(c.task)
  end

  test "the well is opt-in and follows changes to live memory permissions", c do
    :ok = Norn.Memory.save("global", c.env, "units", "Use metres")
    :ok = Norn.Memory.save("project", c.env, "style", "Short paragraphs")
    assert {:error, :memory_disabled} = c.call.("notes", %{})
    assert {:ok, _} = Norn.memory(c.id, true)
    assert {:ok, %{memory: true}} = c.call.("details", %{})

    assert {:ok, [%{scope: "project", key: "style"}, %{scope: "global", key: "units"}]} =
             c.call.("notes", %{})

    assert {:ok, _} = Norn.memory(c.id, false)
    assert {:error, :memory_disabled} = c.call.("notes", %{})
    assert {:ok, _} = Server.request(%{op: "stop"}, c.root)
    assert :ok = Task.await(c.task)
  end
end
