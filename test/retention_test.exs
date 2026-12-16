defmodule Norn.RetentionTest do
  use ExUnit.Case
  alias Norn.Journal
  alias Norn.Journal.Retention
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    previous = System.get_env("NORN_HOME")
    System.put_env("NORN_HOME", Path.join(tmp, "private"))

    on_exit(fn ->
      for id <- Journal.list(Journal.history()), do: Norn.close(id)
      if previous, do: System.put_env("NORN_HOME", previous), else: System.delete_env("NORN_HOME")
    end)

    :ok
  end

  defp file(id), do: Path.join(Journal.history(), id <> ".jsonl")
  defp age(path), do: File.touch!(path, System.system_time(:second) - 32 * 86_400)

  defp closed do
    {:ok, id} = Norn.session(store: Journal.history(), model: TestModel)
    {:ok, _} = Norn.prompt(id, "sensitive input")
    :ok = Norn.close(id)
    age(file(id))
    id
  end

  test "preview is read-only, apply removes only expired standalone history" do
    assert {:ok, %{ids: [], bytes: 0}} = Retention.prune(30)
    refute File.exists?(Journal.root())
    id = closed()
    bytes = File.stat!(file(id)).size
    recent = closed()
    File.touch!(file(recent))
    {:ok, service} = Norn.session(store: Journal.store(), model: TestModel)
    :ok = Norn.close(service)
    service_file = Path.join(Journal.store(), service <> ".jsonl")
    age(service_file)

    for other <- ["memory.json", "saved.norn.json", "personal.jsonl"] do
      path = Path.join(Journal.history(), other)
      File.cp!(file(id), path)
      age(path)
    end

    assert {:ok, %{applied: false, ids: [^id], bytes: ^bytes, skipped: 1} = report} =
             Retention.prune(30)

    refute JSON.encode!(report) =~ "sensitive input"
    assert File.exists?(file(id))
    assert {:ok, %{applied: true, ids: [^id], bytes: ^bytes}} = Retention.prune(30, true)
    refute File.exists?(file(id))
    assert File.exists?(file(recent))
    assert File.exists?(service_file)

    for other <- ["memory.json", "saved.norn.json", "personal.jsonl"] do
      assert File.exists?(Path.join(Journal.history(), other))
    end

    assert {:ok, %{ids: []}} = Retention.prune(30, true)
  end

  test "active, in-place recovered, interrupted and older unmarked histories stay protected" do
    {:ok, active} = Norn.session(store: Journal.history(), model: TestModel)
    age(file(active))
    recovered = closed()
    assert {:ok, ^recovered} = Norn.recover(recovered, store: Journal.history(), model: TestModel)
    age(file(recovered))
    {:ok, interrupted} = Norn.session(store: Journal.history(), model: TestModel)
    {:ok, _} = Norn.submit(interrupted, "wait")
    :ok = Norn.close(interrupted)
    age(file(interrupted))

    legacy = closed()
    rows = File.read!(file(legacy)) |> String.split("\n", trim: true)
    File.write!(file(legacy), Enum.join(Enum.drop(rows, -1), "\n") <> "\n")
    age(file(legacy))

    assert {:ok, %{ids: [], skipped: 4}} = Retention.prune(30, true)
    assert :ok = Norn.close(recovered)
    age(file(recovered))
    assert {:ok, %{ids: [^recovered]}} = Retention.prune(30, true)
    for id <- [active, interrupted, legacy], do: assert(File.exists?(file(id)))
  end

  test "partial, malformed, linked, busy and insufficiently private histories are skipped", c do
    for tail <- ["{", "bad\n", "{}\n"] do
      path = file(closed())
      File.write!(path, tail, [:append])
      age(path)
    end

    linked = file(closed())
    File.ln!(linked, Path.join(c.tmp_dir, "outside"))
    File.ln_s!(linked, file(Journal.id()))
    public = file(closed())
    File.chmod!(public, 0o644)
    busy = closed()
    File.mkdir!(Path.join(Journal.history(), "." <> busy <> ".lock"))

    assert {:error, :journal_busy} =
             Norn.recover(busy, store: Journal.history(), model: TestModel)

    assert {:ok, %{ids: [], skipped: 7}} = Retention.prune(30, true)
    assert length(Journal.list(Journal.history())) == 7
  end

  test "unsafe directory and invalid ages fail closed" do
    id = closed()
    for days <- [0, -1, 0.5, "1", nil], do: assert({:error, _} = Retention.prune(days, true))
    assert {:error, _} = Retention.prune(1, :apply)
    File.chmod!(Journal.history(), 0o755)
    assert {:error, :private_directory_required} = Retention.prune(1, true)
    File.chmod!(Journal.history(), 0o700)
    moved = Path.join(Journal.root(), "other")
    File.rename!(Journal.history(), moved)
    File.ln_s!(moved, Journal.history())
    assert {:error, :private_directory_required} = Retention.prune(1, true)
    assert File.exists?(file(id))
  end
end
