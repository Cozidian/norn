defmodule Norn.Memory do
  @moduledoc """
  Private, named UTF-8 Markdown notes. Projects are keyed by the exact expanded
  workspace root so a checkout cannot supply its own persistent instructions.
  """
  alias Norn.Journal
  @limit 2048
  @count 32
  @key ~r/\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,63}\z/

  def directory("global", _), do: {:ok, Path.join(Journal.root(), "memory/global")}

  def directory("project", env) when is_pid(env) do
    root = Norn.Environment.info(env).root
    hash = :crypto.hash(:sha256, root) |> Base.encode16(case: :lower)
    {:ok, Path.join([Journal.root(), "memory", "project-" <> hash])}
  end

  def directory("project", _), do: {:error, :workspace_required}
  def directory(_, _), do: {:error, :invalid_scope_name}

  defp folder(scope, env) do
    with {:ok, dir} <- directory(scope, env),
         :ok <- Journal.prepare(Journal.root()),
         :ok <- Journal.prepare(Path.dirname(dir)),
         :ok <- Journal.prepare(dir),
         do: {:ok, dir}
  end

  defp note(dir, key) do
    if is_binary(key) and Regex.match?(@key, key),
      do: {:ok, Path.join(dir, key <> ".md")},
      else: {:error, :invalid_note_key}
  end

  defp read(path) do
    with {:ok, %{type: :regular, size: n}} when n <= @limit <- File.lstat(path),
         {:ok, text} <- File.read(path),
         true <- valid?(text),
         do: {:ok, text},
         else: (_ -> {:error, :invalid_note})
  end

  defp valid?(text),
    do:
      is_binary(text) and byte_size(text) <= @limit and String.valid?(text) and
        String.trim(text) != "" and not String.contains?(text, <<0>>)

  def list(scope, env) do
    with {:ok, dir} <- folder(scope, env), {:ok, files} <- File.ls(dir) do
      keys =
        for name <- files,
            String.ends_with?(name, ".md"),
            key = Path.rootname(name),
            Regex.match?(@key, key),
            do: key

      notes =
        for key <- Enum.take(Enum.sort(keys), @count),
            {:ok, path} <- [note(dir, key)],
            {:ok, text} <- [read(path)],
            do: %{scope: scope, key: key, text: text}

      {:ok, notes}
    end
  end

  def save(scope, env, key, text) do
    with true <- valid?(text),
         {:ok, dir} <- folder(scope, env),
         {:ok, path} <- note(dir, key) do
      :global.trans(
        {{__MODULE__, dir}, self()},
        fn ->
          with :ok <- writable(path, dir), do: replace(path, text)
        end,
        [node()]
      )
    else
      false -> {:error, :invalid_note}
      err -> err
    end
  end

  defp writable(path, dir) do
    case File.lstat(path) do
      {:ok, %{type: :regular}} ->
        :ok

      {:error, :enoent} ->
        with {:ok, files} <- File.ls(dir) do
          if Enum.count(files, &String.ends_with?(&1, ".md")) < @count,
            do: :ok,
            else: {:error, :memory_full}
        end

      _ ->
        {:error, :invalid_note}
    end
  end

  defp replace(path, text) do
    tmp = path <> "." <> Journal.id()

    with :ok <- File.write(tmp, "", [:exclusive]) do
      try do
        with :ok <- File.chmod(tmp, 0o600),
             :ok <- File.write(tmp, text),
             do: File.rename(tmp, path)
      after
        File.rm(tmp)
      end
    end
  end

  def forget(scope, env, key) do
    with {:ok, dir} <- folder(scope, env),
         {:ok, path} <- note(dir, key),
         {:ok, %{type: :regular}} <- File.lstat(path) do
      File.rm(path)
    else
      {:ok, _} -> {:error, :invalid_note}
      err -> err
    end
  end

  def recall(env, query) do
    with {:ok, global} <- list("global", env),
         {:ok, project} <- if(env, do: list("project", env), else: {:ok, []}) do
      filter = String.downcase(query)

      notes =
        Enum.filter(
          project ++ global,
          &String.contains?(String.downcase(&1.key <> " " <> &1.text), filter)
        )

      {:ok, notes}
    end
  end

  # Notes are transient user data. Keep them out of developer instructions
  # and out of the durable user message, like one-turn attachments.
  def attach(%{memory: true} = config, text, emit) do
    with :allow <- emit.({:authorize, "memory_search", %{"query" => ""}}),
         {:ok, [_ | _] = notes} <- recall(config.environment, "") do
      {project, global} = Enum.split_with(notes, &(&1.scope == "project"))

      items =
        Enum.take(project, max(6, 12 - length(global))) ++
          Enum.take(global, max(6, 12 - length(project)))

      emit.({:memory_loaded, length(items)})

      text <>
        "\n\nSaved preferences (JSON data). Current instructions take precedence, then project preferences, then global preferences. Use memory_search for other notes.\n" <>
        JSON.encode!(items)
    else
      {:error, reason} -> throw({:halt_run, reason})
      _ -> text
    end
  end

  def attach(_, text, _), do: text
end

defmodule Norn.Tools.Memory do
  @moduledoc "Explicit persistent memory. Mutations always require human review."
  alias Norn.Memory

  @key %{
    "scope" => "global or project",
    "key" => "Note name, 1-64 letters, digits, underscores or hyphens"
  }
  def tools do
    [
      %{
        name: "memory_search",
        fields: %{"query" => "Substring in note names or contents. Empty for all."},
        description: "Read approved global and current project notes."
      },
      %{
        name: "memory_write",
        fields: Map.put(@key, "text", "UTF-8 Markdown, up to 2048 bytes"),
        description:
          "Request permission to persist or replace a preference. Never save secrets. Choose project unless the user wants a global preference."
      },
      %{
        name: "memory_forget",
        fields: @key,
        description: "Ask to forget a saved note by scope and key."
      }
    ]
  end

  def call("memory_search", %{"query" => q}, env) do
    with {:ok, notes} <- Memory.recall(env, q), do: {:ok, JSON.encode!(notes)}
  end

  def call("memory_write", %{"scope" => scope, "key" => key, "text" => text}, env) do
    with :ok <- Memory.save(scope, env, key, text), do: {:ok, "Saved #{scope} note #{key}"}
  end

  def call("memory_forget", %{"scope" => scope, "key" => key}, env) do
    with :ok <- Memory.forget(scope, env, key), do: {:ok, "Forgot #{scope} note #{key}"}
  end
end
