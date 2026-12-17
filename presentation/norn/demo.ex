defmodule Norn.Demo do
  @moduledoc """
  A disposable four-session runtime for exploring clients offline. Only
  synthetic prompts and a local model. All edits stay in the demo folder.
  """
  alias Norn.{Journal, Tools}

  def open do
    root = Path.join(System.tmp_dir!(), "norn-demo-#{Journal.id()}")

    with :ok <- File.mkdir(root) do
      try do
        File.chmod!(root, 0o700)
        seed(root)
      rescue
        e ->
          close(root)
          reraise e, __STACKTRACE__
      end
    end
  end

  def close(root) when is_binary(root) do
    if Path.dirname(root) == System.tmp_dir!() and
         Regex.match?(~r/\Anorn-demo-n_[a-zA-Z0-9_-]{16}\z/, Path.basename(root)) do
      store = Path.join(root, "sessions")
      for row <- Norn.graph(store: store), do: Norn.close(row.id)
      File.rm_rf!(root)
      :ok
    else
      {:error, :invalid_demo_root}
    end
  end

  # A demo tab can create conversations without accepting any provider,
  # filesystem location or grants from the browser.
  def new(root, anchor, name) do
    store = Path.join(root, "sessions")

    with {:ok, ^store} <- Norn.Directory.store(anchor),
         %{environment: env} when is_pid(env) <- Norn.info(anchor, history: :none) do
      Norn.session([name: name] ++ options(root, env))
    else
      _ -> {:error, :not_found}
    end
  end

  defp seed(root) do
    hearth = Path.join(root, "Hearth")
    File.mkdir!(hearth)
    File.write!(Path.join(hearth, "map.txt"), "North passage\n   ~ ~ ~\nSouth pier\n")
    {:ok, env} = Norn.environment(hearth)

    opts = options(root, env)

    {:ok, field} = Norn.session([name: "Field notes"] ++ opts)
    {:ok, _} = Norn.prompt(field, "Outline a field guide for the coast.")
    {:ok, edit} = Norn.branch(field, name: "Copy edit")
    :ok = Norn.permissions(edit, mode: "read", environment: env, tools: [Tools.Read])
    {:ok, _} = Norn.prompt(edit, "Check the opening paragraph.")
    {:ok, map} = Norn.fork(field, name: "Map study", into: Path.join(root, "Fjord"))
    {:ok, index} = Norn.session(Keyword.merge(opts, name: "Index", mode: "read"))
    {:ok, _} = Norn.prompt(index, "Index the place names.")
    {:ok, _} = Norn.attach(map, history: :none)

    try do
      {:ok, run} = Norn.submit(map, "Add the lighthouse to the map in this copy.")

      receive do
        {:norn, ^map, ^run, {:approval, _, "replace_text", _}} -> :ok
        {:norn, ^map, ^run, {:finished, _}} -> raise "Demo approval was unavailable"
      after
        5000 -> raise "Demo did not start"
      end
    after
      Norn.detach(map)
    end

    {:ok, _} = Norn.enqueue(map, "What should we check in the field?")
    {:ok, _} = Norn.submit(field, "Describe the approach to the harbour.")
    fjord = Norn.info(map, history: :none).environment

    realms = %{
      Norn.Environment.info(env).id => "Hearth",
      Norn.Environment.info(fjord).id => "Fjord"
    }

    {:ok, %{root: root, anchor: field, realms: realms}}
  end

  defp options(root, env) do
    [
      model: __MODULE__.Model,
      store: Path.join(root, "sessions"),
      environment: env,
      managed_environment: true,
      mode: "agent",
      tools: [Tools.Read, Tools.Write, {Tools.Delegate, [model: __MODULE__.Model, skills: false]}],
      skills: false,
      policy: %{"replace_text" => :ask, "create_file" => :ask, "apply_patch" => :ask}
    ]
  end

  defmodule Model do
    @moduledoc false
    @behaviour Norn.Model
    @impl true
    def chat_stream(messages, tools, _opts, emit) do
      reply(List.last(messages), Enum.map(tools, & &1.name), emit)
    end

    defp reply(%{role: :tool, failed: true}, _, _), do: {:ok, "I left the file as it was."}

    defp reply(%{role: :tool, name: "replace_text"}, _, _),
      do: {:ok, "I marked the lighthouse on the map. The original field guide is untouched."}

    defp reply(%{role: :tool, name: "delegate", content: report}, _, emit),
      do: stream("The scout returned with a sighting.\n\n" <> report, emit, 65)

    defp reply(%{role: :tool}, _, _), do: {:ok, "The note is saved in this workspace."}

    defp reply(%{steering: true, content: text}, _, _),
      do: {:ok, "I changed course. Your direction was “#{text}”."}

    defp reply(%{content: text}, tools, emit) do
      case text do
        "Outline a field guide for the coast." ->
          {:ok,
           "Start at the south pier, follow the light through the narrows and end at the sheltered cove."}

        "Check the opening paragraph." ->
          {:ok, "The names match the map. I would keep the short sentence about the tide."}

        "Index the place names." ->
          {:ok, "North passage, South pier and the sheltered cove are indexed."}

        prompt when prompt in ["Describe the approach to the harbour.", "Send a raven"] ->
          if "delegate" in tools do
            {:tools, [%{name: "delegate", arguments: %{"message" => "Scout the harbour."}}]}
          else
            {:ok, "Choose an Agent session in this demo to send a raven."}
          end

        "Scout the harbour." ->
          stream(
            "Just before dawn, a thin gold line breaks over the water. The lighthouse appears first. Keep the beam to port until the south pier comes into view.",
            emit,
            300
          )

        "Add the lighthouse to the map in this copy." ->
          {:tools,
           [
             %{
               name: "replace_text",
               arguments: %{
                 "path" => "map.txt",
                 "old" => "   ~ ~ ~",
                 "new" => "   ~ ✧ ~   Lighthouse"
               }
             }
           ]}

        "What should we check in the field?" ->
          stream("Check the tide at the pier and the line of sight from the narrows.", emit, 90)

        _ ->
          if "create_file" in tools and Regex.match?(~r/^(save|write)\b/i, String.trim(text)) do
            file = "note-#{System.unique_integer([:positive])}.md"
            {:tools, [%{name: "create_file", arguments: %{"path" => file, "content" => text}}]}
          else
            stream(
              "The offline guide heard you. In an Agent session, try “Save a note” for an edit or “Send a raven” for a delegated task.\n\n“#{String.slice(text, 0, 300)}”",
              emit,
              100
            )
          end
      end
    end

    defp stream(text, emit, delay) do
      for [part] <- Regex.scan(~r/\S+\s*/u, text) do
        emit.(part)
        Process.sleep(delay)
      end

      {:ok, text}
    end
  end
end
