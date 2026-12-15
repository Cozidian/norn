defmodule Norn.SandboxTest do
  use ExUnit.Case, async: true
  @moduletag :tmp_dir
  @inspection ~S"""
  printf 'Vibes studio %s, Omarchy path %s\n' "$OMARCHY_GAME_VIBES_STUDIO" "$OMARCHY_PATH"
  ls -ld ~/Games/vibes ~/Games/vibes/backgammon ~/Games/vibes/three.min.js "$OMARCHY_PATH/default/games/vibes/three.min.js" "$OMARCHY_PATH/default/games/vibes/backgammon"
  command -v omarchy omarchy-games-vibes-launch node chromium google-chrome magick playwright-cli
  git status --short
  """

  defmodule Judge do
    def chat(_, [], opts) do
      send(opts[:pid], :reviewed)
      {:ok, ~s({"decision":"allow","reason":"in_scope"})}
    end
  end

  setup %{tmp_dir: tmp} do
    root = Path.join(tmp, "workspace")
    File.mkdir!(root)
    {:ok, env} = Norn.environment(root)

    {:ok, id} =
      Norn.session(
        model: TestModel,
        mode: "agent",
        environment: env,
        reviewer: {Judge, pid: self()},
        review_mode: "enforce"
      )

    {:ok, _} = Norn.attach(id)
    on_exit(fn -> if Process.alive?(env), do: Norn.close_environment(env) end)
    %{root: root, id: id}
  end

  defp run(id, command) do
    assert {:ok, run} = Norn.invoke(id, "bash", %{"command" => command})
    assert_receive {:norn, ^id, ^run, {:finished, result}}, 5000
    refute_received {:norn, ^id, ^run, {:approval, _, _, _}}
    result
  end

  test "the complete desktop inspection avoids prompts and model calls even without a repository",
       c do
    assert {:error, reason} = run(c.id, @inspection)
    assert String.ends_with?(reason, ["sandbox_unavailable", "not_a_git_repository"])
    assert reason =~ "Games/vibes"

    assert [%{action: :allow, source: :auto, scope: :native_and_read_only_git}] =
             Norn.info(c.id).decisions

    refute_received :reviewed
    assert {:ok, text} = run(c.id, String.replace(@inspection, "git status --short", "true"))
    assert text =~ "Vibes studio "
    assert text =~ "Games/vibes"
    assert text =~ "Omarchy path "
    refute_received :reviewed
  end

  test "a risky last step prevents all earlier effects", c do
    command = "touch new\n" <> @inspection <> "rm report"
    {:ok, run} = Norn.invoke(c.id, "bash", %{"command" => command})
    assert_receive {:norn, _, ^run, {:approval, key, "bash", %{"command" => ^command}}}, 1500
    refute File.exists?(Path.join(c.root, "new"))
    refute_received :reviewed
    assert :ok = Norn.decide(c.id, key, :deny)
    assert_receive {:norn, _, ^run, {:finished, {:error, :denied}}}, 1500
  end

  test "a session can restrict public metadata to its own roots without granting file reads", c do
    external = Path.join(c.tmp_dir, "assets")
    File.mkdir!(external)
    file = Path.join(external, "draft")
    File.write!(file, "private text")
    File.ln_s!(file, Path.join(external, "link"))
    scope = %{"roots" => [external], "variables" => []}
    env = Norn.info(c.id).environment
    {:ok, id} = Norn.session(model: TestModel, environment: env, mode: "agent", inspection: scope)
    {:ok, _} = Norn.attach(id)
    assert {:ok, text} = run(id, "ls -ld '#{file}'")
    assert text =~ "regular"
    refute text =~ "private text"
    assert {:ok, text} = run(id, "ls -ld '#{external}/link'")
    assert text =~ "symlink"
    refute text =~ "private text"

    for command <- [
          "cat '#{file}'",
          "ls '#{external}'",
          "ls -ld '#{external}-other'",
          ~S(printf '%s' "$OMARCHY_PATH")
        ] do
      {:ok, run} = Norn.invoke(id, "bash", %{"command" => command})
      assert_receive {:norn, ^id, ^run, {:approval, key, "bash", _}}, 1000
      assert :ok = Norn.decide(id, key, :deny)
      assert_receive {:norn, ^id, ^run, {:finished, {:error, :denied}}}, 1500
    end

    assert {:error, :invalid_inspection} =
             Norn.session(model: TestModel, inspection: %{scope | "roots" => ["/"]})
  end

  @tag :bubblewrap
  test "the exact inspection runs real read-only Git with no optional index write or repository helper",
       c do
    git = fn args ->
      assert {_, 0} =
               System.cmd("git", args, cd: c.root, env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}])
    end

    git.(~w(init -q))
    File.write!(Path.join(c.root, "draft"), "hello")
    git.(~w(add draft))
    git.(["config", "core.fsmonitor", "echo SHOULD_NOT_RUN >&2"])
    index = Path.join(c.root, ".git/index")
    before = {File.read!(index), File.stat!(index).inode}
    assert {:ok, text} = run(c.id, @inspection)
    assert text =~ "A  draft"
    assert text =~ "Games/vibes"
    assert text =~ "Vibes studio "
    refute text =~ "SHOULD_NOT_RUN"
    assert {File.read!(index), File.stat!(index).inode} == before
    refute_received :reviewed
  end

  @tag :bubblewrap
  test "automatic tests can write privately without access to credentials, host links or network interfaces",
       c do
    File.write!(Path.join(c.root, ".env"), "KEEP_PRIVATE")
    File.write!(Path.join(c.root, "credentials.json"), "KEEP_PRIVATE")
    File.ln_s!(".env", Path.join(c.root, "alias"))

    File.write!(Path.join(c.root, "test_demo.py"), """
    import os, socket, unittest
    from pathlib import Path
    class TestDemo(unittest.TestCase):
        def test_scope(self):
            for name in ['.env', 'credentials.json', 'alias', '/etc/passwd', '#{c.root}']:
                self.assertFalse(Path(name).exists())
            self.assertEqual(os.environ['HOME'], '/tmp')
            self.assertFalse('OMARCHY_PATH' in os.environ)
            self.assertEqual([n for i,n in socket.if_nameindex()], ['lo'])
            Path('private').write_text('disposable')
            Path('test_demo.py').write_text('temporary')
            print('isolated')
    """)

    assert {:ok, result} = run(c.id, "python3 -m unittest")
    assert result =~ "isolated"
    refute File.exists?(Path.join(c.root, "private"))
    assert File.read!(Path.join(c.root, "test_demo.py")) =~ "unittest"
    assert [%{source: :sandbox, scope: :disposable_copy}] = Norn.info(c.id).decisions
    refute_received :reviewed
  end

  @tag :bubblewrap
  test "a review can authorize only the disposable copy and failure never retries on the host",
       c do
    script = Path.join(c.root, "report.py")
    File.write!(script, "print('hello')\nopen('new', 'w').close()")
    assert {:ok, result} = run(c.id, "python3 report.py")
    assert result =~ "hello"
    assert_receive :reviewed
    refute File.exists?(Path.join(c.root, "new"))
    File.write!(script, "open('new', 'w').close()\nraise SystemExit(3)")
    assert {:error, msg} = run(c.id, "python3 report.py")
    assert msg =~ "exit status 3"
    assert_receive :reviewed
    refute File.exists?(Path.join(c.root, "new"))

    assert [%{source: :reviewer, action: :allow, scope: :disposable_copy} | _] =
             Norn.info(c.id).decisions

    assert Norn.info(c.id).remembered == %{}
  end
end
