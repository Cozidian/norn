defmodule Norn.Tools.Artifacts do
  @moduledoc "Typed local previews and bounded text exports for Agent workspaces."
  @behaviour Norn.Tool
  alias Norn.{Access, Approval, Environment, Tools, Workspace}

  @images ~w(.svg .png .jpg .jpeg .webp .gif)
  @pages ~w(.html .htm)
  @formats ~w(.html .htm .css .js .mjs .txt .md .csv .json .svg .xml)
  @keys ~w(Space Enter Tab Escape Backspace ArrowLeft ArrowRight ArrowUp ArrowDown)
  @size %{"type" => "integer", "minimum" => 16, "maximum" => 1920}

  @impl true
  def tools do
    common = %{
      "path" => %{"type" => "string", "description" => "Relative workspace file"},
      "width" => @size,
      "height" => @size
    }

    page =
      Map.merge(common, %{
        "root" => %{
          "type" => "string",
          "description" =>
            "Static asset directory containing path. Defaults to its parent. Use . for workspace-level dependencies."
        },
        "fragment" => %{"type" => "string", "description" => "URL fragment without #"},
        "theme" => %{"type" => "string", "enum" => ["light", "dark"]},
        "keys" => %{
          "type" => "array",
          "items" => %{"type" => "string"},
          "description" => "Up to 32 letters, digits, or " <> Enum.join(@keys, ", ")
        },
        "delay_ms" => %{"type" => "integer", "minimum" => 0, "maximum" => 8000}
      })

    [
      %{
        name: "preview_page",
        description:
          "Visually test a local workspace HTML page in offline, disposable Chromium. Sends a screenshot directly. Use this for each visual check before export, including keyboard, theme and viewport tests. No shell, temporary image files or base64 needed.",
        schema: schema(page)
      },
      %{
        name: "view_image",
        description:
          "Inspect a workspace PNG, JPEG, GIF, WebP or SVG directly at a chosen size. Returns a rendered image, no shell conversion needed.",
        schema: schema(common)
      },
      %{
        name: "export_file",
        description:
          "Copy a workspace text or web artifact to a project folder under a configured output root. Creates folders. Only updates unchanged exports from this session. Prefer after local previews.",
        fields: %{
          "path" => "Workspace relative source",
          "destination" => "Absolute or ~/ output filename with the same basename"
        }
      }
    ]
  end

  defp schema(properties),
    do: %{
      "type" => "object",
      "properties" => properties,
      "required" => ["path"],
      "additionalProperties" => false
    }

  # Invocation without a bound plan is never an alternate way to run a tool.
  @impl true
  def call(_, _, _), do: {:error, :plan_required}

  def plan(config, name, args) do
    if match?({__MODULE__, _}, config.catalog[name]) do
      with "agent" <- config.mode,
           {Tools.Read, _} <- config.catalog["read_file"],
           %{backend: :local, root: root} <- Environment.info(config.environment),
           true <- Access.action(config, name) != :deny do
        case name do
          "export_file" -> export(config, root, args["path"], args["destination"])
          _ -> preview(root, name, args)
        end
      else
        _ -> {:error, :denied}
      end
    end
  end

  # A single literal cp can use the identical native implementation. The
  # destination is never handed to Bash after a folder grant.
  def copy([{:start, ["cp", src, dst]}], config) when is_binary(src) do
    dst =
      case dst do
        {:home, suffix} -> "~/" <> suffix
        "/" <> _ = path -> path
        _ -> nil
      end

    if is_binary(dst) and not String.starts_with?(src, "-") and
         match?({__MODULE__, _}, config.catalog["export_file"]) and
         Access.action(config, "export_file") == :auto do
      case plan(config, "export_file", %{"path" => src, "destination" => dst}) do
        {:export, _, _} = plan -> plan
        _ -> nil
      end
    end
  end

  def copy(_, _), do: nil

  defp preview(root, name, args) do
    path = args["path"]
    page = name == "preview_page"
    dir = Map.get(args, "root", Path.dirname(path))
    keys = Map.get(args, "keys", [])
    fragment = Map.get(args, "fragment", "")

    with true <- Approval.ordinary?(path) and Approval.ordinary?(dir),
         true <- Path.extname(String.downcase(path)) in if(page, do: @pages, else: @images),
         true <- byte_size(fragment) <= 512 and length(keys) <= 32,
         true <- Enum.all?(keys, &(&1 in @keys or Regex.match?(~r/\A[a-zA-Z0-9]\z/, &1))),
         {:ok, _} <- Workspace.resolve(root, dir),
         {:ok, file} <- Workspace.resolve(root, path),
         dir = Path.expand(Path.join(root, dir)),
         true <- String.starts_with?(Path.expand(file), dir <> "/"),
         {:ok, %{type: :regular}} <- File.lstat(file) do
      spec = %{
        path: Path.relative_to(Path.expand(file), dir),
        page: page,
        keys: keys,
        fragment: fragment,
        width: Map.get(args, "width", if(page, do: 1024, else: 640)),
        height: Map.get(args, "height", if(page, do: 768, else: 640)),
        theme: Map.get(args, "theme", "light"),
        delay: Map.get(args, "delay_ms", 300)
      }

      {:preview, dir, spec}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_preview}
    end
  end

  defp export(config, root, path, dest) do
    with {Tools.Write, _} <- config.catalog["create_file"],
         true <- Approval.ordinary?(path) and Path.extname(path) in @formats,
         true <- String.starts_with?(dest, ["/", "~/"]) and ".." not in Path.split(dest),
         true <- not String.contains?(dest, <<0>>) and not String.ends_with?(dest, "/"),
         dst = Path.expand(dest),
         true <- Path.basename(path) == Path.basename(dst),
         true <- Approval.ordinary?(Path.relative_to(dst, "/")),
         false <- String.starts_with?(dst, root <> "/"),
         true <-
           Enum.any?(config.inspection["directory_roots"], fn base ->
             String.starts_with?(Path.dirname(dst), base <> "/") and File.dir?(base)
           end),
         {:ok, _} <- Workspace.resolve(root, path),
         {:ok, _} <- Workspace.resolve("/", Path.relative_to(dst, "/")) do
      {:export, Path.expand(Path.join(root, path)), dst}
    else
      _ -> {:error, :invalid_export}
    end
  end

  def execute(root, {:export, src, dst}, expected) do
    path = Path.relative_to(dst, "/")

    with {:ok, _} <- Workspace.resolve("/", Path.relative_to(root, "/")),
         {:ok, data} <-
           Workspace.execute(root, "read_file", %{"path" => Path.relative_to(src, root)}),
         {:ok, previous} <- previous(path, expected),
         :ok <- Workspace.patch("/", path, previous, data) do
      {:exported, "Exported #{dst}", :crypto.hash(:sha256, data)}
    end
  end

  defp previous(_path, nil), do: {:ok, :missing}

  defp previous(path, expected) do
    with {:ok, bytes} <- Workspace.execute("/", "read_file", %{"path" => path}),
         ^expected <- :crypto.hash(:sha256, bytes) do
      {:ok, {:ok, bytes}}
    else
      _ -> {:error, :export_conflict}
    end
  end
end
