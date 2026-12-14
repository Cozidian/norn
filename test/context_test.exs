defmodule Norn.ContextTest do
  use ExUnit.Case, async: true
  alias Norn.Context

  defp turn(outputs) do
    calls =
      Enum.with_index(outputs, fn _, i ->
        %{name: "read_file", arguments: %{"path" => "report#{i}.md"}, id: "call#{i}"}
      end)

    results =
      Enum.zip_with(calls, outputs, fn c, text ->
        %{role: :tool, name: c.name, content: text, call_id: c.id}
      end)

    [%{role: :user, content: "Review"}, %{role: :assistant, content: "", calls: calls} | results]
  end

  defp verify(messages, limit) do
    assert {:ok, projected, report} = Context.project(messages, limit)

    bytes =
      projected |> Enum.map(&Map.drop(&1, [:replay, :image])) |> JSON.encode!() |> byte_size()

    assert report.bytes == bytes
    assert report.limit == limit
    if limit, do: assert(bytes <= limit)
    assert Enum.all?(projected, &String.valid?(&1.content))
    {projected, report}
  end

  test "parallel read results share bytes, keep their IDs and preserve the full transcript" do
    for glyph <- ["a", "漢", "🌐", "\t\n\"\\", "\0"] do
      text = String.duplicate(glyph, 60_000)
      [prompt, calls | original] = messages = turn(List.duplicate(text, 8))

      assert {[^prompt, ^calls | results], %{clipped: 8, omitted: 0, recap: false}} =
               verify(messages, 196_608)

      assert Enum.map(results, & &1.call_id) == Enum.map(calls.calls, & &1.id)

      for result <- results do
        assert String.starts_with?(result.content, glyph)
        assert result.content =~ "[Tool output clipped"
      end

      assert Enum.all?(original, &(&1.content == text))
    end
  end

  test "small outputs remain complete, steering and requests are indivisible" do
    instructions = %{role: :system, content: "keep"}
    steer = %{role: :user, content: "skip the appendix", steering: true}

    [prompt, calls, first | tools] =
      turn(["ok" | List.duplicate(String.duplicate("ä", 20_000), 15)])

    messages = [instructions, prompt, calls, first] ++ tools ++ [steer]

    assert {[^instructions, ^prompt, ^calls, ^first | results], %{clipped: 15}} =
             verify(messages, 8192)

    assert List.last(results) == steer
    assert {:error, :context_limit} = Context.project(messages, 1000)
    assert {:error, :context_limit} = Context.project([instructions, prompt, steer], 75)
  end

  test "the byte count excludes transient replay and image blocks, including at exact capacity" do
    messages = [
      %{role: :user, content: "prompt", image: String.duplicate("p", 100_000)},
      %{role: :assistant, content: "answer", replay: %{"scratch" => "data"}}
    ]

    assert {^messages, %{bytes: n}} = verify(messages, nil)
    assert {^messages, _} = verify(messages, n)
    assert {:error, :context_limit} = Context.project(messages, n - 1)
    assert {[], %{bytes: 2}} = verify([], 2)
    assert {:error, :context_limit} = Context.project([], 1)
  end

  test "a recap stays within budget and excludes raw interrupted tool evidence" do
    [user, interrupted] =
      Norn.Journal.interrupted(%{
        prompt: "please check",
        actions: [%{"data" => String.duplicate("private", 2000)}]
      })

    latest = %{role: :user, content: "again"}

    assert {[brief, _, ^latest], %{omitted: 2, recap: true}} =
             verify([user, interrupted, latest], 900)

    assert brief.content =~ "please check"
    assert brief.content =~ "Run interrupted"
    refute brief.content =~ "private"
  end

  test "mixed escaped and multibyte content fits across a range of byte boundaries" do
    messages = turn(["hi", String.duplicate("\t漢\"🌐\0", 120), String.duplicate("test", 250)])
    for cap <- 700..3200//13, do: verify(messages, cap)
  end
end
