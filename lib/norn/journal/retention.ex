defmodule Norn.Journal.Retention do
  @moduledoc """
  Explicit, age-based cleanup of standalone history. Only a clean shutdown
  makes a journal eligible. Service recovery data is never a cleanup target.
  """
  alias Norn.Journal

  @doc false
  def close(store, id) do
    if local?(store), do: Journal.append(store, id, "history_closed", %{})
  end

  @doc false
  def recover(store, id) do
    if local?(store) do
      # Revoke eligibility before a recovered session can start taking work.
      # A CLI continuation uses a fresh ID and never touches the source.
      exclusive(store, id, fn ->
        with :ok <- Journal.repair(store, id),
             do: Journal.append(store, id, "history_reopened", %{})
      end)
    else
      Journal.repair(store, id)
    end
  end

  defp local?(nil), do: false
  defp local?(store), do: Path.expand(store) == Path.expand(Journal.history())

  @doc """
  Preview old, closed histories. Pass true to remove eligible journals.
  Returns IDs and byte counts only. Age is measured in complete 24-hour days.
  """
  def prune(days, apply? \\ false)

  def prune(days, apply?) when is_integer(days) and days > 0 and is_boolean(apply?) do
    dir = Journal.history()
    cutoff = System.system_time(:second) - days * 86_400
    initial = %{applied: apply?, ids: [], bytes: 0, skipped: 0}

    with :ok <- private_dir(Journal.root()),
         :ok <- private_dir(dir),
         {:ok, files} <- File.ls(dir) do
      files
      |> Enum.filter(&Regex.match?(~r/\An_[A-Za-z0-9_-]{16}\.jsonl\z/, &1))
      |> Enum.sort(:desc)
      |> Enum.reduce_while({:ok, initial}, fn file, {:ok, result} ->
        id = Path.rootname(file)

        case visit(dir, id, cutoff, apply?) do
          {:ok, bytes} ->
            {:cont, {:ok, %{result | ids: [id | result.ids], bytes: result.bytes + bytes}}}

          :skip ->
            {:cont, {:ok, %{result | skipped: result.skipped + 1}}}

          {:error, _} = error ->
            {:halt, error}
        end
      end)
    else
      {:error, :enoent} -> {:ok, initial}
      error -> error
    end
  end

  def prune(_, _), do: {:error, :invalid_retention}

  defp private_dir(dir) do
    case File.lstat(dir) do
      {:ok, %{type: :directory, mode: mode}} when Bitwise.band(mode, 0o077) == 0 -> :ok
      {:ok, _} -> {:error, :private_directory_required}
      error -> error
    end
  end

  defp visit(dir, id, cutoff, apply?) do
    file = Path.join(dir, id <> ".jsonl")

    with {:ok, %{mtime: time, size: bytes} = before} when time < cutoff <- snapshot(file),
         {:ok, :closed, ^bytes} <- Journal.reduce(dir, id, :new, &step/2) do
      if apply? do
        case exclusive(dir, id, fn ->
               if snapshot(file) == {:ok, before}, do: File.rm(file), else: :skip
             end) do
          :ok -> {:ok, bytes}
          {:error, :journal_busy} -> :skip
          other -> other
        end
      else
        {:ok, bytes}
      end
    else
      _ -> :skip
    end
  end

  defp snapshot(file) do
    case File.lstat(file, time: :posix) do
      {:ok, %{type: :regular, links: 1, mode: mode} = stat}
      when Bitwise.band(mode, 0o077) == 0 ->
        {:ok, Map.take(stat, [:major_device, :minor_device, :inode, :mtime, :ctime, :size])}

      _ ->
        :skip
    end
  end

  defp step(%{"type" => "opened", "version" => 1, "messages" => messages}, :new)
       when is_list(messages), do: :open

  defp step(_, state) when state in [:new, :invalid], do: :invalid
  defp step(%{"type" => "opened"}, _), do: :invalid
  defp step(%{"type" => "history_closed"}, :open), do: :closed
  defp step(%{"type" => "history_reopened"}, _), do: :open
  defp step(%{"type" => type}, :open) when is_binary(type), do: :open
  defp step(_, _), do: :invalid

  # Both pruners and in-place recovery use this short cross-process lock.
  # If interrupted while holding it, leave the file protected.
  defp exclusive(dir, id, fun) do
    lock = Path.join(dir, "." <> id <> ".lock")

    case File.mkdir(lock) do
      :ok ->
        try do
          fun.()
        after
          File.rmdir(lock)
        end

      {:error, :eexist} ->
        {:error, :journal_busy}

      error ->
        error
    end
  end
end
