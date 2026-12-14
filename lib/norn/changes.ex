defmodule Norn.Changes do
  @moduledoc """
  Three-way comparisons for live forks. Only explicit paths can be
  fast-forwarded. A conflicting parent edit blocks the entire selection.
  """
  alias Norn.Workspace
  def baseline(root), do: Map.new(Workspace.paths(root), &{&1, hash(read(root, &1))})

  def refresh(base, root, paths),
    do: Enum.reduce(paths, base, fn path, acc -> Map.put(acc, path, hash(read(root, path))) end)

  defp hash(:missing), do: :missing
  defp hash({:ok, bytes}), do: :crypto.hash(:sha256, bytes)
  defp hash(_), do: :unsupported

  defp read(root, path) do
    case Workspace.execute(root, "read_file", %{"path" => path}) do
      {:error, :enoent} -> :missing
      result -> result
    end
  end

  def compare(parent, child, base, paths) do
    available = Enum.uniq(Map.keys(base) ++ Enum.to_list(Workspace.paths(child)))

    if paths == :all or (is_list(paths) and paths != [] and Enum.all?(paths, &(&1 in available))) do
      rows =
        for path <- Enum.sort(if(paths == :all, do: available, else: Enum.uniq(paths))),
            old = Map.get(base, path, :missing),
            right = read(child, path),
            old != hash(right) or old == :unsupported,
            left = read(parent, path),
            right != left or old == :unsupported do
          state =
            cond do
              :unsupported in [old, hash(left), hash(right)] -> :unsupported
              hash(left) != old -> :conflict
              right == :missing -> :deleted
              left == :missing -> :created
              true -> :modified
            end

          %{path: path, state: state, before: left, after: right}
        end

      if paths == :all, do: {:ok, Enum.map(rows, &describe/1)}, else: merge(rows, parent)
    else
      {:error, :invalid_selection}
    end
  end

  defp describe(row) do
    preview =
      case row do
        %{before: {:ok, a}, after: {:ok, b}} ->
          List.myers_difference(
            String.split(a, "\n") |> Enum.take(500),
            String.split(b, "\n") |> Enum.take(500)
          )
          |> Enum.flat_map(fn
            {:eq, _} -> []
            {type, lines} -> for line <- lines, do: if(type == :ins, do: "+", else: "-") <> line
          end)
          |> Enum.join("\n")

        %{after: {:ok, b}} ->
          b

        _ ->
          ""
      end

    Map.put(Map.take(row, [:path, :state]), :preview, String.slice(preview, 0, 2048))
  end

  defp merge(rows, parent) do
    case Enum.find(rows, &(&1.state not in [:created, :modified])) do
      nil ->
        Enum.reduce_while(rows, {:ok, []}, fn %{path: path, before: old, after: {:ok, new}},
                                              {:ok, done} ->
          case Workspace.patch(parent, path, old, new) do
            :ok -> {:cont, {:ok, [path | done]}}
            {:error, reason} -> {:halt, {:error, {:merge_failed, path, reason, done}}}
          end
        end)

      row ->
        {:error, {row.state, row.path}}
    end
  end
end
