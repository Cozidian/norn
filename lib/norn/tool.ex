defmodule Norn.Tool do
  @moduledoc """
  A trusted extension exposes one or more named tools to the model.
  Every declared field is a required string. Tools receive the session's
  environment handle, or nil in a session without a workspace.
  """
  @type spec :: %{name: String.t(), description: String.t(), fields: %{String.t() => String.t()}}
  @callback tools() :: [spec()]
  @callback call(String.t(), map(), pid() | nil) :: {:ok, String.t()} | {:error, term()}

  @doc false
  def catalog(modules) do
    entries = for module <- modules, spec <- module.tools(), do: {spec.name, {module, spec}}
    index = Map.new(entries)
    if length(entries) == map_size(index), do: {:ok, index}, else: {:error, :duplicate_tool}
  end

  @doc false
  def invoke(catalog, env, name, args) do
    case Map.fetch(catalog, name) do
      :error ->
        {:error, :unknown_tool}

      {:ok, {mod, spec}} ->
        if map_size(args) == map_size(spec.fields) and
             Enum.all?(spec.fields, fn {key, _} -> is_binary(args[key]) end) do
          mod.call(name, args, env)
        else
          {:error, :invalid_arguments}
        end
    end
  end
end
