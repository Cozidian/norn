defmodule Norn.TUI.TranscriptTest do
  use ExUnit.Case, async: true
  alias Norn.TUI.{Approval, Input, Menu, State, Text, View}

  defp frame(s, size \\ {82, 32}, color \\ false) do
    {rows, _} = View.frame(s, size, 0, color)
    Enum.join(rows, "\n")
  end

  defp state, do: %State{config: [auto: true], id: "session", run: "turn"}
  defp event(s, e), do: State.event(s, {:norn, s.id, s.run, e})

  defp tool(s, name, args, result) do
    s
    |> event({:tool_started, name, args})
    |> event({:tool_finished, name, result})
  end

  defp keys(s, bytes) do
    {keys, ""} = Input.decode(bytes)
    Enum.reduce(keys, s, &State.key(&2, &1))
  end

  test "wheel reports are distinct from arrows, clicks and pasted text" do
    assert {[], pending} = Input.decode("\e[<64;12;")

    assert {[:wheel_up, :wheel_down, :up, :down], ""} =
             Input.decode(pending <> "8M\e[<65;12;8M\e[A\e[B")

    assert {[:wheel_up, :wheel_down], ""} =
             Input.decode(<<"\e[M", 96, 42, 43, "\e[M", 97, 42, 43>>)

    assert {["a", "b"], ""} = Input.decode("a\e[<0;1;2M\e[<0;1;2m\e[<66;1;2Mb")
    assert {[paste: "[<64;8;9M"], ""} = Input.decode("\e[200~\e[<64;8;9M\e[201~")
  end

  test "scrolling changes the visible transcript without recalling a prompt or losing a draft" do
    answer = Enum.map_join(1..50, "\n", &"line #{&1}")

    s = %{
      state()
      | run: nil,
        log: [assistant: answer],
        history: [{"last prompt", []}],
        draft: {"keep", " this"},
        context: [files: "notes.txt"]
    }

    up = "\e[<64;8;9M"
    down = "\e[<65;8;9M"
    scrolled = keys(s, up)
    assert scrolled == %{s | scroll: 3}
    assert keys(scrolled, <<12>>) == scrolled
    assert frame(s) =~ "line 50"
    refute frame(scrolled) =~ "line 50"
    assert keys(scrolled, down) == s
    assert keys(s, "\e[A").draft == {"last prompt", ""}
    assert keys(s, "\e[A\e[B").draft == s.draft
    assert keys(%{s | log: [assistant: "short"]}, up).scroll == 0

    top = keys(s, String.duplicate(up, 50))
    assert keys(top, up) == top
    assert keys(top, down).scroll == top.scroll - 3
    assert keys(top, String.duplicate(down, 50)) == s
  end

  test "wheel events page long approval text without moving the decision or a menu selection" do
    question = "HOST Bash\n" <> Enum.map_join(1..40, "\n", &"echo row #{&1}")
    s = %{state() | approval: {"bash", "ticket", question}}
    scrolled = keys(s, "\e[<65;11;6M")
    assert scrolled == %{s | scroll: 3}
    assert Approval.decision(scrolled) == :deny
    assert keys(scrolled, "\e[<64;11;6M") == s
    picker = %{state() | menu: Menu.commands()}
    assert keys(picker, "\e[<65;11;6M") == picker
  end

  test "successful work folds at message boundaries, with inspectable details" do
    s =
      state()
      |> tool("read_file", %{"path" => "README.md"}, {:ok, "private file contents"})
      |> tool("glob", %{"pattern" => "*.json"}, {:ok, "a.json"})
      |> tool("bash", %{"command" => "mix test"}, {:ok, "tests passed\nexit status 0\n"})
      |> event({:agent_progress, "Checking the other workspace."})
      |> tool("run_command", %{"command" => "pwd"}, {:ok, "/workspace\nexit status 0"})
      |> tool("create_file", %{"path" => "a.ex", "content" => "new code"}, {:ok, "Created a.ex"})
      |> event({:finished, {:ok, "Ready"}})

    compact = frame(s)
    assert compact =~ "2 lookups · 1 command"
    assert compact =~ "Checking the other workspace."
    assert compact =~ "✓ Created a.ex"
    assert compact =~ "Ctrl+O details"
    refute compact =~ "new code"
    refute compact =~ "mix test"
    refute compact =~ "Commands started"

    expanded = keys(s, "/details\r")
    detail = frame(expanded)
    assert detail =~ "README.md"
    assert detail =~ "*.json"
    assert detail =~ "tests passed · exit status 0"
    assert detail =~ "/workspace"
    assert detail =~ "+ new code"
    refute detail =~ "private file contents"
    assert frame(keys(expanded, <<15>>)) == compact

    draft = keys(s, "unfinished")
    assert keys(draft, <<15>>).draft == draft.draft
    assert [{"details", _} | _] = Menu.filter(Menu.commands(), "code blocks").rows
  end

  test "failures, nonzero exits and direct commands stay visible" do
    s =
      state()
      |> tool("bash", %{"command" => "ls missing"}, {:ok, "not found\nexit status 2"})
      |> tool("read_file", %{"path" => "bad.txt"}, {:error, :enoent})

    screen = frame(s)
    assert screen =~ "ls missing"
    assert screen =~ "not found · exit status 2"
    assert screen =~ "bad.txt"
    assert screen =~ "Failed"

    result = {:ok, "done\nexit status 0"}

    direct =
      %{s | action: "bash"}
      |> tool("bash", %{"command" => "echo done"}, result)
      |> event({:finished, result})
      |> frame()

    assert direct =~ "echo done"
    assert length(String.split(direct, "done · exit status 0")) == 2
  end

  test "Markdown and code get styles without carrying terminal escapes into either mode" do
    answer = """
    ## Local setup
    - Use **local** mode and `mix`.
    ```elixir
    def hello, do: "Hello 界"
    ```
    ~~~diff
    -old
    +new\e[2J
    ~~~
    """

    s = event(state(), {:finished, {:ok, answer}})
    plain = frame(s)
    assert plain =~ "Local setup"
    assert plain =~ "• Use local mode and mix."
    assert plain =~ "╭─ elixir"
    assert plain =~ "│ def hello, do: \"Hello 界\""
    assert plain =~ "│ +new"
    refute plain =~ "```"
    refute plain =~ "\e"
    color = frame(s, {82, 32}, true)
    assert color =~ "\e[1;34mdef\e[0m"
    assert color =~ "\e[31m-old\e[0m"
    assert color =~ "\e[32m+new"
    assert String.replace(color, ~r/\e\[[\d;]*m/, "") == plain
  end

  test "JSON presentation preserves duplicate keys, numeric literals, escapes and order" do
    raw = ~S|{"z":1.00e-3,"a":"x, \"[y]\"","a":true,"b":[null,{},[]]}|
    pretty = Norn.TUI.JSON.pretty(raw)
    assert pretty =~ ~S|"z": 1.00e-3,|
    assert pretty =~ ~S|"a": "x, \"[y]\"",|
    assert pretty =~ ~S|"a": true,|
    assert String.starts_with?(pretty, "{\n  \"z\"")
    assert JSON.decode!(pretty) == JSON.decode!(raw)

    for answer <- [raw, "```json\n#{raw}\n```"] do
      screen = frame(event(state(), {:finished, {:ok, answer}}))
      assert screen =~ "╭─ json"
      assert screen =~ "│   \"z\": 1.00e-3"
    end

    args = %{"command" => "show settings"}
    output = tool(state(), "bash", args, {:ok, raw <> "\nexit status 0"})
    refute frame(output) =~ "1.00e-3"
    assert frame(keys(output, <<15>>)) =~ "│   \"z\": 1.00e-3"
    assert frame(keys(output, <<15>>)) =~ "exit status 0"
  end

  test "incomplete fences stream and invalid or deeply nested JSON remains readable" do
    s = event(state(), {:delta, "```json\n{\"sample\":"})
    assert frame(s) =~ "│ {\"sample\":"
    assert frame(event(s, {:delta, "true}"})) =~ "│   \"sample\": true"
    assert frame(event(state(), {:finished, {:ok, "```json\n{oops\n```"}})) =~ "│ {oops"
    deep = String.duplicate("[", 40) <> String.duplicate("]", 40)
    assert Norn.TUI.JSON.pretty(deep) == nil
    assert Norn.TUI.JSON.pretty(String.duplicate(" ", 65_536) <> "{}") == nil
  end

  test "long blocks fold individually without losing the rest of the answer" do
    rows = Enum.map_join(1..15, "\n", &"row #{&1}")
    s = event(state(), {:finished, {:ok, "```text\n#{rows}\n```\nNext step"}})
    assert frame(s) =~ "7 more · Ctrl+O expand"
    assert frame(s) =~ "Next step"
    refute frame(s) =~ "row 15"
    expanded = keys(s, <<15>>)
    assert frame(expanded) =~ "row 15"
    assert frame(expanded) =~ "Ctrl+O compact"
    assert frame(keys(expanded, <<15>>)) == frame(s)
  end

  test "structured approvals always expose exact fields and never inherit folding" do
    args = %{
      "program" => "example",
      "arguments" => Enum.map(1..30, &"arg-#{&1}") ++ ["å\e\u202E"]
    }

    assert JSON.decode!(Approval.fields(args)) == args
    s = event(state(), {:approval, "private-ticket", "run_host_command", args})
    assert frame(s) =~ "HOST command"
    assert frame(s) =~ "› n  No"
    assert frame(s) =~ "\"arguments\": ["
    assert keys(s, <<15>>) == s
    assert Approval.decision(keys(s, "y\e[200~a\r\e[201~")) == :deny

    for size <- [{40, 12}, {82, 24}] do
      pages = Stream.iterate(s, &State.key(&1, {:page_down, size})) |> Enum.take(24)
      text = Enum.map_join(pages, "\n", &frame(&1, size))
      assert text =~ "\"arg-30\""
      assert text =~ "å\\u001B\\u202E"
      assert text =~ "\"program\": \"example\""
      refute text =~ "private-ticket"
      refute text =~ "Ctrl+O"
      refute text =~ "\e"
      refute text =~ "\u202E"
    end
  end

  test "narrow terminals retain workspace identity and wide prose wraps at words" do
    root = "/home/test/long/parent/directory/project"

    answer =
      String.duplicate("Hello 界 ", 28) <> "\n```\n" <> String.duplicate("界", 100) <> "\n```"

    s = %{state() | root: root, access: "Isolated · Docker", run: nil, log: [assistant: answer]}
    assert frame(s, {46, 20}) =~ "…/project"
    assert frame(s, {160, 20}) =~ root
    assert Text.prose("one two three", 9) == ["one two", "three"]

    for width <- [35, 46, 80, 160, 240] do
      {lines, _} = View.frame(s, {width, 25}, 0, false)
      assert length(lines) == 25
      assert Enum.all?(lines, &(Text.width(&1) <= width))
      refute Enum.any?(lines, &String.contains?(&1, "�"))

      assert Enum.all?(
               Enum.filter(lines, &String.contains?(&1, "Hello")),
               &(Text.width(&1) <= 98)
             )
    end
  end
end
