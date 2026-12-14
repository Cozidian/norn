defmodule Norn.CheckpointTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir

  test "reopen history with no inherited tools, workspace or provider settings", %{tmp_dir: tmp} do
    path = Path.join(tmp, "transcript.json")
    {:ok, env} = Norn.environment(tmp)

    {:ok, id} =
      Norn.session(
        model: {TestModel, private: "never_save"},
        system: "inspect",
        environment: env,
        tools: [Norn.Tools.Read]
      )

    TestModel.ask(id, "list_files", %{path: "."})
    original = Norn.info(id)
    assert :ok = Norn.checkpoint(id, path)
    assert {:error, :eexist} = Norn.checkpoint(id, path)
    Norn.close_environment(env)
    refute File.read!(path) =~ "never_save"
    assert {:ok, next} = Norn.resume(path, model: TestModel)
    assert Norn.info(next).history == original.history
    assert %{environment: nil, tools: []} = Norn.info(next)
    assert {:ok, "continued"} = Norn.prompt(next, "continued")
    Norn.close(next)
  end

  test "invalid history and unknown versions are rejected", %{tmp_dir: tmp} do
    path = Path.join(tmp, "bad.json")

    for data <- [
          "{",
          ~s({"version":2,"messages":[]}),
          ~s({"version":1,"messages":[{"role":"bad"}]})
        ] do
      File.write!(path, data)
      assert {:error, :invalid_checkpoint} = Norn.resume(path, model: TestModel)
    end
  end
end
