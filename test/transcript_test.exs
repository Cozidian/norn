defmodule Norn.TranscriptTest do
  use ExUnit.Case, async: true
  alias Norn.{Activity, Transcript}

  test "pages omit tool and system content, preserve steering and ignore later appends" do
    groups =
      for n <- 1..120 do
        [
          %{role: :user, content: "question #{n}"},
          %{role: :assistant, calls: [%{name: "test"}], content: ""},
          %{role: :tool, name: "test", content: "large secret tool body"},
          %{role: :user, steering: true, content: "correction #{n}"},
          %{role: :assistant, content: "answer #{n}"}
        ]
      end

    history = [%{role: :system, content: "private instructions"} | List.flatten(groups)]
    assert {:ok, last} = Transcript.page(history, nil)
    assert length(last.messages) == 160
    assert %{turn: 120, content: "answer 120"} = List.last(last.messages)
    assert Enum.at(last.messages, -2).steering
    assert last.total == 601
    assert last.turns == 120
    refute JSON.encode!(last) =~ "secret"
    fresh = history ++ [%{role: :user, content: "later"}]
    assert {:ok, middle} = Transcript.page(fresh, last.before)
    assert {:ok, first} = Transcript.page(fresh, middle.before)
    assert first.before == nil
    combined = first.messages ++ middle.messages ++ last.messages
    assert length(combined) == 360
    assert Enum.map(combined, & &1.turn) == for(n <- 1..120, _ <- 1..3, do: n)

    assert Enum.map(combined, & &1.content) ==
             for(n <- 1..120, key <- ~w(question correction answer), do: "#{key} #{n}")

    for bad <- [false, -1, 602, "2", :invalid] do
      assert {:error, :invalid_cursor} = Transcript.page(history, bad)
    end
  end

  test "clipping is explicit, byte bounded and never changes the source or splits UTF-8" do
    content = "start" <> String.duplicate("文🟣", 40_000) <> "finish"
    messages = for _ <- 1..4, do: %{role: :user, content: content}
    assert {:ok, %{clipped: 2, before: 2, messages: [a, b]}} = Transcript.page(messages, nil)
    assert a.clipped and b.clipped
    assert String.valid?(a.content)
    assert byte_size(a.content) <= 128 * 1024
    assert String.starts_with?(a.content, "start")
    assert String.ends_with?(a.content, "finish")
    assert a.content =~ "[message clipped]"
    assert {^messages, nil} = Transcript.window(messages, :all)
    assert {[], nil} = Transcript.window(messages, :none)
  end

  test "the transient snapshot bounds streaming and retains only tool status" do
    activity =
      Activity.new()
      |> Activity.observe(:model_started)
      |> Activity.observe({:agent_progress, "reading"})
      |> Activity.observe({:delta, String.duplicate("å本", 16_000) <> "end"})

    assert activity.clipped
    assert String.valid?(activity.partial)
    assert byte_size(activity.partial) <= 65_536
    assert String.ends_with?(activity.partial, "end")

    a =
      Enum.reduce(1..20, activity, fn n, acc ->
        acc
        |> Activity.observe({:tool_started, "tool#{n}", %{"content" => "sensitive"}})
        |> Activity.observe({:tool_finished, "tool#{n}", {:ok, "private"}})
      end)

    assert a.partial == ""
    refute a.clipped
    assert a.calls == 20
    assert length(a.recent) == 8
    assert hd(a.recent) == %{name: "tool20", ok: true}
    refute inspect(a) =~ "private"
    refute inspect(a) =~ "sensitive"
  end
end
