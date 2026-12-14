defmodule Norn.JournalTest do
  use ExUnit.Case, async: true
  alias Norn.Journal
  @moduletag :tmp_dir

  setup %{tmp_dir: store} do
    id = Journal.id()
    file = Path.join(store, id <> ".jsonl")
    initial = JSON.encode!(%{type: "opened", version: 1, messages: []}) <> "\n"
    File.write!(file, initial)
    %{store: store, id: id, journal: file, initial: initial}
  end

  defp rows(c, cursor \\ 0), do: Journal.reduce(c.store, c.id, [], &[&1 | &2], cursor)

  test "a byte cursor follows complete multibyte records once, including a large split record",
       c do
    assert {:ok, [%{"type" => "opened"}], cursor} = rows(c)
    assert cursor == byte_size(c.initial)
    text = String.duplicate("漢🌐\n", 72_000)
    large = JSON.encode!(%{type: "note", text: text})
    File.write!(c.journal, large, [:append])
    assert {:ok, [], ^cursor} = rows(c, cursor)
    File.write!(c.journal, "\n" <> JSON.encode!(%{type: "last"}) <> "\n{", [:append])
    assert {:ok, [%{"type" => "last"}, %{"text" => ^text}], final} = rows(c, cursor)
    assert final == File.stat!(c.journal).size - 1
    assert {:ok, [], ^final} = rows(c, final)
    File.write!(c.journal, "\"type\":\"more\"}\n", [:append])
    assert {:ok, [%{"type" => "more"}], next} = rows(c, final)
    assert next == File.stat!(c.journal).size
    for offset <- [-1, 1, next + 1, nil], do: assert({:error, :invalid_cursor} = rows(c, offset))
  end

  test "a scan stops at its initial size and leaves concurrent append operations for the next poll",
       c do
    append = fn _, _ ->
      File.write!(c.journal, JSON.encode!(%{type: "appended"}) <> "\n", [:append])
    end

    assert {:ok, :ok, offset} = Journal.reduce(c.store, c.id, nil, append)
    assert offset == byte_size(c.initial)
    assert {:ok, [%{"type" => "appended"}], _} = rows(c, offset)
  end

  test "repair drops only an incomplete tail, while complete malformed records fail closed", c do
    File.write!(c.journal, String.duplicate("x", 300_000), [:append])
    assert :ok = Journal.repair(c.store, c.id)
    assert File.read!(c.journal) == c.initial
    File.write!(c.journal, "bad\n", [:append])
    assert {:error, :invalid_journal} = Journal.restore(c.store, c.id)
    assert {:error, :invalid_journal} = Journal.stats(c.store, c.id)
    assert :ok = Journal.repair(c.store, c.id)
    assert File.read!(c.journal) == c.initial <> "bad\n"
    File.write!(c.journal, "partial")
    assert {:error, :invalid_journal} = Journal.repair(c.store, c.id)
    assert File.read!(c.journal) == "partial"
    File.ln_s!(c.journal, Path.join(c.store, "link.jsonl"))
    assert {:error, :not_found} = Journal.events(c.store, "link")
    assert {:error, _} = Journal.repair(c.store, "link")
  end

  test "retaining the latest small result never pins a full unrelated transcript", c do
    value = String.duplicate("y", 8192)

    records = [
      %{type: "started", prompt: "", tool: "read_file"},
      %{type: "tool_started", name: "read_file"},
      %{type: "tool_finished", name: "read_file", output: value, ok: true},
      %{type: "usage", report: %{total_tokens: 3, limits: %{}}},
      %{type: "finished", messages: [], ok: true, duration_ms: 12}
    ]

    batch = Enum.map(records, &[JSON.encode!(&1), "\n"])
    File.write!(c.journal, List.duplicate(batch, 150), [:append])
    assert {:ok, %{last: {:ok, ^value = output}, history: []}} = Journal.restore(c.store, c.id)
    assert :binary.referenced_byte_size(output) < 16_384

    assert {:ok,
            %{
              events: %{"usage" => 150},
              tools: %{"read_file" => 150},
              duration_ms: 1800,
              usage: %{"total_tokens" => 450},
              failures: 0
            }} = Journal.stats(c.store, c.id)
  end
end
