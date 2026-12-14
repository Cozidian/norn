defmodule NornTest do
  use ExUnit.Case, async: true
  import ExUnit.CaptureLog

  defmodule Counter do
    @behaviour Norn.Tool
    def tools, do: [%{name: "length", description: "Count letters", fields: %{"text" => "Text"}}]
    def call("length", %{"text" => text}, nil), do: {:ok, to_string(String.length(text))}
  end

  defmodule Forever do
    @behaviour Norn.Model
    def chat(_, _, _), do: {:tools, [%{name: "unknown", arguments: %{}}]}
  end

  setup do
    {:ok, id} = Norn.session(model: TestModel)
    on_exit(fn -> Norn.close(id) end)
    %{id: id}
  end

  test "a session works without tools, files or a domain", %{id: id} do
    assert id in Norn.sessions()
    assert {:ok, "hello"} = Norn.prompt(id, "hello")
    assert %{history: [%{role: :user}, %{role: :assistant}], active: nil} = Norn.info(id)
    assert {:error, :no_environment} = Norn.fork(id, into: "unused")
    assert {:error, :idle} = Norn.cancel(id)
    assert {:error, :not_found} = Norn.info("missing")
  end

  test "attaching twice is idempotent, observers can leave independently", %{id: id} do
    {:ok, _} = Norn.attach(id)
    {:ok, _} = Norn.attach(id)
    me = self()

    watcher =
      Task.async(fn ->
        {:ok, _} = Norn.attach(id)
        send(me, :ready)

        receive do
          {:norn, ^id, ref, {:finished, result}} -> {ref, result}
        end
      end)

    assert_receive :ready
    {:ok, ref} = Norn.submit(id, "test")
    assert_receive {:norn, ^id, ^ref, {:started, "test"}}
    assert_receive {:norn, ^id, ^ref, {:context, %{omitted: 0, clipped: 0}}}
    assert_receive {:norn, ^id, ^ref, :model_started}
    assert_receive {:norn, ^id, ^ref, {:usage, %{}}}
    assert_receive {:norn, ^id, ^ref, {:finished, {:ok, "test"}}}
    assert {^ref, {:ok, "test"}} = Task.await(watcher)
    :ok = Norn.detach(id)
    {:ok, _} = Norn.prompt(id, "again")
    refute_received {:norn, ^id, _, _}
  end

  test "an unresponsive model doesn't block the session or survive cancellation", %{id: id} do
    {:ok, _} = Norn.attach(id)
    client = Task.async(fn -> Norn.prompt(id, "wait") end)
    assert_receive {:norn, ^id, ref, :model_started}
    assert %{active: %{id: ^ref, prompt: "wait"}} = Norn.info(id)
    assert {:error, :busy} = Norn.submit(id, "another")
    assert {:error, :busy} = Norn.fork(id, into: "unused")
    assert :ok = Norn.cancel(id)
    assert {:error, :cancelled} = Task.await(client)
    assert_receive {:norn, ^id, ^ref, {:finished, {:error, :cancelled}}}
    assert [] = Norn.info(id).history
    assert {:ok, "ready"} = Norn.prompt(id, "ready")
  end

  test "a disconnected client leaves its session alive", %{id: id} do
    Task.async(fn ->
      {:ok, _} = Norn.attach(id)
      {:ok, _} = Norn.submit(id, "wait")
    end)
    |> Task.await()

    assert {:ok, %{active: %{prompt: "wait"}}} = Norn.attach(id)
    assert :ok = Norn.cancel(id)
  end

  test "a crashed provider leaves the previous history usable", %{id: id} do
    {:ok, _} = Norn.prompt(id, "first")

    capture_log(fn ->
      assert {:error, {:run_crashed, :test_crash}} = Norn.prompt(id, "crash")
    end)

    assert %{history: [_, _], active: nil} = Norn.info(id)
    assert {:ok, "next"} = Norn.prompt(id, "next")
  end

  test "tool sets are local to a session and validate all arguments", %{id: empty} do
    {:ok, id} = Norn.session(model: TestModel, tools: [Counter])
    {:ok, _} = Norn.attach(id)
    assert {:ok, "3"} = TestModel.ask(id, "length", %{text: "abc"})
    assert_receive {:norn, ^id, _, {:tool_started, "length", %{"text" => "abc"}}}
    assert_receive {:norn, ^id, _, {:tool_finished, "length", {:ok, "3"}}}
    assert {:ok, "Error: :unknown_tool"} = TestModel.ask(empty, "length", %{})
    assert {:ok, "Error: :invalid_arguments"} = TestModel.ask(id, "length", %{text: 3})
    assert {:error, :duplicate_tool} = Norn.session(model: TestModel, tools: [Counter, Counter])
    assert :ok = Norn.close(id)
    assert_receive {:norn, ^id, nil, :closed}
  end

  test "tool loops stop at their configured model call budget" do
    {:ok, id} = Norn.session(model: Forever, max_steps: 2)
    {:ok, _} = Norn.attach(id)
    assert {:error, :step_limit} = Norn.prompt(id, "loop")
    assert_received {:norn, ^id, _, :model_started}
    assert_received {:norn, ^id, _, :model_started}
    refute_received {:norn, ^id, _, :model_started}
    Norn.close(id)
  end
end
