defmodule Norn.Tools.Family do
  @moduledoc "The parent sees direct children only. No automatic inference, file import or merge."
  def tools do
    [
      %{
        name: "list_environments",
        fields: %{},
        description: "List this session's direct workspace copies and their status."
      },
      %{
        name: "create_environment",
        fields: %{"name" => "Short name, letters, digits, hyphens or underscores"},
        description:
          "Ask to create a separate workspace copy and idle child conversation. No task runs automatically. No transcript is copied."
      },
      %{
        name: "environment_diff",
        fields: %{"id" => "Direct child session ID"},
        description:
          "Inspect a bounded text preview of changes in one direct child workspace. Only the user can merge."
      }
    ]
  end

  # Bind each invocation to the actual caller, even after a branch or recovery.
  def bind(config, id) do
    catalog =
      Map.new(config.catalog, fn
        {name, {__MODULE__, spec}} -> {name, {{__MODULE__, id}, spec}}
        item -> item
      end)

    %{config | catalog: catalog}
  end

  def describe(parent) do
    for id <- Norn.children(parent),
        %{environment: env} = info <- [Norn.info(id, history: :none)],
        is_pid(env) do
      status =
        cond do
          info.approval -> "approval"
          info.active -> "running"
          match?({:error, _}, info.last) -> "failed"
          info.last -> "completed"
          true -> "idle"
        end

      %{id: id, name: info.name, status: status, backend: Norn.Environment.info(env).backend}
    end
  end

  def call("list_environments", _, _, parent), do: {:ok, JSON.encode!(describe(parent))}

  def call("create_environment", %{"name" => name}, _, parent) do
    cond do
      not Regex.match?(~r/\A[A-Za-z0-9_-]{1,48}\z/, name) ->
        {:error, :invalid_name}

      length(Norn.children(parent)) >= 8 ->
        {:error, :child_limit}

      true ->
        path = destination(name)

        with {:ok, id} <- Norn.fork(parent, into: path, name: name, context: :empty) do
          {:ok, JSON.encode!(%{id: id, name: name, status: "idle"})}
        end
    end
  end

  def call("environment_diff", %{"id" => id}, _, parent) do
    if id in Norn.children(parent) do
      with {:ok, rows} <- Norn.diff(id) do
        {:ok, JSON.encode!(%{changes: Enum.take(rows, 20), total: length(rows)})}
      end
    else
      {:error, :not_a_child}
    end
  end

  def destination(name), do: Path.join(System.tmp_dir!(), "norn-#{name}-#{Norn.Journal.id()}")
end
