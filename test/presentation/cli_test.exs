defmodule Norn.CLITest do
  use ExUnit.Case
  import ExUnit.CaptureIO
  alias Norn.Journal
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    previous = Application.get_env(:norn, :providers, %{})
    Application.put_env(:norn, :providers, %{"test" => TestModel})
    on_exit(fn -> Application.put_env(:norn, :providers, previous) end)
    %{root: Path.join(tmp, "runtime")}
  end

  test "flags preserve repeated choices and workspace-relative attachments" do
    assert {:ok, flags, []} =
             Norn.Arguments.parse(
               ~w(--skill one --skill two --no-skills --host-command printf --host-command true --file docs/a --file b)
             )

    assert flags == %{
             "skill" => ["one", "two"],
             "skills" => false,
             "host_command" => ["printf", "true"],
             "file" => ["docs/a", "b"]
           }
  end

  test "service attachments and branches cannot silently ignore ephemeral mode" do
    for args <- [~w(tui --session example --ephemeral), ~w(session branch example --ephemeral)] do
      assert {:error, :service_requires_journal} = Norn.CLI.run(args)
    end

    assert Norn.ProviderCLI.error(:service_requires_journal) =~ "norn tui --ephemeral"
  end

  test "configured paths follow the launching client across workspaces", %{root: root} do
    previous = System.get_env("NORN_HOME")
    System.put_env("NORN_HOME", root)

    on_exit(fn ->
      if previous, do: System.put_env("NORN_HOME", previous), else: System.delete_env("NORN_HOME")
    end)

    :ok = Journal.prepare(root)

    defaults = %{
      workspace: ".",
      skill_dirs: ["./skills"],
      skill: ["writer", "draft.md"],
      mcp: "tools.json",
      project_skills: true
    }

    File.write!(Path.join(root, "config.json"), JSON.encode!(%{defaults: defaults}))
    assert {:ok, flags} = Norn.Options.config(%{"file" => ["docs/draft"]})
    assert flags["workspace"] == File.cwd!()
    assert flags["project_root"] == File.cwd!()
    assert flags["skill_dirs"] == [Path.expand("skills")]
    assert flags["skill"] == ["writer", Path.expand("draft.md")]
    assert flags["mcp"] == Path.expand("tools.json")
    assert flags["file"] == ["docs/draft"]
  end

  test "isolation has a configurable preference and never changes local grants", %{root: root} do
    previous = System.get_env("NORN_HOME")
    System.put_env("NORN_HOME", root)

    on_exit(fn ->
      if previous, do: System.put_env("NORN_HOME", previous), else: System.delete_env("NORN_HOME")
    end)

    assert {:ok, :podman} = Norn.Options.default_engine()
    :ok = Journal.prepare(root)
    file = Path.join(root, "config.json")
    File.write!(file, ~s({"defaults":{"container_engine":"docker"}}))
    assert {:ok, :docker} = Norn.Options.default_engine()
    assert {:ok, %{"container_engine" => "docker"}} = Norn.Diagnostics.report()
    assert {:ok, flags} = Norn.Options.config(%{"skills" => false, "workspace" => root})
    assert {:ok, opts, env} = Norn.Options.build(flags, nil)
    on_exit(fn -> Norn.close_environment(env) end)
    assert opts[:container_engine] == :docker
    assert %{backend: :local} = Norn.Environment.info(env)
    refute Norn.Tools.Shell in opts[:tools]

    for args <- [~w(--podman), ~w(--container-engine podman)] do
      assert {:ok, input, []} = Norn.Arguments.parse(args)
      assert {:ok, effective} = Norn.Options.config(input)
      assert {:ok, :podman} = Norn.Options.engine(effective)
    end

    assert {:ok, %{"docker" => true}, []} = Norn.Arguments.parse(["--docker"])
    assert {:error, _} = Norn.Arguments.parse(~w(--docker --podman))
    assert {:error, _} = Norn.Arguments.parse(~w(--docker --container-engine podman))

    assert {:error, :host_requires_local_session} =
             Norn.Options.build(%{"docker" => true, "host_command" => ["true"]}, nil)

    assert {:error, :invalid_container_engine} =
             Norn.session(model: TestModel, container_engine: :unknown)

    File.write!(file, ~s({"defaults":{"container_engine":"other"}}))
    assert {:error, :invalid_container_engine} = Norn.Options.config(%{})
  end

  test "pruning requires an explicit age and rejects malformed deletion flags" do
    for args <- [
          [],
          ~w(--apply),
          ~w(--days 0),
          ~w(--days -1 --apply),
          ~w(--days 1.5),
          ~w(--days 2d),
          ~w(--days 2 --apply --apply),
          ~w(--days 2 --all)
        ] do
      assert {:error, _} = Norn.CLI.run(["history", "prune" | args])
    end
  end

  test "Auto defaults on and --approve and --no-auto request review of every tool" do
    for {argv, enabled} <- [
          {[], true},
          {["--auto"], true},
          {["--approve"], false},
          {["--no-auto"], false}
        ] do
      assert {:ok, flags, []} = Norn.Arguments.parse(argv)
      assert {:ok, opts, nil} = Norn.Options.build(Map.put(flags, "skills", false), nil)
      assert opts[:auto] == enabled
    end

    assert {:error, :invalid_auto} = Norn.Options.build(%{"auto" => "true"}, nil)

    assert {:error, :conflicting_approval_modes} =
             Norn.Options.build(%{"approve" => true, "auto" => true}, nil)
  end

  test "review flags bind the selected model without contacting it" do
    assert {:ok, flags, []} =
             Norn.Arguments.parse(
               ~w(--provider test --model offline --reviewer current --review-mode enforce --review-timeout 1000)
             )

    assert {:ok, id} = Norn.Options.open(flags, nil)
    assert %{mode: "enforce", provider: "test", model: "offline"} = Norn.info(id).reviewer
    assert {:ok, opts} = Norn.settings(id)
    assert opts[:reviewer] == "current"
    assert opts[:review_timeout] == 1000
    Norn.close(id)
  end

  test "provider errors offer recovery steps" do
    assert Norn.ProviderCLI.error(:invalid_scope) =~ "--use-existing"
    assert Norn.ProviderCLI.error(:codex_model_unavailable) =~ "/model"
    assert Norn.ProviderCLI.error("http 429 openai") =~ "quota"
    assert Norn.ProviderCLI.error("missing_key DEMO_KEY") =~ "DEMO_KEY"

    assert Norn.Protocol.error({:http, "studio", 401, %{"private" => "omit"}}) ==
             "http 401 studio"
  end

  test "redirected input cannot grant a pending command", %{tmp_dir: dir} do
    query = "call:" <> JSON.encode!(["bash", %{"command" => "sh -c 'printf test > marker'"}])

    opts =
      ~w(ask --provider test --model offline --ephemeral --workspace) ++
        [dir, "--mode", "agent", "--no-skills", query]

    assert capture_io("always\n", fn -> assert :ok = Norn.CLI.run(opts) end) =~ "denied"
    refute File.exists?(Path.join(dir, "marker"))
  end

  test "piped prompts preserve newlines and report a failed run", %{root: root} do
    previous = System.get_env("NORN_HOME")
    System.put_env("NORN_HOME", root)

    on_exit(fn ->
      if previous, do: System.put_env("NORN_HOME", previous), else: System.delete_env("NORN_HOME")
    end)

    assert capture_io("first\nsecond\n", fn ->
             assert :ok = Norn.CLI.run(~w(ask --provider test --model offline))
           end) == "first\nsecond\n"

    [id] = Journal.list(Path.join(root, "history"))

    assert {:ok, %{history: [%{content: "first\nsecond"}, _]}} =
             Journal.restore(Path.join(root, "history"), id)

    assert {:error, :context_limit} =
             Norn.CLI.run(~w(ask --provider test --model offline --context-bytes 1 test))
  end

  test "doctor explains missing workspace access without sending an inference request" do
    {:ok, id} = Norn.session(provider: "codex", model: "offline", mode: "chat")
    on_exit(fn -> Norn.close(id) end)
    assert {:ok, data} = Norn.Client.command(:local, id, "doctor")
    data = put_in(data, ["programs", "codex"], false)
    message = Norn.Doctor.render(data)
    assert message =~ "no workspace"
    assert message =~ "/workspace DIR"
    assert message =~ "create off"
    assert message =~ "Make codex available"
    assert message =~ "No indexed skills"
    assert Norn.info(id).usage.reports == 0

    assert "" ==
             capture_io(fn ->
               assert {:error, _} = Norn.CLI.run(~w(doctor --login))
             end)
  end
end
