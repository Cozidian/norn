defmodule Norn.ServiceTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO
  alias Norn.{Server, Journal}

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

  test "piped prompts preserve newlines and report a failed run", %{root: root} do
    previous = System.get_env("NORN_HOME")
    System.put_env("NORN_HOME", root)

    on_exit(fn ->
      if previous, do: System.put_env("NORN_HOME", previous), else: System.delete_env("NORN_HOME")
    end)

    assert capture_io("first\nsecond\n", fn ->
             assert :ok = Norn.CLI.run(~w(ask --provider test --model offline))
           end) == "first\nsecond\n"

    [id] = Journal.list(Path.join(root, "history"))

    assert {:ok, %{history: [%{content: "first\nsecond"}, _]}} =
             Journal.restore(Path.join(root, "history"), id)

    assert {:error, :context_limit} =
             Norn.CLI.run(~w(ask --provider test --model offline --context-bytes 1 test))

    task = start(root)
    stop(root, task)
  end
end
