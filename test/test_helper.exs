ExUnit.start(exclude: [:podman, :docker, :bubblewrap])

defmodule TestModel do
  @behaviour Norn.Model

  @impl true
  def chat(history, _tools, _opts) do
    case List.last(history) do
      %{role: :tool, content: result} -> {:ok, result}
      %{role: :user, content: text} -> respond(text)
    end
  end

  defp respond("wait") do
    receive do
      :resume -> {:ok, "continued"}
    end
  end

  defp respond("crash"), do: exit(:test_crash)

  defp respond("call:" <> request) do
    [name, args] = JSON.decode!(request)
    {:tools, [%{name: name, arguments: args}]}
  end

  defp respond(text), do: {:ok, text}

  def ask(id, tool, args), do: Norn.prompt(id, "call:" <> JSON.encode!([tool, args]))
end
