defmodule Norn.ArtifactsTest do
  # Keep the real browser workload out of concurrent scheduling and deadline tests.
  use ExUnit.Case, async: false
  @moduletag :tmp_dir

  defmodule Vision do
    def chat(messages, _tools, opts) do
      case List.last(messages) do
        %{role: :user, content: request} ->
          [name, args] = JSON.decode!(request)
          {:tools, [%{name: name, arguments: args}]}

        %{role: :tool, image: url, content: summary} ->
          send(opts[:owner], {:image, url})
          {:ok, summary}

        tool ->
          {:error, {:missing_image, tool.content}}
      end
    end
  end

  defmodule Iterating do
    def chat(messages, _, opts) do
      images = for %{role: :tool, image: _} = result <- messages, do: result.name
      send(opts[:owner], {:images, images})

      case List.last(messages) do
        %{role: :user} ->
          {:tools, [%{name: "view_image", arguments: %{"path" => "site/icon.svg"}}]}

        %{name: "view_image"} ->
          {:tools, [%{name: "list_files", arguments: %{"path" => "site"}}]}

        _ ->
          {:ok, "done"}
      end
    end
  end

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    outputs = Path.join(dir, "outputs")
    File.mkdir_p!(Path.join(root, "site"))
    File.mkdir!(outputs)
    File.write!(Path.join(root, "site/index.html"), "<main>Hello</main>")

    File.write!(
      Path.join(root, "site/icon.svg"),
      ~s(<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32"><circle cx="16" cy="16" r="16"/></svg>)
    )

    {:ok, env} = Norn.environment(root)
    on_exit(fn -> if Process.alive?(env), do: Norn.close_environment(env) end)

    scope = %{
      "roots" => [outputs],
      "list_roots" => [outputs],
      "directory_roots" => [outputs],
      "variables" => []
    }

    opts = [
      model: {Vision, owner: self()},
      mode: "agent",
      environment: env,
      inspection: scope,
      store: Path.join(dir, "history")
    ]

    %{root: root, outputs: outputs, opts: opts, id: start(opts)}
  end

  defp start(opts) do
    {:ok, id} = Norn.session(opts)
    {:ok, _} = Norn.attach(id)
    id
  end

  defp finish(id, run, decision) do
    if decision do
      assert_receive {:norn, ^id, ^run, {:approval, key, _, _}}, 2000
      assert :ok = Norn.Runtime.command(id, to_string(decision), %{"request" => key})
      assert {:error, :stale_request} = Norn.decide(id, key, :grant)
    end

    assert_receive {:norn, ^id, ^run, {:finished, result}}, 20_000
    refute_received {:norn, ^id, ^run, {:approval, _, _, _}}
    result
  end

  defp run(id, name, args, decision \\ nil) do
    assert {:ok, ref} = Norn.invoke(id, name, args)
    finish(id, ref, decision)
  end

  defp file(c, name),
    do: %{"path" => "site/" <> name, "destination" => Path.join([c.outputs, "demo", name])}

  test "folder grant covers only native exports between the same directories and rejects foreign changes",
       c do
    page = file(c, "index.html")
    icon = file(c, "icon.svg")
    assert {:ok, _} = run(c.id, "export_file", page, :grant)
    assert File.read!(page["destination"]) == "<main>Hello</main>"

    assert {:ok, _} =
             run(c.id, "bash", %{"command" => "cp site/icon.svg '#{icon["destination"]}'"})

    assert File.regular?(icon["destination"])
    assert [%{scope: :file_export, source: :session} | _] = Norn.info(c.id).decisions
    File.write!(Path.join(c.root, page["path"]), "version two")
    assert {:ok, _} = run(c.id, "export_file", page)
    assert File.read!(page["destination"]) == "version two"
    File.write!(page["destination"], "manual edit")
    assert {:error, :export_conflict} = run(c.id, "export_file", page)
    assert File.read!(page["destination"]) == "manual edit"

    other = %{page | "destination" => Path.join(c.outputs, "demo2/index.html")}
    assert {:error, :denied} = run(c.id, "export_file", other, :deny)

    assert {:error, :denied} =
             run(c.id, "export_file", %{page | "path" => "other/index.html"}, :deny)

    assert {:error, :denied} =
             run(
               c.id,
               "bash",
               %{"command" => "cp site/index.html '#{page["destination"]}' && touch unexpected"},
               :deny
             )

    refute File.exists?(Path.join(c.root, "unexpected"))
    assert :ok = Norn.approvals(c.id, :reset)
    assert {:error, :eexist} = run(c.id, "export_file", page, :allow)
    assert File.read!(page["destination"]) == "manual edit"
  end

  test "always means exact, grants are live only and never apply to arbitrary shell", c do
    page = file(c, "index.html")
    assert {:ok, _} = run(c.id, "export_file", page, :always)
    assert {:ok, _} = run(c.id, "export_file", page)
    assert {:error, :denied} = run(c.id, "export_file", file(c, "icon.svg"), :deny)

    assert {:ok, _} = run(c.id, "export_file", file(c, "icon.svg"), :grant)
    assert {:error, :denied} = run(start(c.opts), "export_file", page, :deny)
    {:ok, ref} = Norn.invoke(c.id, "bash", %{"command" => "echo hello > /dev/null"})
    assert_receive {:norn, _, ^ref, {:approval, key, _, _}}, 1000
    assert Norn.info(c.id).approval.grant == nil
    assert {:error, _} = Norn.decide(c.id, key, :grant)
    assert :ok = Norn.decide(c.id, key, :deny)
    assert_receive {:norn, _, ^ref, {:finished, {:error, :denied}}}
  end

  test "traversal, aliases, malformed preview input and missing grants fail closed", c do
    File.ln_s!("index.html", Path.join(c.root, "site/link.html"))
    File.ln_s!(c.root, Path.join(c.outputs, "link"))

    for path <- [
          "../index.html",
          "/tmp/index.html",
          ".private/page.html",
          "site/link.html",
          "https://host/page.html",
          "site/.env.html"
        ] do
      assert {:error, _} = run(c.id, "preview_page", %{"path" => path})
    end

    args = %{"path" => "site/index.html"}

    assert {:error, :invalid_preview} =
             run(c.id, "preview_page", Map.put(args, "keys", ["rm file"]))

    assert {:error, :invalid_arguments} =
             Norn.invoke(c.id, "preview_page", Map.put(args, "delay_ms", 8001))

    assert {:error, :invalid_arguments} =
             Norn.invoke(c.id, "preview_page", Map.put(args, "out", "/tmp/a"))

    for dest <- [
          "index.html",
          "link/index.html",
          "demo/../index.html",
          ".hidden/index.html",
          "demo/other.html"
        ] do
      assert {:error, :invalid_export} =
               run(c.id, "export_file", Map.put(args, "destination", Path.join(c.outputs, dest)))
    end

    id = start(Keyword.put(c.opts, :policy, %{"read_file" => :deny}))
    assert {:error, :denied} = run(id, "preview_page", args)
    assert {:error, :denied} = run(id, "export_file", file(c, "index.html"))

    for mode <- ["read", "chat"] do
      info = Norn.info(start(Keyword.put(c.opts, :mode, mode)))
      refute Enum.any?(~w(export_file preview_page view_image), &(&1 in info.tools))
    end
  end

  test "rechecks destination during approval and disallows folder grants under Ask", c do
    page = file(c, "index.html")
    {:ok, ref} = Norn.invoke(c.id, "export_file", page)
    assert_receive {:norn, _, ^ref, {:approval, key, _, _}}, 1000
    assert %{kind: "export"} = Norn.info(c.id).approval.grant
    File.ln_s!(c.root, Path.join(c.outputs, "demo"))
    assert :ok = Norn.decide(c.id, key, :allow)
    assert_receive {:norn, _, ^ref, {:finished, {:error, :symlink}}}, 1000
    refute File.exists?(Path.join(c.root, "index.html"))
    assert :ok = Norn.approvals(c.id, :ask)
    {:ok, ref} = Norn.invoke(c.id, "preview_page", %{"path" => "site/index.html"})
    assert_receive {:norn, _, ^ref, {:approval, key, _, _}}, 1000
    assert Norn.info(c.id).approval.grant == nil
    assert {:error, _} = Norn.decide(c.id, key, :grant)
    assert :ok = Norn.decide(c.id, key, :deny)
  end

  defp see(id, name, args, decision \\ nil) do
    assert {:ok, ref} = Norn.submit(id, JSON.encode!([name, args]))
    assert {:ok, "Rendered " <> _} = finish(id, ref, decision)
    assert_receive {:image, "data:image/jpeg;base64," <> bytes}
    assert <<255, 216, 255, _::binary>> = Base.decode64!(bytes)
    bytes
  end

  @tag :bubblewrap
  test "offline Chromium uses local assets, fragment, keyboard, mobile viewport and theme without retaining pixels",
       c do
    File.write!(Path.join(c.root, "site/index.html"), """
    <body style="background:red"><script src="app.js"></script></body>
    """)

    File.write!(Path.join(c.root, "site/app.js"), """
    addEventListener("keydown", e => {
      if (e.code === "Space" && location.hash === "#demo" && innerWidth === 390 && innerHeight === 844 &&
          matchMedia("(prefers-color-scheme: dark)").matches) document.body.style.background = "blue"
    })
    """)

    args = %{
      "path" => "site/index.html",
      "width" => 390,
      "height" => 844,
      "theme" => "dark",
      "fragment" => "demo"
    }

    red = see(c.id, "preview_page", args, :grant)
    blue = see(c.id, "preview_page", Map.put(args, "keys", ["Space"]))
    refute red == blue
    icon = see(c.id, "view_image", %{"path" => "site/icon.svg", "width" => 32, "height" => 32})
    refute icon == blue
    assert %{remembered: %{"preview" => 1}, history: history} = Norn.info(c.id)
    refute Enum.any?(history, &Map.has_key?(&1, :image))
    {:ok, events} = Norn.Journal.events(c.opts[:store], c.id)
    refute JSON.encode!(events) =~ "data:image/"
    assert {:error, :denied} = run(c.id, "preview_page", Map.put(args, "root", "."), :deny)
  end

  @tag :bubblewrap
  test "a page can initialize WebGL using Chromium's bundled software renderer", c do
    if File.regular?("/usr/lib/chromium/libvk_swiftshader.so") do
      path = Path.join(c.root, "site/index.html")
      args = %{"path" => "site/index.html", "width" => 160, "height" => 90}
      File.write!(path, "<body style='background:green'></body>")
      control = see(c.id, "preview_page", args, :grant)

      File.write!(path, """
      <body style="background:red"><script>
      if (["webgl","webgl2"].every(kind => document.createElement("canvas").getContext(kind)))
        document.body.style.background = "green";
      </script></body>
      """)

      assert see(c.id, "preview_page", args) == control
    end
  end

  @tag :bubblewrap
  test "multi-step runs send visual results only on the next inference", c do
    id = start(Keyword.put(c.opts, :model, {Iterating, owner: self()}))
    {:ok, ref} = Norn.submit(id, "inspect the icon and list files")
    assert {:ok, "done"} = finish(id, ref, :allow)
    assert_received {:images, []}
    assert_received {:images, ["view_image"]}
    assert_received {:images, []}
    assert :ok = Norn.checkpoint(id, Path.join(c.tmp_dir, "saved.json"))
    refute File.read!(Path.join(c.tmp_dir, "saved.json")) =~ "data:image/"
  end

  # Anonymized offline workload. Twelve browser captures, two icon renders
  # and fourteen text conversions originally required 28 confirmations.
  # Keep real waits and varying input sequences. No game files or live model.
  @tag :bubblewrap
  @tag timeout: 150_000
  test "representative visual workflow needs four decisions, including external import and launch",
       c do
    id = c.id
    page = file(c, "demo.html")
    icon = file(c, "icon.svg")
    vendor = Path.join(c.tmp_dir, "vendor.js")
    File.write!(vendor, "document.body.style.background = '#0099aa';")
    assert {:ok, _} = run(id, "bash", %{"command" => "ls -la '#{c.outputs}'"})
    assert {:ok, _} = run(id, "bash", %{"command" => "cp '#{vendor}' vendor.js"}, :allow)

    assert {:ok, _} =
             run(id, "create_file", %{
               "path" => page["path"],
               "content" => "<body>first<script src='../vendor.js'></script></body>"
             })

    assert {:ok, _} = run(id, "export_file", page, :grant)
    base = %{"path" => page["path"], "root" => ".", "fragment" => "seed=1"}

    see(
      id,
      "preview_page",
      Map.merge(base, %{"keys" => ~w(Space ArrowLeft), "delay_ms" => 600}),
      :grant
    )

    edits = [%{"old" => "first", "new" => "<!--" <> String.duplicate("x", 38_800) <> "-->second"}]
    assert {:ok, _} = run(id, "apply_patch", %{"path" => page["path"], "edits" => edits})
    assert {:ok, _} = run(id, "export_file", page)

    moves = ~w(Space ArrowLeft ArrowUp Space ArrowRight)

    for {keys, wait, extra} <- [
          {Enum.take(moves, 4), 3000, %{}},
          {[], 500, %{}},
          {moves, 3000, %{}},
          {moves, 8000, %{}},
          {[], 600, %{"width" => 390, "height" => 844}},
          {moves, 3000, %{"theme" => "light"}},
          {~w(Space ArrowUp Escape), 600, %{}},
          {~w(Space Escape q), 1500, %{}},
          {List.duplicate("Space", 9), 500, %{}},
          {List.duplicate("Space", 10), 750, %{}},
          {~w(Space ArrowLeft ArrowLeft ArrowLeft Space Space ArrowUp ArrowRight ArrowRight ArrowRight ArrowRight Space ArrowUp ArrowRight ArrowRight ArrowRight Space),
           120, %{}}
        ] do
      args = Map.merge(base, extra) |> Map.merge(%{"keys" => keys, "delay_ms" => wait})
      see(id, "preview_page", args)
    end

    for size <- [256, 32] do
      see(id, "view_image", %{"path" => icon["path"], "width" => size, "height" => size})
    end

    assert {:ok, _} = run(id, "export_file", icon)
    assert {:error, :denied} = run(id, "bash", %{"command" => "desktop-launch demo"}, :deny)
    {:ok, events} = Norn.Journal.events(c.opts[:store], id)
    asks = for %{"type" => "approval_requested", "scope" => scope} <- events, do: scope
    assert asks == ["host", "file_export", "local_preview", "host"]

    assert Enum.count(
             events,
             &(&1["type"] == "tool_started" and &1["name"] in ~w(preview_page view_image))
           ) == 14

    refute JSON.encode!(events) =~ "data:image/"
  end

  test "Codex receives an image item only when a tool actually supplied one" do
    result = %{content: "preview", image: "data:image/jpeg;base64,abc"}

    assert [%{type: "inputText"}, %{type: "inputImage", imageUrl: url}] =
             Norn.Agents.Codex.tool_content(result)

    assert url == result.image
    assert [%{type: "inputText"}] = Norn.Agents.Codex.tool_content(Map.delete(result, :image))
  end
end
