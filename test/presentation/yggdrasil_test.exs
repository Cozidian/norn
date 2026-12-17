defmodule Norn.YggdrasilTest do
  use ExUnit.Case, async: true
  alias Norn.Yggdrasil.{Bridge, Server}
  @moduletag :tmp_dir

  defp viewer(c) do
    store = Path.join(c.tmp_dir, "journals")
    {:ok, id} = Norn.session(model: TestModel, store: store, name: "Shared view")
    on_exit(fn -> for key <- Norn.Journal.list(store), do: Norn.close(key) end)
    bridge = %Bridge{endpoint: :local, anchor: id, access: :observe}
    %{bridge: bridge, control: %{bridge | access: :control}, id: id, store: store}
  end

  describe "browser boundary" do
    setup :viewer

    test "read-only requests expose neither prompts nor the action surface", c do
      {:ok, _} = Norn.prompt(c.id, "sensitive phrase")
      {:ok, _} = Norn.submit(c.id, "wait")
      {:ok, _} = Norn.enqueue(c.id, "sensitive phrase")
      {:ok, data} = Bridge.request(c.bridge, %{"op" => "graph"})
      assert [%{name: "Shared view", status: "running", queued: 1}] = data.sessions
      {:ok, events} = Bridge.request(c.bridge, %{"op" => "timeline", "id" => c.id})
      refute JSON.encode!([data, events]) =~ "sensitive phrase"
      refute JSON.encode!([data, events]) =~ c.tmp_dir

      for op <- ~w(details dialogue notes review submit cancel pause_queue allow deny branch fork) do
        assert {:error, :read_only} = Bridge.request(c.bridge, %{"op" => op, "id" => c.id})
      end

      assert Norn.info(c.id).active
      :ok = Norn.cancel(c.id)
    end

    test "even control has no general RPC, permission changes or cross-store access", c do
      {:ok, other} = Norn.session(model: TestModel, store: Path.join(c.tmp_dir, "other"))
      on_exit(fn -> Norn.close(other) end)

      for op <- ~w(history info submit details timeline fork) do
        assert {:error, :not_found} = Bridge.request(c.control, %{"op" => op, "id" => other})
      end

      for op <-
            ~w(invoke ask info approvals always grant close merge new permissions resume open new_session tools files memory remember stop) do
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
          {:ok, viewer} = Norn.Yggdrasil.companion(:local, c.id, :observe)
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
            ~w(app.js dialogs.js ui.js saga.js tree.js raven.js three.min.js style.css THREE-LICENSE) do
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
        response = exchange(url.port, String.replace(req, old, invalid))
        assert String.starts_with?(response, "HTTP/1.1 4")
        refute response =~ c.id
      end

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
    {:ok, run} = call.("submit", %{"prompt" => "Save my field notes", "files" => ["secret"]})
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
    %{root: root, work: work, env: env, task: task, id: id, endpoint: endpoint, call: call}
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
