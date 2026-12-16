defmodule Norn.SkillsTest do
  use ExUnit.Case, async: true
  alias Norn.Skills
  @moduletag :tmp_dir

  defmodule Probe do
    def chat(messages, tools, opts) do
      send(opts[:test], {:seen, messages, Enum.map(tools, & &1.name)})
      {:ok, "done"}
    end
  end

  defp install(dir, name, body, description \\ "Analyze specific engineering diagrams") do
    root = Path.join(dir, name)
    File.mkdir_p!(root)

    File.write!(
      Path.join(root, "SKILL.md"),
      "---\nname: #{name}\ndescription: >\n  #{description}\n---\n#{body}"
    )

    root
  end

  setup %{tmp_dir: tmp} do
    [norn, agents, codex, claude] = dirs = Skills.defaults(tmp)

    root =
      install(
        agents,
        "desktop",
        """
        Desktop instructions
        - [bar layout](shell.md) and widgets
        - [window gaps](references/hyprland.md)
        - [unavailable](escape.md)
        See [shell](shell.md) for additional details.
        """,
        "Configure Hyprland, window gaps, bar layout and widgets."
      )

    File.mkdir_p!(Path.join(root, "references"))
    File.write!(Path.join(root, "shell.md"), "bar instructions")
    File.write!(Path.join(root, "references/hyprland.md"), "window instructions")
    File.write!(Path.join(root, "unlisted.md"), "private")
    File.ln_s!("unlisted.md", Path.join(root, "escape.md"))
    File.mkdir_p!(codex)
    File.ln_s!(root, Path.join(codex, "desktop"))
    install(claude, "desktop", "shadowed version")
    install(norn, "other", "unrelated body")
    %{dirs: dirs, root: root, flags: %{"skill_dirs" => dirs}}
  end

  test "a skill can hand off by name and supply a declared template without arbitrary file access",
       c do
    [dir | _] = c.dirs
    install(dir, "router", "For games, use `make-game` and for secret actions `manual`.")

    package =
      install(
        dir,
        "make-game",
        "Start with `template.html`. Avoid `../outside.txt` and `escape.html`. See `router`.",
        "Board game creation"
      )

    File.write!(Path.join(package, "template.html"), "<!doctype html>")
    File.write!(Path.join(package, "hidden.html"), "hidden")
    File.ln_s!("hidden.html", Path.join(package, "escape.html"))
    install(dir, "unrelated", "unrelated")
    manual = install(dir, "manual", "manual body")

    File.write!(
      Path.join(manual, "SKILL.md"),
      "---\nname: manual\ndescription: restricted\ndisable-model-invocation: true\n---\nmanual body"
    )

    {:ok, auto} = Skills.configure(c.flags)
    assert [%{name: "make-game"}] = Skills.select(auto, "build a backgammon game")
    {:ok, skills} = Skills.configure(Map.put(c.flags, "skill", ["router"]))
    {:ok, env} = Norn.environment(c.root)
    on_exit(fn -> Norn.close_environment(env) end)

    {:ok, id} =
      Norn.session(model: TestModel, skills: skills, environment: env, tools: [Norn.Tools.Write])

    read = fn name, path ->
      TestModel.ask(id, "read_skill_resource", %{skill: name, path: path})
    end

    assert {:ok, guide} = read.("make-game", "SKILL.md")
    assert guide =~ "Start with"
    assert {:ok, "<!doctype html>"} = read.("make-game", "template.html")

    for path <- ["escape.html", "hidden.html", "../outside.txt"] do
      assert {:ok, "Error: :unavailable_skill_resource"} = read.("make-game", path)
    end

    for name <- ["unrelated", "manual"] do
      assert {:ok, "Error: :unknown_skill"} = read.(name, "SKILL.md")
    end

    args = %{skill: "make-game", path: "template.html", destination: "index.html"}
    assert {:ok, "Created index.html"} = TestModel.ask(id, "copy_skill_asset", args)
    assert {:ok, "Error: :eexist"} = TestModel.ask(id, "copy_skill_asset", args)
    assert File.read!(Path.join(c.root, "index.html")) == "<!doctype html>"

    {:ok, denied} =
      Norn.session(
        model: TestModel,
        skills: skills,
        environment: env,
        tools: [Norn.Tools.Write],
        policy: %{"create_file" => :deny}
      )

    assert {:ok, "Error: :denied"} = TestModel.ask(denied, "copy_skill_asset", args)
  end

  test "deduplicates roots and indexes descriptions without injecting unrelated bodies", c do
    {:ok, skills} = Skills.configure(c.flags)
    assert [%{name: "desktop", path: path}, %{name: "other"}] = Skills.list(skills)
    assert path == Path.join(c.root, "SKILL.md")
    assert {:ok, []} = Skills.activate(skills, "Explain OTP")

    assert {:ok, [%{name: "desktop", guide: "shell.md"}]} =
             Skills.activate(skills, "move my desktop bar")

    assert {:ok, [%{guide: "references/hyprland.md"}]} =
             Skills.activate(skills, "adjust Hyprland window gaps")

    # A user-level directory symlink is valid even when it is the only source.
    assert %{"desktop" => %{path: ^path}} = Skills.discover([Enum.at(c.dirs, 2)])
  end

  test "Agent can use a linked template automatically but reviews protected destinations", c do
    [dir | _] = c.dirs
    install(dir, "router", "To start a game, use the `game-maker` skill.")
    skill = install(dir, "game-maker", "Use `template.html` to start.")
    File.write!(Path.join(skill, "template.html"), "<main>Ready</main>")
    {:ok, skills} = Skills.configure(Map.put(c.flags, "skill", ["router"]))
    {:ok, env} = Norn.environment(c.root)
    on_exit(fn -> Norn.close_environment(env) end)
    opts = [model: TestModel, skills: skills, environment: env, mode: "agent", timeout: 3000]
    {:ok, id} = Norn.session(opts)
    Norn.attach(id)

    args = %{skill: "game-maker", path: "template.html", destination: "index.html"}
    assert {:ok, "Created index.html"} = TestModel.ask(id, "copy_skill_asset", args)

    assert {:ok, "Updated index.html"} =
             TestModel.ask(id, "replace_text", %{path: "index.html", old: "Ready", new: "Play"})

    assert File.read!(Path.join(c.root, "index.html")) == "<main>Play</main>"
    large = String.duplicate("sample", 6500)
    edits = [%{old: "<main>Play</main>", new: large}]

    assert {:ok, "Updated index.html"} =
             TestModel.ask(id, "apply_patch", %{path: "index.html", edits: edits})

    assert {:ok, [patch, _, %{created: true}]} = Norn.edits(id)
    assert :ok = Norn.undo(id, patch.id)
    assert File.read!(Path.join(c.root, "index.html")) == "<main>Play</main>"
    template = Path.join(skill, "template.html")
    linked = Path.join(c.tmp_dir, "alias")
    File.ln_s!(skill, linked)

    assert {:ok, "<main>Ready</main>\nexit status 0"} =
             TestModel.ask(id, "bash", %{command: "cat '#{linked}/template.html'"})

    assert {:ok, manual} = TestModel.ask(id, "bash", %{command: "cat '#{linked}/SKILL.md'"})
    assert manual =~ "game-maker"

    assert {:ok, "<main>Ready</main>\nexit status 0"} =
             TestModel.ask(id, "bash", %{command: "cat '#{template}'"})

    assert {:ok, _} = TestModel.ask(id, "bash", %{command: "cp '#{template}' draft.html"})
    assert File.read!(Path.join(c.root, "draft.html")) == "<main>Ready</main>"
    refute_received {:norn, ^id, _, {:approval, _, _, _}}

    task =
      Task.async(fn ->
        TestModel.ask(id, "copy_skill_asset", %{args | destination: ".config/index.html"})
      end)

    assert_receive {:norn, ^id, _, {:approval, key, "copy_skill_asset", _}}, 1000
    assert :ok = Norn.decide(id, key, :deny)
    assert {:ok, "Error: :denied"} = Task.await(task)
    refute File.exists?(Path.join(c.root, ".config/index.html"))

    for name <- ["read_skill_resource", "create_file"] do
      {:ok, denied} = Norn.session(Keyword.put(opts, :policy, %{name => :deny}))
      assert {:ok, "Error: :denied"} = TestModel.ask(denied, "copy_skill_asset", args)
    end
  end

  test "one-turn instructions work without a workspace, with an audit event and no saved skill body",
       c do
    {:ok, skills} = Skills.configure(c.flags)
    store = Path.join(c.tmp_dir, "journal")

    {:ok, id} =
      Norn.session(model: {Probe, test: self()}, skills: skills, store: store, system: "Base")

    on_exit(fn -> Norn.close(id) end)
    Norn.attach(id)
    assert {:ok, "done"} = Norn.prompt(id, "Move the desktop bar")
    assert_received {:norn, ^id, _, {:skills_selected, [%{name: "desktop", guide: "shell.md"}]}}
    assert_received {:seen, [%{role: :system, content: system}, _], ["read_skill_resource"]}
    for part <- ["Base", "Desktop instructions", "bar instructions"], do: assert(system =~ part)
    refute system =~ "window instructions"
    refute system =~ "unrelated body"
    assert {:ok, "done"} = Norn.prompt(id, "Explain OTP")
    assert_received {:seen, [%{content: "Base"}, _, _, _], []}
    assert {:ok, events} = Norn.Journal.events(store, id)
    assert Enum.any?(events, &(&1["type"] == "skills_selected"))
    refute JSON.encode!(events) =~ "bar instructions"
  end

  test "pinned names and paths can read listed guides but cannot traverse or use child symlinks",
       c do
    file = Path.join([Enum.at(c.dirs, 2), "desktop", "SKILL.md"])
    flags = %{"skill" => ["other", file]}
    {:ok, skills} = Skills.configure(Map.merge(c.flags, flags))
    assert skills.pinned == ["other", "desktop"]
    {:ok, id} = Norn.session(model: TestModel, skills: skills)
    on_exit(fn -> Norn.close(id) end)
    ask = fn path -> TestModel.ask(id, "read_skill_resource", %{skill: "desktop", path: path}) end
    assert {:ok, "window instructions"} = ask.("references/hyprland.md")

    for path <- ["unlisted.md", "escape.md", "../other/SKILL.md", "/etc/passwd"] do
      assert {:ok, "Error: :unavailable_skill_resource"} = ask.(path)
    end

    assert {:error, {:unknown_skill, "missing"}} =
             Skills.configure(Map.put(c.flags, "skill", "missing"))
  end

  test "explicit turn skills and file data are transient and respect approval", c do
    {:ok, skills} = Skills.configure(c.flags)
    {:ok, env} = Norn.environment(c.root)
    on_exit(fn -> Norn.close_environment(env) end)
    store = Path.join(c.tmp_dir, "log")

    {:ok, id} =
      Norn.session(
        model: {Probe, test: self()},
        skills: skills,
        store: store,
        tools: [Norn.Tools.Read],
        environment: env,
        policy: %{"read_file" => :ask}
      )

    Norn.attach(id)
    assert {:error, :unknown_skill} = Norn.submit(id, "try", skills: ["../SKILL.md"])
    assert {:ok, ref} = Norn.submit(id, "review", skills: ["other"], files: ["shell.md"])

    assert_receive {:norn, ^id, ^ref, {:approval, key, "read_file", %{"path" => "shell.md"}}},
                   1000

    refute_received {:seen, _, _}
    assert :ok = Norn.decide(id, key, :allow)

    assert_receive {:seen, [%{role: :system, content: system}, %{role: :user, content: prompt}],
                    ["list_files", "read_file"]},
                   1000

    assert system =~ "unrelated body"
    assert prompt =~ "bar instructions"
    assert_receive {:norn, ^id, ^ref, {:finished, {:ok, "done"}}}, 1000
    assert {:ok, "done"} = Norn.prompt(id, "hello")

    assert_received {:seen, [%{role: :user, content: first}, _, %{content: "hello"}],
                     ["list_files", "read_file"]}

    assert first =~ "shell.md"
    refute first =~ "bar instructions"
    {:ok, events} = Norn.Journal.events(store, id)
    refute JSON.encode!(events) =~ "bar instructions"
    assert {:ok, ref} = Norn.submit(id, "again", files: ["shell.md"])
    assert_receive {:norn, ^id, ^ref, {:approval, key, _, _}}, 1000
    Norn.decide(id, key, :deny)

    assert_receive {:norn, ^id, ^ref, {:finished, {:error, {:attachment, "shell.md", :denied}}}},
                   1000

    refute_received {:seen, _, _}
  end

  test "attachments fail before inference for missing grants, escapes or non-text", c do
    {:ok, plain} = Norn.session(model: TestModel)
    assert {:error, :workspace_required} = Norn.submit(plain, "try", files: ["shell.md"])
    Norn.close(plain)
    File.write!(Path.join(c.root, "blob"), <<0, 1>>)
    {:ok, env} = Norn.environment(c.root)
    on_exit(fn -> Norn.close_environment(env) end)

    {:ok, id} =
      Norn.session(model: {Probe, test: self()}, tools: [Norn.Tools.Read], environment: env)

    Norn.attach(id)

    for {path, reason} <- [
          {"../secret", :invalid_path},
          {"escape.md", :symlink},
          {"blob", :not_text}
        ] do
      assert {:ok, ref} = Norn.submit(id, "try", files: [path])

      assert_receive {:norn, ^id, ^ref, {:finished, {:error, {:attachment, ^path, ^reason}}}},
                     1000

      refute_received {:seen, _, _}
    end
  end

  test "project skills require trust, precedence is explicit and automatic discovery can be disabled",
       c do
    project = Path.join(c.tmp_dir, "repo")
    dir = Path.join(project, ".agents/skills")
    install(dir, "desktop", "project copy")
    File.ln_s!(c.root, Path.join(dir, "alias"))
    flags = Map.put(c.flags, "workspace", project)
    {:ok, skills} = Skills.configure(flags)
    assert skills.entries["desktop"].scope == :user
    {:ok, skills} = Skills.configure(Map.put(flags, "project_skills", true))
    assert skills.entries["desktop"].scope == :project
    {:ok, disabled} = Skills.configure(Map.put(flags, "skills", false))
    assert Skills.list(disabled) == []

    {:ok, explicit} =
      Skills.configure(Map.merge(flags, %{"skills" => false, "skill" => "desktop"}))

    assert [%{name: "desktop"}] = Skills.select(explicit, "unrelated")
  end

  test "manual frontmatter, invalid manifests and missing guides are handled locally", c do
    dir = hd(c.dirs)
    root = install(dir, "manual", "manual only")

    File.write!(
      Path.join(root, "SKILL.md"),
      "---\nname: 'manual'\ndescription: |\n  Special instructions\n  for reports\ndisable-model-invocation: true\n---\n[missing](missing.md)"
    )

    install(dir, "invalid", "ignored", "")
    {:ok, skills} = Skills.configure(c.flags)
    assert skills.entries["manual"].description == "Special instructions for reports"
    refute Map.has_key?(skills.entries, "invalid")
    assert Skills.select(skills, "use manual") == []
    {:ok, pinned} = Skills.configure(Map.put(c.flags, "skill", "manual"))
    assert {:ok, [%{guide: nil}]} = Skills.activate(pinned, "missing")
  end
end
