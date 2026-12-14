defmodule Norn.Usage do
  @moduledoc false
  def new, do: %{reports: 0, totals: %{}, coverage: %{}, limits: %{}}

  @fields [:input_tokens, :output_tokens, :total_tokens, :cost_usd]

  # Only portable measurements and public rate limit fields enter a
  # session. Malformed or absent metrics count as missing coverage.
  def report(data) when is_map(data) do
    case Map.get(data, :limits) do
      values when is_map(values) ->
        limits =
          for {key, value} <- values,
              is_binary(key) and String.valid?(key),
              is_number(value) or (is_binary(value) and String.valid?(value)),
              into: %{},
              do: {key, value}

        Map.put(measurements(data), :limits, limits)

      _ ->
        measurements(data)
    end
  end

  def report(_), do: %{}

  defp measurements(data) do
    for {k, v} <- Map.take(data, @fields), is_number(v), v >= 0, into: %{}, do: {k, v}
  end

  def add(acc, report) do
    measured = measurements(report)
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
