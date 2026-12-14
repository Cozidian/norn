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
    on_exit(fn -> Application.put_env(:norn, :providers, previous) end)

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
    assert Menu.files(c.tmp_dir).rows == [{"folder/with spaces", ""}, {"tabletop/SKILL.md", ""}]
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

  test "pending permissions never accept a short approval for host commands", c do
    {:ok, tools} = Norn.Tools.Host.configure(["printf"])
    s = State.init(Keyword.put(c.config, :tools, tools), nil) |> loaded() |> keys("\rhost\r")
    assert_receive {:norn, _, _, {:approval, ticket, "run_host_command", _}} = event, 1000
    pending = State.event(s, event)
    assert render(pending) =~ "allow " <> ticket
    refute render(pending) =~ "\e[2J"
    assert render(keys(pending, "y\r")) =~ "run_host_command · deny"
    assert_receive {:norn, _, _, {:tool_finished, "run_host_command", {:error, :denied}}}, 1000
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
end
