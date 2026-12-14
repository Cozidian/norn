defmodule Norn.CapabilitiesTest do
  use ExUnit.Case, async: true
  alias Norn.Tools
  import TestModel, only: [ask: 3]
  @moduletag :tmp_dir
  setup %{tmp_dir: tmp} do
    src = Path.join(tmp, "src")
    File.mkdir!(src)
    {:ok, env} = Norn.environment(src)

    {:ok, id} =
      Norn.session(
        model: TestModel,
        environment: env,
        tools: [Tools.Read, Tools.Write, Tools.Code, Tools.Documents, Tools.CreateDocument]
      )

    on_exit(fn -> if Process.alive?(env), do: Norn.close_environment(env) end)
    %{id: id, src: src, env: env}
  end

  test "search, syntax diagnostics and all-or-nothing typed patches", c do
    file = Path.join(c.src, "a.ex")
    File.write!(file, "one\ntwo\n")
    assert {:ok, "a.ex:2: two"} = ask(c.id, "search", %{text: "two"})
    assert {:ok, "2  two"} = ask(c.id, "read_lines", %{path: "a.ex", start: 2, count: 1})

    assert {:ok, "Error: :invalid_arguments"} =
             ask(c.id, "read_lines", %{path: "a.ex", start: "2"})

    assert {:ok, "Syntax OK"} = ask(c.id, "diagnose", %{path: "a.ex"})
    bad = %{path: "a.ex", edits: [%{old: "one", new: "first"}, %{old: "missing", new: "!"}]}
    assert {:ok, "Error: :text_not_found"} = ask(c.id, "apply_patch", bad)
    assert File.read!(file) == "one\ntwo\n"

    assert {:ok, "Updated a.ex"} =
             ask(c.id, "apply_patch", %{bad | edits: [%{old: "one", new: "first"}]})

    assert File.read!(file) == "first\ntwo\n"
  end

  test "a live fork rejects conflicts before applying selected changes", c do
    File.write!(Path.join(c.src, "x"), "base")
    dest = Path.join(c.tmp_dir, "copy")
    {:ok, id} = Norn.fork(c.id, into: dest)
    fork = Norn.info(id).environment
    on_exit(fn -> Norn.close_environment(fork) end)
    File.write!(Path.join(dest, "x"), "fork")
    File.write!(Path.join(dest, "y"), "added")
    File.write!(Path.join(c.src, "x"), "concurrent")
    assert {:ok, [%{state: :conflict}, %{state: :created}]} = Norn.diff(id)
    assert {:error, {:conflict, "x"}} = Norn.merge(id, ["x", "y"])
    refute File.exists?(Path.join(c.src, "y"))
    File.write!(Path.join(c.src, "x"), "base")
    assert {:ok, _} = Norn.merge(id, ["x", "y"])
    assert File.read!(Path.join(c.src, "x")) == "fork"
    assert {:ok, []} = Norn.diff(id)
  end

  test "basic DOCX and XLSX artifacts are parsed, checked and never overwritten", c do
    for {name, body} <- [
          {"brief.docx", "Hei Åse & Fred\nOK"},
          {"data.xlsx", "name,number\nÅse,13"}
        ] do
      assert {:ok, result} = ask(c.id, "create_document", %{path: name, content: body})
      assert result =~ "SHA256"
      assert {:ok, ^result} = ask(c.id, "verify_artifact", %{path: name})
      assert {:ok, text} = ask(c.id, "read_document", %{path: name})
      assert text =~ "Åse"

      assert {:ok, "Error: " <> _} =
               ask(c.id, "create_document", %{path: name, content: "overwrite"})
    end

    assert {:ok, "Error: :invalid_path"} = ask(c.id, "read_document", %{path: "../bad.pdf"})
  end

  test "profiles, project instructions and skills require explicit selection", c do
    File.write!(Path.join(c.src, "AGENTS.md"), "only test locally")
    skill = Path.join(c.tmp_dir, "SKILL.md")
    File.write!(skill, "include references")

    {:ok, flags} =
      Norn.Options.config(%{
        "profile" => "writer",
        "workspace" => c.src,
        "instructions" => true,
        "skill" => skill,
        "model" => "demo"
      })

    Norn.close_environment(c.env)
    {:ok, opts, owned} = Norn.Options.build(flags, nil)
    on_exit(fn -> Norn.close_environment(owned) end)
    assert opts[:system] =~ "include references"
    assert opts[:system] =~ "only test locally"
    assert Tools.Documents in opts[:tools]
    refute Tools.CreateDocument in opts[:tools]
  end

  test "stdio MCP discovers and invokes typed tools, with host-side validation", c do
    {:ok, mod} = Norn.MCP.connect(["python3", "-I", Path.expand("fixtures/mcp.py", __DIR__)])
    {:ok, id} = Norn.session(model: TestModel, environment: c.env, tools: [mod])
    assert {:ok, "42"} = ask(id, "mcp_twice", %{n: 21})
    assert {:ok, "Error: :invalid_arguments"} = ask(id, "mcp_twice", %{n: "21"})
  end
end
