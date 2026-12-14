defmodule Norn.AdapterContractTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir

  defmodule Adapter do
    @behaviour Norn.Model
    @behaviour Norn.Tool

    @impl Norn.Model
    def chat_stream(messages, _, _, delta) do
      case List.last(messages) do
        %{role: :tool, content: result} ->
          {:ok, result}

        %{content: "invalid text"} ->
          {:ok, <<255>>}

        %{content: "stream"} ->
          delta.(<<224>>)

        %{content: "nil usage"} ->
          {:ok, "partial", nil}

        %{content: "usage"} ->
          {:ok, "partial",
           %{
             input_tokens: 3,
             total_tokens: :unknown,
             cost_usd: -1,
             limits: %{"remaining" => "42", "bad" => self()},
             extra: "private"
           }}

        %{content: "bad calls"} ->
          {:tools,
           [
             %{name: "echo", arguments: %{"text" => "ok"}},
             %{name: "echo", arguments: %{"text" => self()}}
           ]}

        %{content: "bad id"} ->
          {:tools, [%{id: 3, name: "echo", arguments: %{"text" => "ok"}}]}

        %{content: "bad output"} ->
          {:tools, [%{name: "echo", arguments: %{"text" => "bad"}, extra: "private"}]}

        _ ->
          {:ok, "ready"}
      end
    end

    @impl Norn.Tool
    def tools, do: [%{name: "echo", description: "Echo", fields: %{"text" => "Text"}}]

    @impl Norn.Tool
    def call("echo", %{"text" => "bad"}, nil), do: {:ok, <<249>>}
    def call("echo", %{"text" => text}, nil), do: {:ok, text}
  end

  defmodule Agent do
    def run(messages, _, _, emit, _) do
      case List.last(messages).content do
        "progress" -> emit.({:agent_progress, <<255>>})
        "unexpected" -> :oops
        "bad actions" -> {:ok, "unsafe", [%{role: :tool, name: "test", content: self()}]}
        "private" -> {:ok, "fine", [%{role: :assistant, content: "note", private: "secret"}]}
        _ -> {:ok, "ready", []}
      end
    end
  end

  setup %{tmp_dir: tmp} do
    store = Path.join(tmp, "journal")
    {:ok, id} = Norn.session(model: Adapter, tools: [Adapter], store: store)
    on_exit(fn -> Norn.close(id) end)
    %{store: store, id: id}
  end

  test "invalid prompts and provider results do not terminate a durable session", %{
    id: id,
    store: store
  } do
    assert {:error, :invalid_prompt} = Norn.prompt(id, <<255>>)
    assert {:error, :invalid_response} = Norn.prompt(id, "invalid text")
    assert {:error, :invalid_response} = Norn.prompt(id, "stream")
    assert {:ok, "ready"} = Norn.prompt(id, "continue")
    assert :ok = Norn.close(id)
    assert {:ok, ^id} = Norn.recover(id, store: store, model: Adapter)
    assert {:ok, "ready"} = Norn.prompt(id, "after recovery")
    assert Norn.info(id).history |> length() == 4
  end

  test "validate all call IDs and arguments before any batch side effect", %{id: id} do
    {:ok, _} = Norn.attach(id)
    assert {:error, :invalid_tool_calls} = Norn.prompt(id, "bad calls")
    assert {:error, :invalid_tool_calls} = Norn.prompt(id, "bad id")
    assert {:error, :invalid_arguments} = Norn.invoke(id, "echo", %{"text" => <<255>>})
    refute_received {:norn, ^id, _, {:tool_started, _, _}}
    assert {:ok, "ready"} = Norn.prompt(id, "continue")
  end

  test "bad tool output becomes a failed tool result and the original journal stays readable", %{
    id: id,
    store: store
  } do
    assert {:ok, "Error: :invalid_tool_result"} = Norn.prompt(id, "bad output")
    {:ok, _} = Norn.attach(id)
    assert {:ok, run} = Norn.invoke(id, "echo", %{"text" => "bad"})
    assert_receive {:norn, ^id, ^run, {:finished, {:error, :invalid_tool_result}}}, 1000
    assert {:ok, "ready"} = Norn.prompt(id, "continue")
    assert {:ok, %{history: [_, _, %{failed: true} | _]}} = Norn.Journal.restore(store, id)
    refute File.read!(Path.join(store, id <> ".jsonl")) =~ "private"
  end

  test "usage normalization keeps public measurements and missing data still blocks capped calls",
       c do
    assert {:ok, "partial"} = Norn.prompt(c.id, "nil usage")
    {:ok, _} = Norn.attach(c.id)
    assert {:ok, "partial"} = Norn.prompt(c.id, "usage")
    assert_received {:norn, _, _, {:usage, report}}
    assert report == %{input_tokens: 3, limits: %{"remaining" => "42"}}
    assert %{reports: 2, coverage: %{input_tokens: 1}} = Norn.info(c.id).usage
    assert :ok = Norn.close(c.id)
    assert {:ok, id} = Norn.recover(c.id, store: c.store, model: Adapter, max_tokens: 400)
    assert {:error, {:unreported_usage, :tokens}} = Norn.prompt(id, "again")
  end

  test "managed agents cannot persist raw provider state or corrupt a session with malformed actions",
       c do
    {:ok, id} = Norn.session(model: Agent, store: c.store)

    for prompt <- ["progress", "unexpected", "bad actions"] do
      assert {:error, :invalid_response} = Norn.prompt(id, prompt)
    end

    assert {:ok, "fine"} = Norn.prompt(id, "private")
    assert {:ok, "ready"} = Norn.prompt(id, "again")
    assert :ok = Norn.close(id)
    assert {:ok, _} = Norn.Journal.restore(c.store, id)
    refute File.read!(Path.join(c.store, id <> ".jsonl")) =~ "secret"
  end

  test "invalid extensions and metadata are rejected before starting a worker" do
    assert {:error, :invalid_provider} = Norn.session(model: String)
    assert {:error, :invalid_tool} = Norn.session(model: Adapter, tools: [String])
    assert {:error, :invalid_system_prompt} = Norn.session(model: Adapter, system: 123)
    assert {:error, :invalid_session_name} = Norn.session(model: Adapter, name: "\n")
    assert {:error, :invalid_budget_or_timeout} = Norn.session(model: Adapter, timeout: 10 ** 30)
    job = %{id: "bad", prompt: "no", options: [model: Adapter, system: <<255>>]}
    assert {:error, :invalid_plan} = Norn.Team.async([job])
  end
end
