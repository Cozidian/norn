defmodule Norn.Journal.Reader do
  @moduledoc false
  @chunk 64 * 1024

  # Stop at a stable file size. Advance the cursor only past complete
  # records. The next read will see a partial trailing line again.
  def reduce(file, offset, acc, fun) do
    with {:ok, %{type: :regular, size: size}} <- File.lstat(file),
         {:ok, io} <- File.open(file, [:read, :binary, :raw]) do
      try do
        with true <- boundary?(io, offset, size),
             {:ok, ^offset} <- :file.position(io, offset) do
          read(io, size - offset, [], offset, acc, fun)
        else
          _ -> {:error, :invalid_cursor}
        end
      after
        File.close(io)
      end
    else
      _ -> {:error, :not_found}
    end
  end

  defp boundary?(_, 0, _), do: true

  defp boundary?(io, n, size) when is_integer(n) and n > 0 and n <= size,
    do: :file.pread(io, n - 1, 1) == {:ok, "\n"}

  defp boundary?(_, _, _), do: false

  defp read(_, 0, _, offset, acc, _), do: {:ok, acc, offset}

  defp read(io, remaining, parts, offset, acc, fun) do
    case :file.read(io, min(@chunk, remaining)) do
      {:ok, block} ->
        lines = :binary.split(block, "\n", [:global])

        with {:ok, parts, offset, acc} <- consume(lines, parts, offset, acc, fun) do
          read(io, remaining - byte_size(block), parts, offset, acc, fun)
        end

      _ ->
        {:error, :journal_changed}
    end
  end

  defp consume([""], parts, offset, acc, _), do: {:ok, parts, offset, acc}
  defp consume([tail], parts, offset, acc, _), do: {:ok, [tail | parts], offset, acc}

  defp consume([tail | more], parts, offset, acc, fun) do
    # JSON fields can reference the original binary. Detach each line so
    # retaining one field cannot pin unrelated records in memory.
    line =
      case parts do
        [] -> :binary.copy(tail)
        _ -> IO.iodata_to_binary(Enum.reverse([tail | parts]))
      end

    case JSON.decode(line) do
      {:ok, %{} = event} ->
        consume(more, [], offset + byte_size(line) + 1, fun.(event, acc), fun)

      _ ->
        {:error, :invalid_journal}
    end
  end

  # Check for a complete final line before doing any extra work. If the
  # file changed while finding a torn tail, leave it untouched.
  def repair(file) do
    with {:ok, %{type: :regular, size: size}} when size > 0 <- File.lstat(file),
         {:ok, io} <- File.open(file, [:read, :write, :binary, :raw]) do
      try do
        if boundary?(io, size, size) do
          :ok
        else
          with {:ok, offset} <- last_boundary(io, size),
               {:ok, ^size} <- :file.position(io, :eof),
               {:ok, ^offset} <- :file.position(io, offset) do
            :file.truncate(io)
          else
            {:error, _} = err -> err
            _ -> {:error, :journal_changed}
          end
        end
      after
        File.close(io)
      end
    else
      _ -> {:error, :invalid_journal}
    end
  end

  defp last_boundary(_, 0), do: {:error, :invalid_journal}

  defp last_boundary(io, size) do
    start = max(0, size - @chunk)

    with {:ok, block} <- :file.pread(io, start, size - start) do
      case List.last(:binary.matches(block, "\n")) do
        nil -> last_boundary(io, start)
        {i, 1} -> {:ok, start + i + 1}
      end
    else
      _ -> {:error, :journal_changed}
    end
  end
end
