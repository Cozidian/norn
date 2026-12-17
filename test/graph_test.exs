defmodule Norn.GraphTest do
  use ExUnit.Case, async: true
  alias Norn.{Client, Journal}
  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    space = Path.join(root, "private-workspace")
    File.mkdir!(space)
    {:ok, env} = Norn.environment(space)
    store = Path.join(root, "history")
    opts = [store: store, model: TestModel, mode: "agent", environment: env]
    {:ok, id} = Norn.session(opts)

    on_exit(fn ->
      for key <- Journal.list(store), do: Norn.close(key)
      Norn.close_environment(env)
    end)

    %{opts: opts, store: store, id: id, env: env}
  end

  test "ancestry is independent of the file owner, including after recovery", c do
    id = c.id
    assert {:ok, _} = Norn.prompt(id, "private prompt")
    {:ok, branch} = Norn.branch(id, name: "Edit")
    {:ok, fork} = Norn.fork(id, into: Path.join(c.tmp_dir, "copy"))
    child = Norn.info(fork).environment
    on_exit(fn -> Norn.close_environment(child) end)
    {:ok, peer} = Norn.session(c.opts)
    {:ok, chat} = Norn.handoff(branch, "openai", "unused")
    {:ok, copy} = Norn.continuation(id, store: c.store, model: TestModel)
    {:ok, other} = Norn.session(model: TestModel, store: Path.join(c.tmp_dir, "other"))
    on_exit(fn -> Norn.close(other) end)

    assert {:ok, rows} = Client.graph(:local, branch)
    assert rows == Norn.graph(store: c.store)
    assert Enum.map(rows, & &1.id) == [id, branch, fork, peer, chat, copy]
    assert [root, b, f, p, h, ctn] = rows
    assert root.parent == nil and root.workspace == Norn.Environment.info(c.env).id
    assert b.relation == "branch" and b.parent == id and b.workspace == root.workspace
    assert f.relation == "fork" and f.parent == id and f.workspace != root.workspace
    assert f.backend == "local"
    assert p.parent == nil and p.workspace == root.workspace
    assert h.relation == "handoff" and h.parent == branch and h.workspace == nil
    assert ctn.relation == "continuation" and ctn.parent == id and ctn.workspace == nil
    refute JSON.encode!(rows) =~ "private"
    refute Enum.any?(rows, &Map.has_key?(&1, :title))
    assert Norn.children(id) == [fork]

    File.write!(Path.join(c.tmp_dir, "copy/created.txt"), "change")
    assert {:ok, ["created.txt"]} = Norn.merge(id, fork, ["created.txt"])
    assert %{merged: 1} = Enum.find(Norn.graph(store: c.store), &(&1.id == fork))
    :ok = Norn.close(fork)
    {:ok, ^fork} = Norn.recover(fork, store: c.store, model: TestModel)

    assert %{origin: nil, environment: nil, tools: [], parent: ^id, relation: "fork"} =
             Norn.info(fork)

    assert List.last(Norn.graph(store: c.store)).merged == 1
    assert Norn.children(id) == []
    assert {:error, :not_a_child} = Norn.diff(id, fork)
  end

  test "bounds and validates the public timeline, even if later records gain new fields", c do
    assert {:ok, _} = Norn.prompt(c.id, "private contents")
    assert {:ok, page} = Client.command(:local, c.id, "timeline")
    assert Enum.map(page.events, & &1.type) == ~w(opened started model_started finished)
    refute JSON.encode!(page) =~ "private"

    assert {:ok, %{events: []}} =
             Client.command(:local, c.id, "timeline", %{"cursor" => page.cursor})

    assert {:error, :invalid_cursor} = Norn.Timeline.read(c.store, c.id, 1)
    assert {:error, :invalid_cursor} = Norn.Timeline.read(c.store, c.id, -1)
    path = Path.join(c.store, c.id <> ".jsonl")
    row = JSON.encode!(%{at: 1, type: "permission", action: "allow", request: "private"})
    unknown = JSON.encode!(%{at: 2, type: "private"})
    File.write!(path, [List.duplicate([row, "\n"], 163), unknown, "\n{"], [:append])

    assert {:ok, %{events: events, omitted: 3, cursor: cursor}} =
             Norn.Timeline.read(c.store, c.id, page.cursor)

    assert length(events) == 160
    assert Enum.uniq(events) == [%{at: 1, type: "permission", action: "allow"}]
    assert cursor == File.stat!(path).size - 1
  end

  test "invalid names are rejected before creating an environment or journal", c do
    dir = Path.join(c.tmp_dir, "copy")
    assert {:error, :invalid_session_name} = Norn.branch(c.id, name: "a\nb")
    assert {:error, :invalid_session_name} = Norn.fork(c.id, into: dir, name: %{})
    refute File.exists?(dir)
    assert Journal.list(c.store) == [c.id]
  end
end
