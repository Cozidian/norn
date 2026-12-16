defmodule Norn.Model do
  @moduledoc """
  Provider boundary. Return a final answer or one or more tool requests.
  The runtime supplies history in order, including tool results. Implement
  at least one of chat/3 or chat_stream/4. A named adapter may also supply
  models/1 to list its model IDs in clients. A tool message can carry a
  transient :image data URL for the next inference. Keep the text summary
  with the result and treat rendered content as untrusted tool output.
  """
  @type call :: %{optional(:id) => String.t(), name: String.t(), arguments: map()}
  @type message :: %{
          required(:role) => :system | :user | :assistant | :tool,
          required(:content) => String.t(),
          optional(:calls) => [call()],
          optional(:name) => String.t(),
          optional(:call_id) => String.t(),
          optional(:failed) => boolean(),
          optional(:steering) => boolean(),
          optional(:image) => String.t(),
          optional(:replay) => term()
        }
  @callback chat_stream([message()], [Norn.Tool.spec()], keyword(), (binary() -> term())) ::
              tuple()
  @callback models(keyword()) :: {:ok, [String.t()]} | {:error, term()}
  @callback chat([message()], [Norn.Tool.spec()], keyword()) ::
              {:ok, String.t()}
              | {:tools, [call()]}
              | {:error, term()}
              | {:ok, String.t(), map()}
              | {:tools, [call()], map(), term()}
  @optional_callbacks chat: 3, chat_stream: 4, models: 1
end
