defmodule Norn.HandoffTest do
  use ExUnit.Case
  @moduletag :tmp_dir

  defmodule Destination do
    def chat(messages, tools, opts) do
      {:ok, JSON.encode!(%{model: opts[:model], messages: messages, tools: tools})}
    end
  end

  setup %{tmp_dir: tmp} do
    previous = Application.get_env(:norn, :providers, %{})
    Application.put_env(:norn, :providers, %{"destination" => Destination})
    work = Path.join(tmp, "work")
    store = Path.join(tmp, "journals")
    File.mkdir!(work)
    {:ok, env} = Norn.environment(work)

    on_exit(fn ->
      Application.put_env(:norn, :providers, previous)
      for id <- Norn.Journal.list(store), do: Norn.close(id)
      if Process.alive?(env), do: Norn.close_environment(env)
    end)

    %{env: env, store: store}
  end

  test "dialogue transfer crosses providers without bringing private instructions or capabilities",
       c do
    messages = [
      %{role: :system, content: "secret instructions"},
      %{role: :user, content: "prepare a brief"},
      %{
        role: :assistant,
        content: "",
        calls: [%{name: "read_file", arguments: %{"path" => "secret.txt"}}]
      },
      %{role: :tool, name: "read_file", content: "secret file body"},
      %{role: :user, content: "shorter", steering: true},
      %{role: :assistant, content: "one line"},
      %{role: :user, content: "skip this prompt"},
      %{role: :assistant, content: "skip this answer"}
    ]

    file = Path.join(c.tmp_dir, "prior.json")
    :ok = Norn.Checkpoint.save(file, messages)

    {:ok, from} =
      Norn.resume(file,
        environment: c.env,
        store: c.store,
        model: TestModel,
        mode: "agent",
        memory: true,
        skills: %Norn.Skills{plain: ["secret instructions"]},
        policy: %{"bash" => :deny}
      )

    assert Norn.info(from).memory
    assert {:ok, to} = Norn.handoff(from, "destination", "second", turn: 1)
    assert from != to

    assert %{
             mode: "chat",
             active: nil,
             last: nil,
             memory: false,
             environment: nil,
             tools: [],
             skills: [],
             skill_index: %{automatic: false},
             queue: %{items: []},
             usage: %{reports: 0},
             history: [
               %{content: "prepare a brief"},
               %{content: "shorter", steering: true},
               %{content: "one line"}
             ]
           } = Norn.info(to)

    assert {:ok, [%{"parent" => ^from}]} = Norn.Journal.events(c.store, to)
    refute File.read!(Path.join(c.store, to <> ".jsonl")) =~ "secret"
    assert {:ok, output} = Norn.prompt(to, "expand")
    assert %{"model" => "second", "tools" => [], "messages" => sent} = JSON.decode!(output)
    assert Enum.map(sent, & &1["content"]) == ["prepare a brief", "shorter", "one line", "expand"]
    refute output =~ "secret"
    assert Norn.info(from).history == messages

    assert {:ok, ^to} =
             Norn.Runtime.command(to, "permissions", %{
               "mode" => "agent",
               "workspace" => Norn.Environment.info(c.env).root
             })

    assert Norn.info(to).permissions["bash"] == :deny
  end

  test "interrupted tool evidence stays available to the source only", c do
    interrupted =
      Norn.Journal.interrupted(%{
        prompt: "request",
        actions: [%{output: "private result", type: "tool_finished", name: "read_file"}]
      })

    path = Path.join(c.tmp_dir, "checkpoint")
    :ok = Norn.Checkpoint.save(path, interrupted)
    {:ok, from} = Norn.resume(path, store: c.store, model: TestModel)
    assert inspect(Norn.info(from).history) =~ "private result"
    refute inspect(Norn.info(from, history: :recent).history) =~ "private result"
    assert {:ok, to} = Norn.handoff(from, "destination", "second")
    assert {:ok, output} = Norn.prompt(to, "check progress")
    assert output =~ "Run interrupted"
    refute output =~ "private result"
    assert Norn.info(from).history == interrupted
  end

  test "invalid, empty and busy sources never create a half-configured session", c do
    {:ok, id} = Norn.session(model: TestModel, store: c.store)
    assert {:error, :empty_transcript} = Norn.handoff(id, "destination", "test")
    assert {:error, :unknown_provider} = Norn.handoff(id, "missing", "test")
    assert {:ok, _} = Norn.prompt(id, "first")
    assert {:error, :invalid_turn} = Norn.handoff(id, "destination", "test", turn: 2)
    assert {:ok, _} = Norn.submit(id, "wait")
    assert {:error, :busy} = Norn.handoff(id, "destination", "test")
    assert [^id] = Norn.Journal.list(c.store)
    :ok = Norn.cancel(id)
  end
end
