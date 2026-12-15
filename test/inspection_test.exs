defmodule Norn.InspectionTest do
  use ExUnit.Case, async: true
  alias Norn.Tools.{Inspection, Program}
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    [root, bin, share, games] = Enum.map(~w(workspace bin share games), &Path.join(tmp, &1))
    for dir <- [root, bin, share, games], do: File.mkdir!(dir)
    file = Path.join(bin, "viewer")
    File.write!(file, "#!/bin/sh\ntouch launched\n")
    File.chmod!(file, 0o755)
    link = Path.join(share, "viewer")
    File.ln_s!(file, link)
    File.write!(Path.join(games, "one"), "personal draft")
    {:ok, env} = Norn.environment(root)
    unset = "NORN_TEST_UNSET_#{System.unique_integer([:positive])}"

    scope = %{
      "variables" => [unset],
      "roots" => [games, share],
      "list_roots" => [games],
      "program_roots" => [bin, share]
    }

    opts = [model: TestModel, mode: "agent", environment: env, inspection: scope]
    on_exit(fn -> if Process.alive?(env), do: Norn.close_environment(env) end)

    %{
      id: open(opts),
      opts: opts,
      root: root,
      games: games,
      bin: bin,
      share: share,
      program: file,
      link: link,
      unset: unset
    }
  end

  defp open(opts) do
    {:ok, id} = Norn.session(opts)
    {:ok, _} = Norn.attach(id)
    id
  end

  defp run(id, cmd) do
    assert {:ok, run} = Norn.invoke(id, "bash", %{"command" => cmd})
    assert_receive {:norn, ^id, ^run, {:finished, result}}, 2000
    refute_received {:norn, ^id, ^run, {:approval, _, _, _}}
    result
  end

  defp review(id, cmd) do
    assert {:ok, run} = Norn.invoke(id, "bash", %{"command" => cmd})
    assert_receive {:norn, ^id, ^run, {:approval, key, "bash", %{"command" => ^cmd}}}, 1500
    assert :ok = Norn.decide(id, key, :deny)
    assert_receive {:norn, ^id, ^run, {:finished, {:error, :denied}}}, 1500
  end

  test "the desktop defaults grant listings separately from script reads" do
    {:ok, defaults} = Inspection.configure(nil)
    assert "OMARCHY_GAME_VIBES_STUDIO" in defaults["variables"]
    assert Path.expand("~/Games/vibes") in defaults["list_roots"]
    refute Path.expand("~/Games/vibes") in defaults["program_roots"]
    assert [Path.expand("~/Games/vibes")] == defaults["directory_roots"]
    assert "/usr/share" in defaults["program_roots"]
    assert "/usr/bin" in defaults["program_roots"]
    base = %{"variables" => [], "roots" => ["/usr/share"]}
    assert {:ok, %{"list_roots" => [], "program_roots" => []}} = Inspection.configure(base)

    assert {:ok, %{"directory_roots" => []}} = Inspection.configure(base)

    for field <- ~w(list_roots program_roots directory_roots unknown),
        invalid <- [["/"], ["relative"], nil] do
      assert {:error, :invalid_inspection} = Inspection.configure(Map.put(base, field, invalid))
    end
  end

  test "read public scripts through installation links without executing them", c do
    assert {:ok, text} = run(c.id, "cat '#{c.link}'")
    assert text =~ "touch launched"
    assert {:ok, "#!/bin/sh\n\nexit status 0"} = run(c.id, "cat '#{c.program}' | head -1")
    assert {:ok, text} = run(c.id, "sed -n '2,2p' '#{c.link}'")
    assert text =~ "touch launched"
    refute File.exists?(Path.join(c.root, "launched"))
    assert {:ok, listing} = run(c.id, "ls -la '#{c.games}'")
    assert listing =~ "one"
    refute listing =~ "personal draft"
    review(c.id, "ls '#{c.share}'")
    review(c.id, "cat '#{c.games}/one'")
    review(c.id, "cat '#{c.link}' > copy")
    review(c.id, "cp '#{c.link}' copy")
    review(c.id, "touch before; cat '#{c.link}'; rm draft")
    refute File.exists?(Path.join(c.root, "before"))
  end

  test "missing probes report their status and short circuit without a tool failure", c do
    assert {:ok, text} = run(c.id, "ls -ld missing '#{c.games}/two' '#{c.games}/one'")
    assert text =~ "missing · not found"
    assert text =~ "two · not found"
    assert text =~ "regular"
    assert String.ends_with?(text, "exit status 2")
    assert {:ok, text} = run(c.id, "ls -la '#{c.games}/missing'")
    assert text =~ "not found"
    assert {:ok, text} = run(c.id, "printenv #{c.unset}")
    assert String.ends_with?(text, "unset\n\nexit status 1")
    assert {:ok, text} = run(c.id, "printenv #{c.unset} && touch wrong || touch fallback")
    assert String.ends_with?(text, "exit status 0")
    refute File.exists?(Path.join(c.root, "wrong"))
    assert File.exists?(Path.join(c.root, "fallback"))
    assert {:ok, text} = run(c.id, "test -d '#{c.games}' && test -f missing || echo absent")
    assert text =~ "absent"
    assert {:ok, text} = run(c.id, "command -v norn-no-such-test-tool")
    assert String.ends_with?(text, "exit status 1")
    assert {:error, :enoent} = run(c.id, "cat missing")
  end

  test "a public variable is data and its value cannot extend path grants", c do
    key = c.unset
    on_exit(fn -> System.delete_env(key) end)
    System.put_env(key, c.share)
    assert {:ok, text} = run(c.id, "printenv #{key}")
    assert text == c.share <> "\n\nexit status 0"
    assert {:ok, text} = run(c.id, "cat \"$#{key}/viewer\"")
    assert text =~ "touch launched"
    assert {:ok, text} = run(c.id, "head -1 $#{key}/viewer")
    assert text =~ "#!/bin/sh"
    System.put_env(key, c.root)
    review(c.id, "cat draft > \"$#{key}/copy\"")
    System.put_env(key, c.games)
    review(c.id, "cat \"$#{key}/one\"")
    System.put_env(key, "example; touch escaped")
    assert {:ok, text} = run(c.id, "echo $#{key}")
    assert text =~ "example; touch escaped"
    refute File.exists?(Path.join(c.root, "escaped"))
    System.put_env(key, "hidden\nline")
    review(c.id, "printenv #{key}")
  end

  test "private names, path escapes and explicit policy still require review", c do
    for cmd <- [
          "printenv",
          "printenv #{c.unset} PRIVATE",
          "echo $PRIVATE",
          "ls -la .ssh",
          "ls -la '#{c.games}-other'",
          "test -f '#{c.games}/../private'",
          "cat /etc/passwd",
          "cat '#{c.bin}/../bin/viewer'",
          "cat '#{c.link}'; sudo true"
        ] do
      review(c.id, cmd)
    end

    review(open(c.opts ++ [policy: %{"read_file" => :deny}]), "cat '#{c.link}'")
    review(open(c.opts ++ [policy: %{"list_files" => :ask}]), "ls '#{c.games}'")
    assert :ok = Norn.approvals(c.id, :ask)
    review(c.id, "cat '#{c.link}'")
    review(c.id, "printenv #{c.unset}")
  end

  test "only single links between authorized public programs qualify", c do
    File.ln_s!(c.link, Path.join(c.bin, "chain"))
    File.ln_s!(c.bin, Path.join(c.share, "parent"))
    outside = Path.join(c.games, "one")
    File.chmod!(outside, 0o755)
    File.ln_s!(outside, Path.join(c.share, "outside"))
    File.ln_s!(outside, Path.join(c.games, "alias"))
    assert {:ok, listing} = run(c.id, "ls -l '#{c.games}/missing' '#{c.games}/alias'")
    assert listing =~ "symlink"
    assert listing =~ "not found"
    assert listing =~ "exit status 2"
    refute listing =~ "personal draft"
    assert {:error, error} = run(c.id, "ls -ld '#{c.share}/parent/viewer'")
    assert error =~ "symlink"

    for path <- ["#{c.bin}/chain", "#{c.share}/parent/viewer", "#{c.share}/outside", outside] do
      review(c.id, "cat '#{path}'")
    end

    for {name, mode} <- [
          {"private", 0o700},
          {"mutable", 0o775},
          {"data", 0o644},
          {".env", 0o755},
          {"secret.pem", 0o755}
        ] do
      path = Path.join(c.bin, name)
      File.write!(path, "protected")
      File.chmod!(path, mode)
      review(c.id, "cat '#{path}'")
    end

    assert {:program, target} = Program.plan(c.link, [c.share, c.bin])
    File.chmod!(c.program, 0o700)
    assert {:error, :unavailable_program} = Program.read(target)
    File.rm!(c.program)
    File.ln_s!(outside, c.program)
    assert {:error, :unavailable_program} = Program.read(target)
  end
end
