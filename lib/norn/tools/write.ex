defmodule Norn.Tools.Write do
  @moduledoc "Create UTF-8 files and replace one exact, unambiguous passage."
  @behaviour Norn.Tool

  @impl true
  def tools do
    [
      %{
        name: "create_file",
        description: "Create a new UTF-8 file. Never overwrites.",
        fields: %{"path" => "Relative file name", "content" => "Complete text"}
      },
      %{
        name: "apply_patch",
        description:
          "Apply one or more exact unique text replacements in order as a single file update.",
        schema: %{
          "type" => "object",
          "properties" => %{
            "path" => %{"type" => "string"},
            "edits" => %{
              "type" => "array",
              "items" => %{
                "type" => "object",
                "properties" => %{"old" => %{"type" => "string"}, "new" => %{"type" => "string"}},
                "required" => ["old", "new"]
              }
            }
          },
          "required" => ["path", "edits"]
        }
      },
      %{
        name: "replace_text",
        description: "Replace exactly one occurrence of text in a file.",
        fields: %{
          "path" => "Relative file name",
          "old" => "Exact unique text to match",
          "new" => "Replacement text"
        }
      }
    ]
  end

  @impl true
  def call(_, _, nil), do: {:error, :no_environment}
  def call(name, args, env), do: Norn.Environment.execute(env, name, args)
end
