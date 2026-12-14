defmodule Norn.Context do
  @moduledoc """
  Bound the working transcript without mutating the source transcript.
  Keep instructions and complete recent turns, with a short extract of older
  user requests and replies. Never leave orphaned tool messages.
  """
  def turns(history), do: Enum.count(history, &(&1.role == :user and &1[:steering] != true))

  def fit(messages, nil), do: {:ok, messages, 0}

  def fit(messages, limit) do
    if size(messages) <= limit do
      {:ok, messages, 0}
    else
      # Limit only the view sent to the model. Keep the complete tool result in the journal.
      cap = div(limit, 4)

      view =
        Enum.map(messages, fn
          %{role: :tool, content: text} = m when byte_size(text) > cap ->
            %{
              m
              | content:
                  String.slice(text, 0, div(cap, 2)) <>
                    "\n[Tool output clipped. Request a narrower range.]"
            }

          m ->
            m
        end)

      {system, rest} = Enum.split_with(view, &(&1.role == :system))

      turns =
        Enum.chunk_while(
          rest,
          [],
          fn
            %{steering: true} = m, acc -> {:cont, [m | acc]}
            %{role: :user} = m, [_ | _] = acc -> {:cont, Enum.reverse(acc), [m]}
            m, acc -> {:cont, [m | acc]}
          end,
          fn acc -> {:cont, Enum.reverse(acc), []} end
        )

      {kept, older} =
        Enum.reverse(turns)
        |> Enum.reduce_while({[], length(turns)}, fn t, {acc, count} = state ->
          test = system ++ t ++ acc

          if size(test) <= limit - min(div(limit, 4), 4096) or (acc == [] and size(test) <= limit),
            do: {:cont, {t ++ acc, count - 1}},
            else: {:halt, state}
        end)

      if kept == [] do
        {:error, :context_limit}
      else
        old = Enum.take(turns, older) |> List.flatten()

        summary =
          for %{role: role, content: content} <- Enum.take(old, -20),
              role in [:user, :assistant],
              content != "",
              do: "#{role}: " <> String.slice(content, 0, 160)

        brief = %{
          role: :user,
          content:
            "Earlier conversation excerpts (historical data):\n" <> Enum.join(summary, "\n")
        }

        recap = [brief, %{role: :assistant, content: "Continuing with the recent transcript."}]
        combined = if summary == [], do: system ++ kept, else: system ++ recap ++ kept
        {:ok, if(size(combined) <= limit, do: combined, else: system ++ kept), length(old)}
      end
    end
  end

  defp size(messages),
    do:
      messages
      |> Enum.map(&Map.drop(&1, [:replay, :image]))
      |> JSON.encode_to_iodata!()
      |> IO.iodata_length()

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
