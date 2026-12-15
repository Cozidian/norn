defmodule Norn.EditsTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir
  alias Norn.Tools
  import TestModel, only: [ask: 3]

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "work")
    store = Path.join(tmp, "journals")
    File.mkdir!(root)
    {:ok, env} = Norn.environment(root)
    opts = [model: TestModel, environment: env, tools: [Tools.Read, Tools.Write], store: store]
    {:ok, id} = Norn.session(opts)
    on_exit(fn -> if Process.alive?(env), do: Norn.close_environment(env) end)
    %{env: env, id: id, opts: opts, root: root, draft: Path.join(root, "draft"), store: store}
  end

  test "review uses the actual combined result and undo restores bytes and executable mode", c do
    before = "private nearby text\nold\nnext\n"
    File.write!(c.draft, before)
    File.chmod!(c.draft, 0o750)
    id = c.id
    {:ok, _} = Norn.attach(id)
    edits = [%{old: "old", new: "temp"}, %{old: "temp", new: "Åse"}]
    assert {:ok, "Updated draft"} = ask(id, "apply_patch", %{path: "draft", edits: edits})
    assert_receive {:norn, ^id, run, {:edited, meta}}
    assert %{id: key, run: ^run, created: false, tool: "apply_patch", path: "draft"} = meta
    assert {:ok, [^meta]} = Norn.edits(id)
    refute Map.has_key?(meta, :before)
    refute Map.has_key?(meta, :preview)
    assert {:ok, %{preview: diff, writable: true}} = Norn.edit(id, key)
    assert diff =~ "- old\n+ Åse"
    refute diff =~ "temp"
    assert File.read!(c.draft) == "private nearby text\nÅse\nnext\n"
    assert :ok = Norn.undo(id, key)
    assert_receive {:norn, ^id, nil, {:undone, ^meta}}
    assert File.read!(c.draft) == before
    assert Bitwise.band(File.stat!(c.draft).mode, 0o777) == 0o750
    assert {:error, :unknown_edit} = Norn.undo(id, key)
    assert {:ok, []} = Norn.edits(id)
    refute File.read!(Path.join(c.store, id <> ".jsonl")) =~ "private nearby text"
    refute inspect(Norn.info(id)) =~ "private nearby text"
  end

  test "a peer changing a different line during approval invalidates the original edit", c do
    File.write!(c.draft, "first\nsecond")

    {:ok, id} =
      Norn.session(Keyword.merge(c.opts, mode: "agent", policy: %{"replace_text" => :ask}))

    {:ok, _} = Norn.attach(id)
    proposal = %{"path" => "draft", "old" => "first", "new" => "updated"}
    {:ok, run} = Norn.invoke(id, "replace_text", proposal)
    assert_receive {:norn, ^id, ^run, {:approval, ticket, "replace_text", ^proposal}}, 1000
    refute inspect(Norn.info(id)) =~ "second"
    assert {:ok, %{preview: preview}} = Norn.proposal(id, ticket)
    assert preview =~ "- first\n+ updated\n  second"

    assert {:ok, "Updated draft"} =
             ask(c.id, "replace_text", %{path: "draft", old: "second", new: "peer"})

    :ok = Norn.decide(id, ticket, :allow)
    assert {:error, :stale_request} = Norn.proposal(id, ticket)
    assert_receive {:norn, ^id, ^run, {:finished, {:error, {:conflict, "draft"}}}}, 1000
    assert {:ok, []} = Norn.edits(id)
    assert File.read!(c.draft) == "first\npeer"
  end

  test "undo refuses changed, missing and symlinked targets and keeps the receipt", c do
    assert {:ok, _} = ask(c.id, "create_file", %{path: "draft", content: "made"})
    assert {:ok, [%{id: edit, created: true}]} = Norn.edits(c.id)
    File.write!(c.draft, "user's version")
    assert {:error, {:conflict, "draft"}} = Norn.undo(c.id, edit)
    assert File.read!(c.draft) == "user's version"
    File.rm!(c.draft)
    assert {:error, {:conflict, "draft"}} = Norn.undo(c.id, edit)
    outside = Path.join(c.tmp_dir, "target")
    File.write!(outside, "made")
    File.ln_s!(outside, c.draft)
    assert {:error, {:conflict, "draft"}} = Norn.undo(c.id, edit)
    assert File.read!(outside) == "made"
    assert {:ok, ^outside} = File.read_link(c.draft)
    assert {:ok, [%{id: ^edit}]} = Norn.edits(c.id)
  end

  test "can peel changes back individually, never removing the containing directory", c do
    path = "folder/brief.md"
    assert {:ok, _} = ask(c.id, "create_file", %{path: path, content: "first"})
    assert {:ok, _} = ask(c.id, "replace_text", %{path: path, old: "first", new: "second"})
    assert {:ok, _} = ask(c.id, "replace_text", %{path: path, old: "second", new: "second"})
    assert {:ok, [last, first]} = Norn.edits(c.id)
    assert {:error, {:conflict, ^path}} = Norn.undo(c.id, first.id)
    assert :ok = Norn.undo(c.id, last.id)
    assert {:ok, "first"} = File.read(Path.join(c.root, path))
    assert :ok = Norn.undo(c.id, first.id)
    assert File.dir?(Path.join(c.root, "folder"))
    refute File.exists?(Path.join(c.root, path))
  end

  test "no read grant means no snapshots, and downgrading permissions blocks undo", c do
    for policy <- [:ask, :deny] do
      {:ok, id} = Norn.session(Keyword.put(c.opts, :policy, %{"read_file" => policy}))
      assert {:ok, _} = ask(id, "create_file", %{path: Atom.to_string(policy), content: "ok"})
      assert {:ok, []} = Norn.edits(id)
      [{pid, _}] = Registry.lookup(Norn.Registry, {:session, id})
      assert :sys.get_state(pid).edits == []
    end

    {:ok, _} = ask(c.id, "create_file", %{path: "draft", content: "made"})
    {:ok, [edit]} = Norn.edits(c.id)
    assert {:error, :unknown_tool} = Norn.invoke(c.id, "undo", %{"edit" => edit.id})
    {:ok, run} = Norn.submit(c.id, "wait")
    assert {:error, :busy} = Norn.undo(c.id, edit.id)
    :ok = Norn.cancel(c.id, run)
    assert {:ok, _} = Norn.Runtime.command(c.id, "permissions", %{"mode" => "read"})
    assert {:ok, %{writable: false}} = Norn.edit(c.id, edit.id)
    assert {:error, :denied} = Norn.undo(c.id, edit.id)
    assert {:ok, _} = Norn.Runtime.command(c.id, "permissions", %{"mode" => "chat"})
    assert {:error, :denied} = Norn.edit(c.id, edit.id)
    assert {:ok, []} = Norn.edits(c.id)
    assert File.read!(c.draft) == "made"
  end

  test "the bounded stack is private to a live session, even across recovery", c do
    for n <- 1..18, do: ask(c.id, "create_file", %{path: "draft#{n}", content: "x"})
    {:ok, edits} = Norn.edits(c.id)
    assert length(edits) == 16
    assert hd(edits).path == "draft18"
    assert List.last(edits).path == "draft3"
    {:ok, branch} = Norn.branch(c.id)
    assert {:ok, []} = Norn.edits(branch)
    assert {:error, :unknown_edit} = Norn.undo(branch, hd(edits).id)
    :ok = Norn.close(c.id)
    assert {:ok, _} = Norn.recover(c.id, c.opts)
    assert {:ok, []} = Norn.edits(c.id)
    assert {:error, :unknown_edit} = Norn.undo(c.id, hd(edits).id)
  end

  test "previews include late edits, preserve UTF-8 and report shortened output" do
    top = String.duplicate("nothing here\n", 2000)
    diff = Norn.TextDiff.preview(top <> "old\n", top <> "new\n")
    assert diff =~ "@@ line 1999 @@"
    assert diff =~ "- old\n+ new"
    assert byte_size(diff) < 100
    assert Norn.TextDiff.preview("tail", "tail\n") =~ "No newline at end of file"

    long =
      Norn.TextDiff.preview(String.duplicate("é\n", 2000), String.duplicate("本\n", 2000), 2048)

    assert String.valid?(long)
    assert byte_size(long) <= 2048
    assert long =~ "[preview clipped]"
    assert long =~ "- é"
    assert long =~ "+ 本"
    paragraph = String.duplicate("å本", 42_000)
    excerpt = Norn.TextDiff.preview(paragraph <> "before", paragraph <> "after", 2048)
    assert String.valid?(excerpt)
    assert excerpt =~ "before"
    assert excerpt =~ "after"
    assert Norn.TextDiff.preview(nil, "") =~ "empty file"
  end
end
