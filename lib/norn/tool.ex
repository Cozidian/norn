defmodule Norn.Tool do
  @moduledoc """
  Tools may use required string fields or a JSON schema with string keys.
  Stateful extensions may register as {module, handle} with tools/1 and call/4.
  """
  @type spec :: %{
          required(:name) => String.t(),
          required(:description) => String.t(),
          optional(:fields) => map(),
          optional(:schema) => map()
        }
  @callback tools() :: [spec()]
  @callback call(String.t(), map(), pid() | nil) :: {:ok, String.t()} | {:error, term()}

  def catalog(modules) do
    entries = for mod <- modules, spec <- discover(mod), do: {spec.name, {mod, spec}}
    index = Map.new(entries)

    cond do
      length(entries) != map_size(index) -> {:error, :duplicate_tool}
      Enum.all?(entries, &valid_spec?/1) -> {:ok, index}
      true -> {:error, :invalid_tool}
    end
  rescue
    _ in [UndefinedFunctionError, Protocol.UndefinedError, KeyError, BadMapError] ->
      {:error, :invalid_tool}
  end

  defp valid_spec?({name, {adapter, %{description: description} = spec}}) do
    {module, arity} =
      case adapter do
        {mod, _} -> {mod, 4}
        # These tools acquire a session or run handle immediately before dispatch.
        mod when mod in [Norn.Tools.Family, Norn.Tools.Jobs] -> {mod, 4}
        mod -> {mod, 3}
      end

    is_binary(name) and name != "" and String.valid?(name) and is_binary(description) and
      String.valid?(description) and (is_map(spec[:fields]) or is_map(spec[:schema])) and
      function_exported?(module, :call, arity)
  end

  defp valid_spec?(_), do: false

  def discover({mod, handle}), do: mod.tools(handle)
  def discover(mod), do: mod.tools()

  def validate(catalog, name, args) do
    case Map.fetch(catalog, name) do
      :error ->
        {:error, :unknown_tool}

      {:ok, {_, spec}} ->
        valid =
          case spec do
            %{schema: schema} ->
              matches?(schema, args)

            %{fields: fields} ->
              is_map(args) and map_size(args) == map_size(fields) and
                Enum.all?(fields, fn {k, _} -> is_binary(args[k]) end)
          end

        if valid and arguments?(args), do: :ok, else: {:error, :invalid_arguments}
    end
  rescue
    _ -> {:error, :invalid_arguments}
  end

  @doc false
  def arguments?(data) when is_map(data) and not is_struct(data) do
    Enum.all?(data, fn {key, value} ->
      is_binary(key) and String.valid?(key) and portable?(value)
    end)
  end

  def arguments?(_), do: false
  defp portable?(v) when is_binary(v), do: String.valid?(v)
  defp portable?(v) when is_list(v), do: Enum.all?(v, &portable?/1)
  defp portable?(v) when is_map(v), do: arguments?(v)
  defp portable?(v), do: is_number(v) or is_boolean(v) or is_nil(v)

  def invoke(catalog, env, name, args) do
    with :ok <- validate(catalog, name, args) do
      case Map.fetch!(catalog, name) do
        {{mod, handle}, _} -> mod.call(name, args, env, handle)
        {mod, _} -> mod.call(name, args, env)
      end
    end
  end

  defp matches?(schema, v) do
    (is_nil(schema["enum"]) or v in schema["enum"]) and type?(schema["type"], schema, v)
  end

  defp type?("object", s, v) when is_map(v) do
    props = s["properties"] || %{}

    Enum.all?(s["required"] || [], &Map.has_key?(v, &1)) and
      Enum.all?(v, fn {k, value} ->
        case Map.get(props, k, s["additionalProperties"] || false) do
          true -> true
          false -> false
          sub -> matches?(sub, value)
        end
      end)
  end

  defp type?("array", s, v) when is_list(v), do: Enum.all?(v, &matches?(s["items"] || %{}, &1))
  defp type?("string", _, v), do: is_binary(v)
  defp type?("boolean", _, v), do: is_boolean(v)
  defp type?("integer", s, v), do: is_integer(v) and in_range?(s, v)
  defp type?("number", s, v), do: is_number(v) and in_range?(s, v)
  defp type?("null", _, v), do: is_nil(v)
  defp type?(nil, _, _), do: true
  defp type?(types, s, v) when is_list(types), do: Enum.any?(types, &type?(&1, s, v))
  defp type?(_, _, _), do: false

  defp in_range?(s, v),
    do:
      (is_nil(s["minimum"]) or s["minimum"] <= v) and (is_nil(s["maximum"]) or s["maximum"] >= v)
end
