defmodule Norn.Tools.Documents do
  @moduledoc "Local text extraction from trusted documents. Requires Python 3 and pdftotext for PDF."
  @behaviour Norn.Tool
  @external_resource Path.expand("../../../priv/documents.py", __DIR__)
  @script File.read!(@external_resource)

  @impl true
  def tools,
    do: [
      %{
        name: "read_document",
        description: "Read plain text from DOCX, XLSX, PDF (first 30 pages), or CSV.",
        fields: %{"path" => "File name"}
      },
      %{
        name: "verify_artifact",
        description: "Parse a document and return its SHA256 and byte count.",
        fields: %{"path" => "File name"}
      }
    ]

  @impl true
  def call(_, _, nil), do: {:error, :no_environment}
  def call(name, args, env), do: Norn.Environment.execute(env, name, args)

  def execute(root, op, %{"path" => relative} = args) do
    with {:ok, path} <- Norn.Workspace.resolve(root, relative),
         true <- byte_size(args["content"] || "") <= 262_144,
         python when is_binary(python) <- System.find_executable("python3") do
      port =
        Port.open({:spawn_executable, python}, [
          :binary,
          :exit_status,
          {:line, 1_000_000},
          args: ["-I", "-c", @script],
          env: Norn.Auth.scrub_env()
        ])

      try do
        Port.command(port, [JSON.encode!(%{op: op, path: path, content: args["content"]}), "\n"])

        receive do
          {^port, {:data, {:eol, line}}} ->
            case JSON.decode(line) do
              {:ok, %{"ok" => text}} -> {:ok, text}
              {:ok, %{"error" => error}} -> {:error, error}
              _ -> {:error, :invalid_document}
            end

          {^port, _} ->
            {:error, :document_error}
        after
          15_000 -> {:error, :timeout}
        end
      after
        if Port.info(port), do: Port.close(port)
      end
    else
      nil -> {:error, :python_required}
      false -> {:error, :too_large}
      error -> error
    end
  end
end

defmodule Norn.Tools.CreateDocument do
  @moduledoc "Create a DOCX from text or XLSX from CSV, without overwriting files."
  @behaviour Norn.Tool
  @impl true
  def tools,
    do: [
      %{
        name: "create_document",
        description: "Create a plain DOCX (paragraphs) or XLSX (CSV, literal text cells).",
        fields: %{"path" => "New .docx or .xlsx file", "content" => "Text or CSV"}
      }
    ]

  @impl true
  defdelegate call(name, args, env), to: Norn.Tools.Documents
end
