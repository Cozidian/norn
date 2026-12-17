defmodule Norn.TUITest do
  use ExUnit.Case
  alias Norn.TUI.{Input, Menu, State, View}
  @moduletag :tmp_dir

  defmodule Fake do
    def models(_), do: {:ok, ["alpha", "beta"]}

    def chat([%{content: "host"}], _, _) do
      args = %{"program" => System.find_executable("printf"), "arguments" => ["\e[2J"]}
      {:tools, [%{name: "run_host_command", arguments: args}]}
    end

    def chat(_, _, opts), do: {:ok, opts[:model]}
  end

  setup %{tmp_dir: dir} do
    previous = Application.get_env(:norn, :providers, %{})
    Application.put_env(:norn, :providers, Map.put(previous, "test-tui", Fake))

    on_exit(fn ->
      Application.put_env(:norn, :providers, previous)
      for id <- Norn.sessions(), do: Norn.close(id)
    end)

    skill = Path.join(dir, "tabletop")
    File.mkdir!(skill)

    File.write!(Path.join(skill, "SKILL.md"), """
    ---
    name: tabletop
    description: A board game designer
    ---
    Design board games.
    """)

    {:ok, config, nil} =
      Norn.Options.build(%{"provider" => "test-tui", "skill_dirs" => [dir]}, nil)

    %{config: config}
  end

  defp keys(s, bytes) do
    {keys, ""} = Input.decode(bytes)
    Enum.reduce(keys, s, &State.key(&2, &1))
  end

  defp loaded(%{job: %Task{ref: ref}} = s) do
    assert_receive {^ref, _} = event, 1000
    State.event(s, event)
  end

  defp render(s, size \\ {80, 24}) do
    {lines, _} = View.frame(s, size, 0, false)
    Enum.join(lines, "\n")
  end

  test "the optional tree follows this terminal and stops without interrupting the session" do
    {:ok, id} = Norn.session(model: TestModel)
    {:ok, state} = State.connect(id, :local)
    state = keys(state, "/tree\r")
    pid = state.viewer
    assert_receive {:open_viewer, ^pid}
    assert state.notice =~ "Live control"
    assert Process.alive?(pid)
    assert {:ok, url} = Norn.Yggdrasil.link(pid)
    refute render(state) =~ url
    link = keys(state, "/tree link\r")
    assert render(link) =~ url
    assert String.replace(render(link, {48, 24}), ~r/\s+/, "") =~ url
    assert link.log == state.log
    state = State.key(link, :escape)
    refute render(state) =~ url
    control = keys(state, "/tree control\r")
    second = control.viewer
    assert_receive {:open_viewer, ^second}
    assert control.notice =~ "Live control"
    refute Process.alive?(pid)
    assert Process.alive?(second)
    stopped = keys(control, "/tree stop\r")
    refute stopped.viewer
    refute Process.alive?(second)
    assert keys(stopped, "/tree link\r").notice =~ "Use /tree"
    assert {:ok, "still here"} = Norn.prompt(id, "still here")
    state = keys(stopped, "/tree\r")
    assert :quit = State.key(state, :quit)
    refute Process.alive?(state.viewer)
  end

  test "long command results fold in the transcript and expand without losing the tail" do
    s = %State{config: [], id: "session", run: "turn"}
    text = String.duplicate("a", 2400) <> "\nlast line\e[2J\n\nexit status 0"
    finished = {:norn, s.id, s.run, {:tool_finished, "bash", {:ok, text}}}
    s = State.event(s, finished)
    assert render(s) =~ "Output · 2 lines · exit status 0 · Ctrl+O expand"
    refute render(s) =~ "last line"
    expanded = keys(s, <<15>>)
    assert render(expanded) =~ "last line"
    refute render(expanded) =~ "\e[2J"
    assert render(expanded) =~ "Ctrl+O collapse"
    assert render(keys(expanded, <<15>>)) == render(s)
    s = Enum.reduce(1..20, s, fn _, acc -> State.event(acc, finished) end)
    assert length(s.outputs) == 12
    assert length(s.log) == 21
    pending = %{s | approval: {"bash", "ticket", "HOST Bash\n  review me"}}
    assert keys(pending, <<15>>) == pending
  end

  test "expected absence, genuine failure and directly invoked commands stay distinct" do
    s = %State{config: [], id: "session", run: "turn"}
    result = {:ok, "missing · not found\n\nexit status 2"}
    event = {:norn, s.id, s.run, {:tool_finished, "bash", result}}
    screen = render(State.event(s, event))
    assert screen =~ "missing · not found"
    assert screen =~ "exit status 2"
    refute screen =~ "Failed"
    direct = State.event(%{s | action: "bash"}, event)
    assert [_] = State.event(direct, {:norn, s.id, s.run, {:finished, result}}).log
    error = {:norn, s.id, s.run, {:tool_finished, "bash", {:error, :enoent}}}
    assert render(State.event(s, error)) =~ "Failed"
  end

  test "the welcome logo lines up at the minimum width and hides below it" do
    s = %State{config: []}
    {rows, _} = View.frame(s, {52, 24}, 0, false)

    assert ["    ╱╲ ╱╲      N O R N", "    ╲ ╳ ╱", "    ╱╱ ╲╲      Ask a question" <> _] =
             rows
             |> Enum.filter(&String.contains?(&1, "╱"))
             |> Enum.map(&String.trim_trailing/1)

    assert render(s, {51, 24}) =~ "Type a prompt or / for commands"
  end

  test "startup offers an explicit workspace decision and permissions change in place", c do
    s = State.init(c.config, nil, true) |> loaded() |> keys("\r")
    assert s.menu.kind == {:permissions, File.cwd!()}
    assert Norn.info(s.id).tools == []
    s = State.key(s, :escape)
    assert s.root == nil
    dir = Path.join(c.tmp_dir, "new project")
    s = keys(s, "/workspace #{dir}\r")
    assert render(s) =~ "Create"
    refute File.exists?(dir)
    s = keys(s, "agent\r")
    assert s.root == dir
    assert s.config[:mode] == "agent"
    id = s.id
    assert render(keys(s, "/tools\r"), {110, 45}) =~ "bash"
    assert Norn.info(id).permissions["create_file"] == :auto
    assert render(s) =~ "Auto  ·  Agent"
    s = keys(s, "/permissions\rread\r")
    assert s.id == id
    assert Norn.info(id).mode == "read"
    refute "bash" in Norn.info(id).tools
    s = keys(s, "/permissions\rchat\r")
    assert s.id == id
    assert Norn.info(id).tools == []
    assert keys(s, "/memory\r").notice =~ "ephemeral"
    State.key(s, :quit)
  end

  test "TUI memory settings and direct children are visible to the parent", c do
    previous = System.get_env("NORN_HOME")
    System.put_env("NORN_HOME", Path.join(c.tmp_dir, "private"))

    on_exit(fn ->
      if previous, do: System.put_env("NORN_HOME", previous), else: System.delete_env("NORN_HOME")
    end)

    config = Keyword.put(c.config, :store, Path.join(Norn.Journal.root(), "history"))
    root = Path.join(c.tmp_dir, "source")
    child = Path.join(c.tmp_dir, "child")
    s = State.init(config, nil) |> loaded() |> keys("\r/workspace #{root}\ragent\r")
    assert s.root == root
    s = keys(s, "/remember project build mix test\r/memory\renable\r")
    assert s.config[:memory]
    assert Norn.info(s.id).memory
    assert render(keys(s, "/memory\rview\r")) =~ "mix test"
    s = keys(s, "/memory\rdisable\r")
    refute Norn.info(s.id).memory
    parent = s.id
    s = keys(s, "/fork #{child}\r")
    id = s.id
    assert Norn.children(parent) == [id]
    File.write!(Path.join(child, "a file"), "updated")
    s = keys(s, "/environments\r\r")
    assert s.id == parent
    assert keys(s, "/diff\r\r") |> render() =~ "updated"
    s = keys(s, "/merge #{id} a file\r")
    assert File.read!(Path.join(root, "a file")) == "updated"
    State.key(s, :quit)
  end

  test "workspace picker puts the preferred isolation engine first and pins shared containers",
       c do
    config = Keyword.put(c.config, :container_engine, :docker)
    s = State.init(config, nil) |> loaded() |> keys("\r/permissions\risolated")
    assert [{"isolated · Docker", _}, {"isolated · Podman", _}] = s.menu.rows
    assert [{"isolated · Podman", _}] = Menu.filter(s.menu, "podman").rows
    open = %{s | menu: nil, root: File.cwd!(), backend: "docker"}
    picker = keys(open, "/permissions\r")
    assert [{"isolated · Docker", _}] = Menu.filter(picker.menu, "isolated").rows
    assert Menu.filter(picker.menu, "agent").rows == []
  end

  test "an unknown model cannot start a session, including via /new", c do
    s = State.init([model: "oops"] ++ c.config, nil) |> loaded()
    assert is_nil(s.id)
    assert render(s) =~ "oops is not listed"
    s = keys(s, "bet\r")
    assert s.selection.model == "beta"
    original = s.id
    s = keys(s, "/new test-tui typo\r") |> loaded()
    assert s.id == original
    assert render(s) =~ "typo is not listed"
    s = keys(s, "alpha\r")
    assert s.id != original
    assert s.selection.model == "alpha"
    assert Norn.info(s.id).history == []
    assert keys(s, "/sessions\r\e[B\r").id == original
    assert State.key(s, :quit) == :quit
  end

  test "auto matching is visible, explicit choices toggle and escaping preserves the draft", c do
    s = State.init(c.config, nil) |> loaded() |> keys("\rdesign a board game ")
    assert render(s) =~ "$tabletop · auto"
    assert keys(s, "$table") |> State.key(:escape) |> Map.fetch!(:draft) == s.draft
    selected = keys(s, "$table\t")
    assert selected.context == [skills: "tabletop"]
    refute render(selected) =~ "· auto"
    assert keys(selected, "$tabletop\r").context == []
    assert keys(selected, "\vclear\r").context == []
    assert keys(s, "\vskills\r").menu.kind == :skills
    State.key(s, :quit)
  end

  test "workspace discovery skips symlinks, control characters and generated trees", c do
    for path <- ["folder/with spaces", ".git/HEAD", "_build/debug", "bad\e[31m"] do
      file = Path.join(c.tmp_dir, path)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, "example")
    end

    File.ln_s!("folder", Path.join(c.tmp_dir, "link"))
    {:ok, env} = Norn.environment(c.tmp_dir)
    on_exit(fn -> Norn.close_environment(env) end)
    {:ok, id} = Norn.session(model: TestModel, environment: env, mode: "read")
    {:ok, paths} = Norn.Runtime.command(id, "files")
    assert Menu.files(paths).rows == [{"folder/with spaces", ""}, {"tabletop/SKILL.md", ""}]
  end

  test "opening files needs consent without a workspace and literal @@ cancels discovery", c do
    s = State.init(c.config, nil) |> loaded() |> keys("\r")
    assert keys(s, "@").menu.kind == :workspace
    assert keys(s, "@@").draft == {"@", ""}
    assert is_nil(Norn.info(s.id).environment)
    State.key(s, :quit)

    {:ok, env} = Norn.environment(c.tmp_dir)
    on_exit(fn -> Norn.close_environment(env) end)
    config = Keyword.merge(c.config, environment: env, tools: [Norn.Tools.Read])
    s = State.init(config, nil) |> loaded() |> keys("\r@@")
    assert s.draft == {"@", ""}
    assert is_nil(s.job) and is_nil(s.menu)
    State.key(s, :quit)
  end

  test "every tool has the same short answers and the default is denial" do
    for name <- ["bash", "start_job", "start_container_job", "run_host_command"] do
      for yes <- ~w(y Y yes YES), do: assert(Norn.Feedback.decision(name, "key", yes) == :allow)

      for always <- ["a", "A", "always", "Always allow"],
          do: assert(Norn.Feedback.decision(name, "key", always) == :always)

      for no <- ["", "n", "no", "never", "yesterday", nil],
          do: assert(Norn.Feedback.decision(name, "key", no) == :deny)

      assert Norn.Feedback.decision(name, "key", "allow another") == :deny
      assert Norn.Feedback.decision(name, "key", "allow key") == :allow
    end

    args = %{"path" => "example", "content" => "\e[2Jexample"}
    refute Norn.Feedback.approval("create_file", args, "key") =~ "\e"
  end

  test "short choices use the current request internally and strip terminal controls", c do
    {:ok, tools} = Norn.Tools.Host.configure(["printf"])
    s = State.init(Keyword.put(c.config, :tools, tools), nil) |> loaded() |> keys("\rhost\r")
    assert_receive {:norn, _, _, {:approval, ticket, "run_host_command", _}} = event, 1000
    pending = State.event(s, event)
    refute render(pending) =~ ticket
    assert render(pending) =~ "› n  No"
    assert render(pending) =~ "Always allow"
    assert render(keys(pending, "\e[A")) =~ "› y  Yes"
    assert render(keys(pending, "\e[B")) =~ "› a  Always allow"
    assert render(keys(pending, "y\e[200~a\r\e[201~")) =~ "› n  No"
    assert render(keys(pending, "any")) =~ "› n  No"
    assert Norn.info(s.id).approval.id == ticket
    refute render(pending) =~ "\e[2J"
    assert render(keys(pending, "yes\r")) =~ "run_host_command · allow"
    assert_receive {:norn, _, _, {:tool_finished, "run_host_command", {:ok, _}}}, 1000
    assert_receive {:norn, _, _, {:finished, {:ok, "alpha"}}}, 1000
    State.key(s, :quit)
  end

  test "fragmented input, bracketed paste, cursor movement and wide characters", c do
    assert {[:up, :left], "\e["} = Input.decode("\e[A\e[D\e[")
    assert {[], paste} = Input.decode("\e[200~one\r\n/quit")
    assert {[{:paste, "one\n/quit"}], ""} = Input.decode(paste <> "\e[201~")
    assert {"a", "🤝"} = Input.edit({"a🤝", ""}, :left)
    s = State.init(c.config, nil) |> loaded() |> keys("\r\e[200~Hei\n新しい $x @x\e[201~")
    assert s.draft == {"Hei\n新しい $x @x", ""}
    assert s.context == [] and s.run == nil
    {rows, {cursor_y, cursor_x}} = View.frame(s, {40, 14}, 0, false)
    assert length(rows) == 14
    assert cursor_x == 17
    assert Enum.at(rows, cursor_y - 1) =~ "新しい"
    assert render(s, {80, 24}) =~ "Hei"
    assert length(elem(View.frame(s, {10, 5}, 0, true), 0)) == 5
    State.key(s, :quit)
  end

  test "a denied Bash grant is visible and quit only detaches", c do
    {:ok, env} = Norn.environment(c.tmp_dir)
    on_exit(fn -> Norn.close_environment(env) end)

    {:ok, config} =
      c.config
      |> Keyword.merge(environment: env, policy: %{"bash" => :deny})
      |> Norn.Access.configure("agent", false)

    s = State.init(config, nil) |> loaded() |> keys("\r")
    assert s.access =~ "no Bash"
    refute s.access =~ "+ Bash"
    id = s.id
    :quit = State.key(s, :quit)
    assert %{id: ^id, mode: "agent"} = Norn.info(id)
  end

  defp until_event(s, predicate, left \\ 60)
  defp until_event(_s, _, 0), do: flunk("Missing UI event")

  defp until_event(s, predicate, left) do
    if predicate.(s) do
      s
    else
      assert_receive {:norn, _, _, _} = event, 1000
      until_event(State.event(s, event), predicate, left - 1)
    end
  end

  test "an approval cannot consume an in-progress draft, and resolution restores it", c do
    {:ok, tools} = Norn.Tools.Host.configure(["printf"])
    s = State.init(Keyword.put(c.config, :tools, tools), nil) |> loaded() |> keys("\rhost\ry")
    s = until_event(s, & &1.approval)
    assert s.draft == {"y", ""}
    assert s.decision == ""
    assert render(s) =~ "› n  No"
    s = keys(s, "\r") |> until_event(&is_nil(&1.run))
    assert s.draft == {"y", ""}
    assert render(s) =~ "run_host_command · deny"
    assert s.commands == 0
    State.key(s, :quit)
  end

  test "S grants just the displayed folder and stays unavailable for host Bash", c do
    dir = Path.join(c.tmp_dir, "outputs")
    File.mkdir!(dir)

    config =
      Keyword.put(c.config, :inspection, %{
        "roots" => [],
        "variables" => [],
        "directory_roots" => [dir]
      })

    root = Path.join(c.tmp_dir, "project")
    s = State.init(config, nil) |> loaded() |> keys("\r/workspace #{root}\ragent\r")
    File.write!(Path.join(root, "note.txt"), "hello")
    args = %{"path" => "note.txt", "destination" => Path.join(dir, "demo/note.txt")}
    {:ok, _} = Norn.invoke(s.id, "export_file", args)
    s = until_event(s, & &1.approval)
    assert render(s) =~ "Folder scope"
    assert render(s) =~ "› n  No"
    assert render(keys(s, "s")) =~ "› s  Allow folder"
    assert render(State.key(s, {:paste, "s"})) =~ "› n  No"
    s = keys(s, "s\r") |> until_event(&is_nil(&1.run))
    assert File.read!(args["destination"]) == "hello"
    assert s.remembered == %{"export" => 1}
    assert render(keys(s, "/tools\r"), {100, 50}) =~ "Folder grants · export"
    {:ok, _} = Norn.invoke(s.id, "bash", %{"command" => "echo hello > /dev/null"})
    s = until_event(s, & &1.approval)
    refute render(s) =~ "Allow folder"
    assert render(keys(s, "s")) =~ "› n  No"
    State.key(s, :quit)
  end

  test "Auto and Always are visible, session-scoped and resettable from the keyboard", c do
    s = State.init(c.config, nil) |> loaded() |> keys("\r/workspace #{c.tmp_dir}\ragent\r")
    assert render(s) =~ "Auto  ·  Agent"
    s = keys(s, "/auto\r")
    assert render(s) =~ "Tool approvals · Auto"
    s = keys(s, "ask\r")
    assert render(s) =~ "Ask  ·  Agent"
    refute Norn.info(s.id).auto
    s = keys(s, "/auto on\r")
    assert Norn.info(s.id).auto

    {:ok, _} = Norn.invoke(s.id, "bash", %{"command" => "set -e\nprintf 'one'\nprintf 'two'"})
    s = until_event(s, & &1.approval)
    assert render(s) =~ "  printf 'one'\n    printf 'two'"
    assert render(s) =~ "This exact command for this session"
    s = keys(s, "a")
    assert render(s) =~ "› a  Always allow"
    assert Norn.info(s.id).approval
    s = keys(s, "\r") |> until_event(&is_nil(&1.run))
    assert s.remembered == %{"bash" => 1}
    assert render(keys(s, "/tools\r"), {100, 34}) =~ "Always allow · bash"
    history = render(keys(s, "/decisions\r"), {100, 34})
    assert history =~ "Reviewer · enforce · test-tui alpha"
    assert history =~ "AI review enforce"
    assert history =~ "bash · allow · host · always"
    s = keys(s, "/auto reset\r")
    assert s.remembered == %{}
    assert Norn.info(s.id).auto
    State.key(s, :quit)
  end

  test "long approvals open at the start, scroll and keep controls visible" do
    script = Enum.map_join(1..30, "\n", &"echo row #{&1}")
    question = Norn.Feedback.review("bash", %{"command" => script <> "\e[2J"})
    s = %State{config: [auto: true], approval: {"bash", "ticket", question}}

    assert render(s) =~ "echo row 1"
    assert render(s) =~ "PgUp/Dn to review"
    refute render(s) =~ "row 30"
    scrolled = Enum.reduce(1..6, s, fn _, s -> State.key(s, :page_down) end)
    assert render(scrolled) =~ "echo row 30\\u{1B}[2J"

    for size <- [{35, 12}, {40, 12}, {40, 18}, {52, 20}, {80, 24}, {170, 50}] do
      frame = render(scrolled, size)
      assert frame =~ "Always allow"
      assert frame =~ "Enter confirm"
      assert frame =~ ~r/Esc (stop|cancel)/
      refute frame =~ "ticket"
      assert length(String.split(frame, "\n")) == elem(size, 1)

      pages = Stream.iterate(s, &State.key(&1, {:page_down, size})) |> Enum.take(20)
      joined = Enum.map_join(pages, "\n", &render(&1, size))
      for n <- 1..30, do: assert(joined =~ "echo row #{n}")

      back =
        Enum.reduce(1..20, List.last(pages), fn _, page -> State.key(page, {:page_up, size}) end)

      assert back.scroll == 0
    end
  end

  if Norn.Tools.Sandbox.installed?() and File.regular?("/usr/bin/python3") do
    test "sandbox approvals describe the scope and reason, without a host prompt", c do
      config = Keyword.put(c.config, :reviewer, "current")
      s = State.init(config, nil) |> loaded() |> keys("\r/workspace #{c.tmp_dir}\ragent\r")
      {:ok, _} = Norn.invoke(s.id, "bash", %{"command" => "python3 report.py"})
      s = until_event(s, & &1.approval)
      screen = render(s, {110, 36})
      assert screen =~ "Sandbox · temporary project copy"
      assert screen =~ "invalid review"
      refute screen =~ "HOST Bash"
      s = keys(s, "n\r") |> until_event(&is_nil(&1.run))
      assert render(keys(s, "/decisions\r"), {110, 36}) =~ "observe · ask (invalid review)"
      State.key(s, :quit)
    end
  end

  test "transport failure keeps the request visible and resets the selection", c do
    s = %State{
      config: [auto: true],
      id: "unavailable",
      endpoint: {:socket, Path.join(c.tmp_dir, String.duplicate("x", 160))},
      approval: {"bash", "ticket", "HOST Bash\n  printf demo"}
    }

    assert render(keys(s, "a"), {40, 12}) =~ "Exact request · this session only"
    retry = keys(s, "a\r")
    assert retry.approval == s.approval
    assert render(retry) =~ "Decision failed · Use a shorter NORN_HOME"
    assert render(retry) =~ "› n  No"
  end

  test "edit a pending follow-up, steer and preserve the next unsent message", c do
    {:ok, tools} = Norn.Tools.Host.configure(["printf"])
    s = State.init(Keyword.put(c.config, :tools, tools), nil) |> loaded() |> keys("\rhost\r")
    s = keys(s, "next\r")
    assert %{items: [%{prompt: "next"}]} = Norn.queue(s.id)
    s = keys(s, "/queue\r\redit\r")
    assert s.draft == {"next", ""}
    assert Norn.queue(s.id).items == []
    s = keys(s, " step\rchange focus\tcontinue typing")
    assert s.draft == {"continue typing", ""}
    s = until_event(s, fn x -> !x.run && Enum.count(x.log, &(elem(&1, 0) == :assistant)) == 2 end)
    assert s.draft == {"continue typing", ""}
    assert s.queue.items == []
    assert Enum.count(s.log, &(&1 == {:user, "next step"})) == 1
    assert Enum.count(s.log, &(&1 == {:user, "change focus"})) == 1
    assert Norn.info(s.id).active == nil
    State.key(s, :quit)
  end

  test "live selection changes preserve each session's unfinished draft", c do
    s = State.init(c.config, nil) |> loaded() |> keys("\r")
    original = s.id
    {:ok, peer} = Norn.branch(s.id)
    {:ok, _} = Norn.submit(peer, "from the other client")
    s = keys(s, "original draft\vsessions\r\e[B\r")
    assert s.id == peer
    assert s.draft == {"", ""}
    s = keys(s, "peer draft\vsessions\r\e[B\r")
    assert s.id == original
    assert s.draft == {"original draft", ""}
    s = keys(s, "\vsessions\r\e[B\r")
    assert s.draft == {"peer draft", ""}
    State.key(s, :quit)
  end

  test "request, watch and stop a background command with no model turn", c do
    s = State.init(c.config, nil) |> loaded() |> keys("\r/workspace #{c.tmp_dir}\ragent\r")
    s = keys(s, "/run echo denied\r") |> until_event(& &1.approval)
    assert render(s) =~ "HOST Bash"
    assert render(s) =~ "Always allow"
    s = keys(s, "n\r") |> until_event(&is_nil(&1.run))
    assert Norn.jobs(s.id) == {:ok, []}
    s = keys(s, "/run printf '\\033[2Jmarker'; sleep 8\r") |> until_event(& &1.approval)
    s = keys(s, "y\r") |> until_event(&is_nil(&1.run))
    assert s.commands == 1
    assert s.jobs |> hd() |> Map.fetch!(:status) == "running"
    assert render(s) =~ "1 running"
    assert render(s) =~ "History off"
    assert Norn.info(s.id).history == []
    s = keys(s, "/jobs\r\r")
    assert {:job, id} = s.menu.kind
    assert {:ok, %{output: "\e[2Jmarker"}} = Norn.job(s.id, id, 300)
    s = Norn.TUI.Jobs.refresh(s)
    assert render(s) =~ "[2Jmarker"
    refute render(s) =~ "\e[2J"
    s = keys(s, "xstop\r") |> until_event(fn s -> hd(s.jobs).status == "cancelled" end)
    assert render(s) =~ "Job cancelled"
    s = State.key(s, :escape)
    assert s.menu.kind == :jobs
    State.key(s, :quit)
  end

  test "Ctrl-S jumps between live conversations while an approval waits", c do
    {:ok, tools} = Norn.Tools.Host.configure(["printf"])
    s = State.init(Keyword.put(c.config, :tools, tools), nil) |> loaded() |> keys("\r")
    id = s.id
    {:ok, peer} = Norn.branch(id, name: "Layout review")
    {:ok, _} = Norn.submit(peer, "host")

    assert Enum.any?(1..100, fn _ ->
             Process.sleep(5)
             Norn.info(peer).approval
           end)

    s = State.refresh(s, 1)
    assert render(s) =~ "1 other session needs approval"
    s = keys(s, "keep writing\x13layout\r")
    assert s.id == peer
    assert s.approval
    assert render(s) =~ "Approval required"
    s = keys(s, "\x13\e[B\r")
    assert s.id == id
    assert s.draft == {"keep writing", ""}
    assert Norn.info(peer).approval
    s = keys(s, "\x13layout\ry\r")
    assert s.id == peer
    refute s.approval
    s = until_event(s, &is_nil(&1.run))
    assert s.commands == 1
    State.key(s, :quit)
  end

  test "saved conversation picker resumes into a fresh local journal", c do
    store = Path.join(c.tmp_dir, "history")

    s =
      State.init(Keyword.put(c.config, :store, store), nil)
      |> loaded()
      |> keys("\r/rename Team notes\r")

    source = s.id
    assert render(s) =~ "Team notes"
    assert {:ok, "alpha"} = Norn.prompt(source, "summarize")
    s = keys(s, "/new\r")
    assert :ok = Norn.close(source)
    s = keys(s, "/resume\r") |> loaded()
    assert render(s) =~ "Team notes"
    s = keys(s, "notes\r")
    assert s.id != source
    assert s.name == "Team notes"
    assert render(s) =~ "summarize"
    assert s.grants == %{}
    assert Norn.info(source) == {:error, :not_found}
    State.key(s, :quit)
  end

  test "review shows the changed lines and defaults to keeping a file", c do
    s = State.init(c.config, nil) |> loaded() |> keys("\r")
    s = keys(s, "/workspace #{c.tmp_dir}\ragent\r")
    id = s.id
    path = Path.join(c.tmp_dir, "édition.md")
    File.write!(path, "original\n")
    args = %{"path" => "édition.md", "old" => "original", "new" => "revised"}
    {:ok, run} = Norn.invoke(id, "replace_text", args)
    assert_receive {:norn, ^id, ^run, {:approval, ticket, _, _}}, 1000
    :ok = Norn.decide(id, ticket, :allow)
    assert_receive {:norn, ^id, ^run, {:finished, {:ok, _}}}, 1000
    s = keys(s, "/changes\rédition\r")
    assert render(s) =~ "- original\n  + revised"
    assert render(s) =~ "u undo"
    assert render(keys(s, "u")) =~ "Restore the previous text?"
    s = keys(s, "u\r")
    assert match?({:edit, _}, s.menu.kind)
    assert File.read!(path) == "revised\n"
    s = keys(s, "u\e[B\r")
    assert s.notice =~ "Change undone"
    assert s.menu == nil
    assert File.read!(path) == "original\n"
    assert keys(s, "/changes\r").notice =~ "No text edits"
    State.key(s, :quit)
  end

  test "grapheme and word movement preserve multiline drafts without triggering history" do
    draft = {"start\n日本\nfour", "th"}
    assert {"start\n日本", "\nfourth"} = Input.vertical(draft, :up)
    assert {"start\n日本\nfo", "urth"} = Input.vertical({"start\n日本", "\nfourth"}, :down)
    assert {"text", "\nmore"} = Input.vertical({"text", "\nmore"}, :up)
    assert {"one ", "å🇳🇴 three"} = Input.edit({"one å🇳🇴 ", "three"}, :word_left)
    assert {"one å🇳🇴", " three"} = Input.edit({"one", " å🇳🇴 three"}, :word_right)
    assert {"", ""} = Input.edit({"  ", ""}, :word)
    s = %State{draft: draft, history: [{"old", []}]}
    assert State.key(s, :up).recall == nil
    assert State.key(s, :down).draft == draft

    assert {[:word_left, :word_right, :word_left, :word_right], ""} =
             Input.decode("\e[1;5D\e[1;5C\eb\ef")
  end

  test "line tails agree with full rendering across block and Unicode boundaries" do
    alias Norn.TUI.Text
    long = String.duplicate("å界 ", 1000)
    text = Enum.join([long, long, "", "last", long, "終わり", ""], "\n")

    for n <- 1..10 do
      assert Text.tail(text, n) == text |> String.split("\n") |> Enum.take(-n) |> Enum.join("\n")
    end

    assert Text.wrap("🤝abc", 1) == ["…", "a", "b", "c"]
    assert Text.wrap("ábc界", 2) == ["áb", "c", "界"]
    assert Text.wrap("abcdef", 3) == ["abc", "def"]
  end

  test "returning to a streaming session shows activity, earlier pages and no extra request", c do
    history =
      for i <- 1..90 do
        [%{role: :user, content: "request #{i}"}, %{role: :assistant, content: "answer #{i}"}]
      end

    file = Path.join(c.tmp_dir, "checkpoint")
    :ok = Norn.Checkpoint.save(file, List.flatten(history))
    {:ok, id} = Norn.resume(file, model: TestModel)
    {:ok, _} = Norn.attach(id)
    {:ok, run} = Norn.submit(id, "wait")
    assert_receive {:norn, ^id, ^run, :model_started}, 1000
    :ok = Norn.detach(id)
    s = State.init(c.config, nil) |> loaded() |> keys("\r/switch #{id}\r")
    assert length(s.log) == 161
    assert s.started
    assert render(s) =~ "Thinking"
    assert render(s) =~ "step 1"
    assert s.older == 20
    s = keys(s, "/earlier\r")
    assert s.older == nil
    assert length(s.log) == 181
    assert List.last(s.log) == {:user, "request 1"}
    assert Norn.info(id).active.id == run
    :ok = Norn.cancel(id)
    State.key(s, :quit)
  end

  test "Ctrl-R searches completed prompts, branches before revision and preserves drafts", c do
    s = State.init(c.config, nil) |> loaded() |> keys("\rfirst\r") |> until_event(&is_nil(&1.run))
    s = keys(s, "second\r") |> until_event(&is_nil(&1.run))
    original = s.id
    s = keys(s, "unfinished\x12seco\r")
    assert render(s) =~ "Turn 2"
    s = keys(s, "revise\r")
    assert s.id != original
    assert s.draft == {"second", ""}
    assert is_nil(s.run)
    assert Enum.map(Norn.info(s.id).history, & &1.content) == ["first", "alpha"]
    assert length(Norn.info(original).history) == 4
    s = keys(s, "\x13#{original}\r")
    assert s.draft == {"unfinished", ""}
    s = keys(s, "\x12first\rinsert\r")
    assert s.draft == {"unfinishedfirst", ""}
    State.key(s, :quit)
  end

  test "handoff requires explicit confirmation and pins the selected turn before model selection",
       c do
    s = State.init(c.config, nil) |> loaded() |> keys("\rfirst\r") |> until_event(&is_nil(&1.run))
    original = s.id
    s = keys(s, "/handoff\rtest-tui\r") |> loaded() |> keys("beta\r")
    assert render(s) =~ "Copy dialogue through turn 1?"
    assert render(s) =~ "private text"
    assert keys(s, "\r").id == original
    assert keys(s, "continue\r").id == original
    assert {:ok, _} = Norn.prompt(original, "later")
    s = keys(s, "\e[B\r")
    assert s.id != original
    assert s.selection.model == "beta"
    assert s.access =~ "Chat"
    assert s.root == nil
    assert s.skills.entries == %{}
    assert Enum.map(Norn.info(s.id).history, & &1.content) == ["first", "alpha"]
    assert Norn.info(s.id).last == nil
    State.key(s, :quit)
  end

  test "recalling a command-like prompt keeps it literal", c do
    s = State.init(c.config, nil) |> loaded() |> keys("\r")
    assert {:ok, _} = Norn.prompt(s.id, "/quit")
    s = keys(s, "\x12\rrecall\r")
    assert s.draft == {"//quit", ""}
    s = keys(s, "\r")
    assert s.run
    assert List.first(s.log) == {:user, "/quit"}
    State.key(s, :quit)
  end

  test "the context view shows actual bytes and unreported usage without submitting a prompt",
       c do
    config = Keyword.merge(c.config, context_bytes: 600, max_steps: 7)
    s = State.init(config, nil) |> loaded() |> keys("\r")
    assert render(keys(s, "/context\r")) =~ "No model input yet"
    assert {:ok, _} = Norn.prompt(s.id, "short")
    report = keys(s, "/context\r") |> render({110, 30})
    assert report =~ "/ 600 bytes"
    assert report =~ "7 steps"
    assert report =~ "unknown / uncapped · 0 of 1 reports"
    assert Norn.info(s.id).usage.reports == 1

    s = State.event(s, {:norn, s.id, "abc", {:started, "review"}})
    r = %{limit: 600, bytes: 580, omitted: 2, clipped: 1, recap: false}
    s = State.event(s, {:norn, s.id, "abc", {:context, r}})
    assert render(s, {100, 25}) =~ "96% context"
    assert render(s) =~ "2 messages omitted"
    assert Norn.ProviderCLI.error("budget_exhausted tokens") =~ "token budget"
    assert Norn.ProviderCLI.error({:unreported_usage, :cost}) =~ "cost usage"
  end

  test "command arguments keep the message draft, cursor and attachments through confirmation and cancellation",
       c do
    s = State.init(c.config, nil) |> loaded() |> keys("\r$tabletop\rkeep drafting\e[D")
    assert s.context == [skills: "tabletop"]
    assert s.draft == {"keep draftin", "g"}
    pending = keys(s, "\vrename Notes")
    assert pending.entry == {"rename", {"Notes", ""}}
    assert render(pending) =~ "/rename Notes"
    done = keys(pending, "\r")
    assert done.entry == nil
    assert Norn.info(done.id).name == "Notes"
    assert {done.draft, done.context} == {s.draft, s.context}
    editing = keys(done, "\vsave unsent.norn")
    restored = State.key(editing, :escape)
    assert restored.entry == nil
    assert {restored.draft, restored.context} == {s.draft, s.context}
    assert Norn.info(s.id).history == []
  end

  test "slash-prefixed pasted and queued messages are always data in the message editor", c do
    s = State.init(c.config, nil) |> loaded() |> keys("\r")

    for message <- ["/quit", "/run printf nope", "/remember global key value", "//path/to/data"] do
      editor = keys(s, "\e[200~" <> message <> "\e[201~")
      assert editor.menu == nil and editor.entry == nil
      assert editor.run == nil
      sent = State.key(editor, :enter) |> until_event(&is_nil(&1.run))
      assert {:user, ^message} = Enum.at(sent.log, 1)
      assert Enum.at(Norn.info(sent.id).history, -2).content == message
      assert Norn.jobs(sent.id) == {:ok, []}
    end

    assert :ok = Norn.pause_queue(s.id)
    assert {:ok, _} = Norn.enqueue(s.id, "/quit")
    s = keys(s, "/queue\r\redit\r")
    assert s.draft == {"//quit", ""}
    assert Norn.TUI.Composer.prompt(s) == "/quit"
  end

  test "split multibyte keys are held until complete alongside escape sequences" do
    for glyph <- ["á", "漢", "🌐"], n <- 1..(byte_size(glyph) - 1) do
      <<first::binary-size(^n), tail::binary>> = glyph
      assert {["a"], ^first} = Input.decode("a" <> first)
      assert {[^glyph, :left], ""} = Input.decode(first <> tail <> "\e[D")
    end

    assert {["x"], ""} = Input.decode(<<255, ?x>>)
  end
end
