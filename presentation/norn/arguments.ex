defmodule Norn.Arguments do
  @moduledoc false
  def parse(args) do
    {opts, rest, bad} =
      OptionParser.parse(args,
        strict: [
          provider: :string,
          model: :string,
          workspace: :string,
          mode: :string,
          memory: :boolean,
          podman: :boolean,
          docker: :boolean,
          container_engine: :string,
          shell: :boolean,
          write: :boolean,
          session: :string,
          run_id: :string,
          name: :string,
          share: :string,
          turn: :integer,
          profile: :string,
          documents: :boolean,
          code: :boolean,
          instructions: :boolean,
          skill: [:string, :keep],
          file: [:string, :keep],
          skills: :boolean,
          project_skills: :boolean,
          host_command: [:string, :keep],
          system: :string,
          mcp: :string,
          policy: :string,
          context_bytes: :integer,
          max_tokens: :integer,
          max_cost: :float,
          max_steps: :integer,
          timeout: :integer,
          idle_timeout: :integer,
          image: :string,
          stream: :boolean,
          plain: :boolean,
          follow: :boolean,
          approve: :boolean,
          auto: :boolean,
          reviewer: :string,
          review_mode: :string,
          review_timeout: :integer,
          delegate: :boolean,
          resume: :string,
          ephemeral: :boolean
        ]
      )

    if bad != [] or Enum.count([:docker, :podman, :container_engine], &opts[&1]) > 1 do
      {:error, :invalid_options}
    else
      flags =
        Map.new(Keyword.drop(opts, [:skill, :file, :host_command]), fn {k, v} ->
          {to_string(k),
           if(k in [:workspace, :mcp, :image, :resume], do: Path.expand(v), else: v)}
        end)

      flags =
        Enum.reduce([:skill, :file, :host_command], flags, fn key, acc ->
          values =
            for value <- Keyword.get_values(opts, key),
                do:
                  if(
                    (key != :file and String.contains?(value, "/")) or
                      (key == :skill and String.ends_with?(value, ".md")),
                    do: Path.expand(value),
                    else: value
                  )

          if values == [], do: acc, else: Map.put(acc, to_string(key), values)
        end)

      flags =
        if flags["project_skills"], do: Map.put(flags, "project_root", File.cwd!()), else: flags

      {:ok, flags, rest}
    end
  end
end
