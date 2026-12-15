defmodule Norn.Tools.Code do
  @moduledoc "Read-only project search, line ranges and syntax checks."
  @behaviour Norn.Tool
  @line %{"type" => "integer", "minimum" => 1, "maximum" => 1_000_000}
  @impl true
  def tools,
    do: [
      %{
        name: "glob",
        description:
          "Find up to 500 workspace files by relative pattern. * and ? match within one component, ** spans directories.",
        fields: %{"pattern" => "For example **/*.md"}
      },
      %{
        name: "search",
        description:
          "Find literal text in workspace files, skipping likely credentials (up to 100 matches).",
        fields: %{"text" => "Search string"}
      },
      %{
        name: "read_lines",
        description: "Read a numbered range, up to 200 lines.",
        schema: %{
          "type" => "object",
          "properties" => %{
            "path" => %{"type" => "string"},
            "start" => @line,
            "count" => %{"type" => "integer", "minimum" => 1, "maximum" => 200}
          },
          "required" => ["path", "start"],
          "additionalProperties" => false
        }
      },
      %{
        name: "diagnose",
        description: "Check JSON or Elixir syntax without evaluating the file.",
        fields: %{"path" => "Relative path"}
      }
    ]

  @impl true
  def call(_, _, nil), do: {:error, :no_environment}
  def call(name, args, env), do: Norn.Environment.execute(env, name, args)
end
