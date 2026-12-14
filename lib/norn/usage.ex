defmodule Norn.Usage do
  @moduledoc false
  def new, do: %{reports: 0, totals: %{}, coverage: %{}, limits: %{}}

  def add(acc, report) do
    fields = [:input_tokens, :output_tokens, :total_tokens, :cost_usd]
    measured = for {k, v} <- Map.take(report, fields), is_number(v), v >= 0, into: %{}, do: {k, v}
    totals = Map.merge(acc.totals, measured, fn _, a, b -> a + b end)

    counts =
      Enum.reduce(Map.keys(measured), acc.coverage, &Map.update(&2, &1, 1, fn n -> n + 1 end))

    %{
      reports: acc.reports + 1,
      totals: totals,
      coverage: counts,
      limits: Map.merge(acc.limits, Map.get(report, :limits, %{}))
    }
  end
end
