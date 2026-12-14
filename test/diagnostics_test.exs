defmodule Norn.DiagnosticsTest do
  use ExUnit.Case
  alias Norn.{Client, Diagnostics}
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "private-root")
    old = System.get_env("NORN_HOME")
    System.put_env("NORN_HOME", root)

    on_exit(fn ->
      if old, do: System.put_env("NORN_HOME", old), else: System.delete_env("NORN_HOME")
    end)

    %{root: root}
  end

  test "default checks do not initialize storage or execute a provider", c do
    bin = Path.join(c.tmp_dir, "bin")
    File.mkdir!(bin)
    helper = Path.join(bin, "codex")
    touched = Path.join(bin, "contacted")
    File.write!(helper, "#!/bin/sh\ntouch '#{touched}'\nexit 1\n")
    File.chmod!(helper, 0o700)
    old = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> old)
    on_exit(fn -> System.put_env("PATH", old) end)
    assert {:ok, report} = Client.command(:local, nil, "doctor")
    assert report["programs"]["codex"] == true
    assert report["config"] == "defaults"

    assert report["storage"] == %{
             "runtime" => "absent",
             "history" => "absent",
             "sessions" => "absent"
           }

    refute File.exists?(c.root)
    refute File.exists?(touched)
    refute JSON.encode!(report) =~ bin
  end

  test "config and directory issues remain visible without copying values or changing modes", c do
    File.mkdir!(c.root)
    File.chmod!(c.root, 0o755)
    file = Path.join(c.root, "config.json")

    for {contents, status} <- [
          {"{", "invalid"},
          {~s({"profile":"do-not-output"}), "unknown_profile"},
          {~s({"defaults":{"system":"do-not-output","mcp":"unused"}}), "loaded"}
        ] do
      File.write!(file, contents)
      assert {:ok, data} = Diagnostics.report()
      assert data["config"] == status
      assert data["storage"]["runtime"] == "shared"
      refute JSON.encode!(data) =~ "do-not-output"
    end

    target = Path.join(c.root, "original")
    File.rename!(file, target)
    File.ln_s!(target, file)
    assert {:ok, %{"config" => "unchecked"}} = Diagnostics.report()
  end

  test "effective access is explicit without exposing workspace, prompt or model options", c do
    {:ok, env} = Norn.environment(c.tmp_dir)
    on_exit(fn -> Norn.close_environment(env) end)

    {:ok, id} =
      Norn.session(
        model: {TestModel, secret: "do-not-output"},
        environment: env,
        mode: "agent",
        policy: %{"bash" => :deny},
        name: "do-not-output"
      )

    assert {:ok, "do-not-output"} = Norn.prompt(id, "do-not-output")
    assert {:ok, report} = Client.command(:local, id, "doctor")

    assert %{
             "workspace" => "local",
             "mode" => "agent",
             "grants" => %{
               "read_file" => "allow",
               "create_file" => "ask",
               "bash" => "deny",
               "start_job" => "deny"
             }
           } = report["session"]

    refute JSON.encode!(report) =~ "do-not-output"
    refute JSON.encode!(report) =~ c.tmp_dir
    refute JSON.encode!(report) =~ id
    assert Norn.info(id).usage.reports == 1
    assert :ok = Norn.close(id)
    assert {:error, :not_found} = Diagnostics.report(id)
  end
end
