defmodule Norn.DirectoryTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    store = Path.join(dir, "sessions")
    {:ok, id} = Norn.session(model: TestModel, store: store)
    on_exit(fn -> for key <- Norn.Journal.list(store), do: Norn.close(key) end)
    %{store: store, id: id}
  end

  test "a registry query never asks a busy peer for its transcript and stays within its store",
       c do
    {:ok, second} = Norn.branch(c.id)
    {:ok, _} = Norn.prompt(second, "Résumé\nfollow-up details")
    {:ok, other} = Norn.session(model: TestModel, store: Path.join(c.tmp_dir, "other"))
    on_exit(fn -> Norn.close(other) end)

    [{pid, _}] = Registry.lookup(Norn.Registry, {:session, second})
    :ok = :sys.suspend(pid)

    try do
      task = Task.async(fn -> Norn.Runtime.command(c.id, "sessions") end)
      assert {:ok, [active, peer]} = Task.await(task, 1000)
      assert active.id == c.id
      assert peer.id == second
      assert peer.title == "Résumé follow-up details"
      assert peer.turns == 1
      assert peer.status == "idle"
      refute Map.has_key?(peer, :history)
      refute Map.has_key?(peer, :approval)
    after
      :ok = :sys.resume(pid)
    end

    assert {:error, :not_found} = Norn.Runtime.command(c.id, "resume", %{"target" => other})
    :ok = Norn.close(second)
    assert {:ok, [%{id: id}]} = Norn.Directory.list(c.id)
    assert id == c.id
  end

  test "a saved summary counts complete turns, honors renames and ignores a torn final record",
       c do
    id = c.id
    assert {:ok, _} = Norn.prompt(id, "Initial title")
    assert {:error, :invalid_session_name} = Norn.rename(id, "  ")
    assert {:error, :invalid_session_name} = Norn.rename(id, "A\nevil")
    assert {:error, :invalid_session_name} = Norn.rename(id, String.duplicate("é", 81))
    assert :ok = Norn.rename(id, "  Arbeid  ")
    assert {:ok, _} = Norn.submit(id, "wait")
    assert {:ok, _} = Norn.enqueue(id, "held")
    assert :ok = Norn.cancel(id)
    {:ok, peer} = Norn.branch(id)
    assert {:ok, []} = Norn.Runtime.command(peer, "saved")
    :ok = Norn.close(id)
    path = Path.join(c.store, id <> ".jsonl")
    File.write!(path, "{", [:append])
    File.write!(Path.join(c.store, "incompatible.jsonl"), "[invalid]\n")
    File.ln_s!(path, Path.join(c.store, "linked.jsonl"))
    assert {:ok, [item]} = Norn.Runtime.command(peer, "saved")

    assert %{
             id: ^id,
             name: "Arbeid",
             title: "Initial title",
             queued: 1,
             status: "paused",
             turns: 1
           } = item

    assert {:ok, ^id} = Norn.recover(id, model: TestModel, store: c.store)
    assert Norn.info(id).name == "Arbeid"
  end

  test "a local continuation leaves the source intact and carries no pending grants or actions",
       c do
    {:ok, _} = Norn.prompt(c.id, "original request")
    :ok = Norn.rename(c.id, "Study")
    {:ok, _} = Norn.attach(c.id)
    {:ok, run} = Norn.submit(c.id, "wait")
    assert_receive {:norn, _, ^run, :model_started}, 1000
    {:ok, _} = Norn.enqueue(c.id, "should stay behind")
    path = Path.join(c.store, c.id <> ".jsonl")
    original = File.read!(path)
    {:ok, copy} = Norn.continuation(c.id, model: TestModel, store: c.store)
    assert copy != c.id

    assert %{
             name: "Study",
             active: nil,
             tools: [],
             environment: nil,
             queue: %{items: []},
             history: [_, _]
           } = Norn.info(copy)

    assert {:ok, "separate"} = Norn.prompt(copy, "separate")
    assert File.read!(path) == original
    assert {:ok, [%{"parent" => parent} | _]} = Norn.Journal.events(c.store, copy)
    assert parent == c.id
    assert %{items: [_]} = Norn.queue(c.id)
  end

  test "activity subscriptions can be released without leaving an idle watcher", c do
    id = c.id
    {:ok, _, sub} = Norn.Client.subscribe(:local, id, activity: true)
    {:ok, peer} = Norn.branch(id)
    assert_receive {:norn, ^id, nil, :sessions_changed}
    assert :ok = Norn.Client.unsubscribe(sub)
    assert :ok = Norn.rename(peer, "Renamed")
    refute_received {:norn, ^id, nil, :sessions_changed}
  end
end
