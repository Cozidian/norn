defmodule Norn.Model do
  @moduledoc """
  Provider boundary. Return a final answer or one or more tool requests.
  The runtime supplies history in order, including tool results.
  """
  @type call :: %{name: String.t(), arguments: map()}
  @type message :: %{
          required(:role) => :system | :user | :assistant | :tool,
          required(:content) => String.t(),
          optional(:calls) => [call()],
          optional(:name) => String.t()
        }
  @callback chat([message()], [Norn.Tool.spec()], keyword()) ::
              {:ok, String.t()} | {:tools, [call()]} | {:error, term()}
end
