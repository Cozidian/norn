defmodule Norn.Context do
  @moduledoc """
  Bound the working transcript without mutating the source transcript.
  Keep instructions and complete recent turns, with a short extract of older
  user requests and replies. Never leave orphaned tool messages.
  """
  def turns(history), do: Enum.count(history, &(&1.role == :user and &1[:steering] != true))

  @marker "\n[Tool output clipped. Request a narrower range.]"
  @report_fields ~w(bytes limit omitted clipped recap)a

  def fit(messages, limit) do
    with {:ok, view, report} <- project(messages, limit), do: {:ok, view, report.omitted}
  end

  @doc """
  Project a portable model transcript and report its encoded JSON byte count.
  Images, provider replay blocks and tool definitions are separate inputs.
  """
  def project([], limit) when is_integer(limit) and limit < 2, do: {:error, :context_limit}

  def project(messages, limit) do
    case measure(messages, limit, 1) do
      :overflow -> compact(messages, limit)
      n -> result(messages, max(n, 2), limit, 0, 0, false)
    end
  end

  @doc false
  def decode(nil), do: nil

  def decode(data) do
    for k <- @report_fields, into: %{}, do: {k, data[Atom.to_string(k)]}
  end

  defp result(messages, bytes, limit, omitted, clipped, recap),
    do:
      {:ok, messages,
       %{bytes: bytes, limit: limit, omitted: omitted, clipped: clipped, recap: recap}}

  # Each message pays for one comma. One additional byte accounts for
  # the two array brackets and the missing last comma in a nonempty list.
  defp cost(message), do: 1 + encoded(Map.drop(message, [:replay, :image]))
  defp encoded(data), do: IO.iodata_length(JSON.encode_to_iodata!(data))

  defp measure(messages, cap, start \\ 0) do
    Enum.reduce_while(messages, start, fn m, n ->
      if cap && byte_size(m.content) > cap - n do
        {:halt, :overflow}
      else
        total = n + cost(m)
        if cap && total > cap, do: {:halt, :overflow}, else: {:cont, total}
      end
    end)
  end

  defp compact(messages, limit) do
    {system, rest} = Enum.split_with(messages, &(&1.role == :system))

    turns =
      Enum.chunk_while(
        rest,
        [],
        fn
          %{steering: true} = m, acc -> {:cont, [m | acc]}
          %{role: :user} = m, [_ | _] = acc -> {:cont, Enum.reverse(acc), [m]}
          m, acc -> {:cont, [m | acc]}
        end,
        fn
          [] -> {:cont, []}
          acc -> {:cont, Enum.reverse(acc), []}
        end
      )
      |> Enum.reverse()

    with used when is_integer(used) <- measure(system, limit, 1),
         [latest | older] <- turns,
         {:ok, kept, bytes, clipped} <- fit_turn(latest, limit - used) do
      retain(older, system, kept, used + bytes, clipped, limit)
    else
      _ -> {:error, :context_limit}
    end
  end

  defp retain([], system, kept, used, clipped, limit),
    do: result(system ++ kept, used, limit, 0, clipped, false)

  defp retain([turn | rest] = older, system, kept, used, clipped, limit) do
    reserve = if rest == [], do: 0, else: min(div(limit, 4), 4096)

    case fit_turn(turn, limit - used - reserve) do
      {:ok, view, bytes, count} ->
        retain(rest, system, view ++ kept, used + bytes, clipped + count, limit)

      :overflow ->
        omitted = Enum.sum_by(older, &length/1)
        {brief, size} = recap(older, limit - used)
        result(system ++ brief ++ kept, used + size, limit, omitted, clipped, brief != [])
    end
  end

  defp fit_turn(_, cap) when cap <= 0, do: :overflow

  defp fit_turn(turn, cap) do
    case measure(turn, cap) do
      :overflow -> shrink_tools(turn, cap)
      n -> {:ok, turn, n, 0}
    end
  end

  # Preserve every request, call ID, correction and result envelope. Small
  # results give their unused share to the remaining, larger results.
  defp shrink_tools(turn, cap) do
    base =
      Enum.map(turn, fn
        %{role: :tool} = m -> %{m | content: ""}
        m -> m
      end)

    tools = for {%{role: :tool, content: text}, i} <- Enum.with_index(turn), do: {i, text}

    with n when is_integer(n) <- measure(base, cap),
         {:ok, changes, remaining} <-
           allocate(
             Enum.sort_by(tools, fn {_, t} -> byte_size(t) end),
             length(tools),
             cap - n,
             %{}
           ) do
      view = Enum.with_index(turn, fn m, i -> %{m | content: Map.get(changes, i, m.content)} end)
      {:ok, view, cap - remaining, map_size(changes)}
    end
  end

  defp allocate([], _, left, changes), do: {:ok, changes, left}

  defp allocate([{i, text} | rest], count, left, changes) do
    share = div(left, count)
    needed = if byte_size(text) <= share, do: encoded(text) - 2, else: :overflow

    cond do
      is_integer(needed) and needed <= share ->
        allocate(rest, count - 1, left - needed, changes)

      share >= encoded(@marker) - 2 ->
        budget = share - (encoded(@marker) - 2)
        clipped = prefix(text, min(byte_size(text), budget), budget) <> @marker
        allocate(rest, count - 1, left - (encoded(clipped) - 2), Map.put(changes, i, clipped))

      true ->
        :overflow
    end
  end

  # JSON escaping can turn a single byte into six. Search by source bytes,
  # trimming only an incomplete final UTF-8 sequence at a candidate boundary.
  defp prefix(text, high, budget) do
    candidate = binary_part(text, 0, high) |> String.replace_invalid("")
    if encoded(candidate) - 2 <= budget, do: candidate, else: search(text, 0, high - 1, budget)
  end

  defp search(text, n, n, _), do: binary_part(text, 0, n) |> String.replace_invalid("")

  defp search(text, low, high, budget) do
    middle = div(low + high + 1, 2)
    candidate = binary_part(text, 0, middle) |> String.replace_invalid("")

    if encoded(candidate) - 2 <= budget,
      do: search(text, middle, high, budget),
      else: search(text, low, middle - 1, budget)
  end

  defp recap(_, space) when space < 160, do: {[], 0}

  defp recap(older, space) do
    header = "Earlier conversation excerpts (historical data):\n"
    reply = %{role: :assistant, content: "Continuing with the recent transcript."}
    base = cost(%{role: :user, content: header}) + cost(reply)

    {lines, bytes} =
      older
      |> Stream.flat_map(&Enum.reverse/1)
      |> Stream.filter(&(&1.role in [:assistant, :user] and &1.content != ""))
      |> Stream.take(20)
      |> Enum.reduce_while({[], base}, fn m, {lines, total} = acc ->
        line = "#{m.role}: " <> String.slice(Norn.Journal.dialogue(m), 0, 160) <> "\n"
        n = total + encoded(line) - 2
        if n <= space, do: {:cont, {[line | lines], n}}, else: {:halt, acc}
      end)

    if lines == [],
      do: {[], 0},
      else: {[%{role: :user, content: header <> IO.iodata_to_binary(lines)}, reply], bytes}
  end

  def budget(usage, limits) do
    Enum.reduce_while([{:total_tokens, :tokens}, {:cost_usd, :cost}], :ok, fn {field, key}, _ ->
      cond do
        limits[key] == nil ->
          {:cont, :ok}

        Map.get(usage.coverage, field, 0) < usage.reports ->
          {:halt, {:error, {:unreported_usage, key}}}

        Map.get(usage.totals, field, 0) >= limits[key] ->
          {:halt, {:error, {:budget_exhausted, key}}}

        true ->
          {:cont, :ok}
      end
    end)
  end
end
