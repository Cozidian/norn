defmodule Norn.AgentProvider do
  @moduledoc """
  Delegate an entire turn to a managed agent. All requests for Norn tools
  go through the session's invoke callback, including argument validation.
  """
  @callback run([Norn.Model.message()], [Norn.Tool.spec()], keyword(), function(), function()) ::
              {:ok, String.t(), [Norn.Model.message()]} | {:error, term()}
end
