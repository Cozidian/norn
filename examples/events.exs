# MIX_ENV=core mix run examples/events.exs
# The model is scripted. The team, sessions, event stream and queue are real.
defmodule Offline.Editor do
  @behaviour Norn.Model

  @impl true
  def chat_stream(messages, _tools, _opts, emit) do
    answer =
      case List.last(messages).content do
        "Suggest a title" ->
          "Working together"

        "Suggest a tip" ->
          "Use a fork for independent edits."

        "Combine" <> input ->
          [_, data] = String.split(input, "\n", trim: true)
          %{"title" => title, "tip" => tip} = JSON.decode!(data)
          "# #{title}\n\n#{tip}"

        "Read back the last line" ->
          previous = Enum.at(messages, -2)
          previous.content |> String.split("\n") |> List.last()

        text ->
          text
      end

    emit.(answer)
    {:ok, answer}
  end
end

options = [model: Offline.Editor]

jobs = [
  %{id: "title", prompt: "Suggest a title", options: options},
  %{id: "tip", prompt: "Suggest a tip", options: options},
  %{id: "draft", prompt: "Combine", depends_on: ["title", "tip"], options: options}
]

{:ok, task} = Norn.Team.async(jobs, max_concurrency: 2, timeout: 5000)
{:ok, %{"draft" => draft, "tip" => tip}} = Task.await(task, 6000)

{:ok, id} = Norn.session(options)

try do
  # Hold both turns until the observer has its snapshot.
  :ok = Norn.pause_queue(id)
  {:ok, first} = Norn.enqueue(id, draft)
  {:ok, last} = Norn.enqueue(id, "Read back the last line")

  answers =
    Norn.Client.events(:local, id)
    |> Stream.flat_map(fn
      {:snapshot, %{queue: %{paused: true}}} ->
        :ok = Norn.resume_queue(id)
        []

      {:event, run, {:finished, {:ok, answer}}} ->
        [{run, answer}]

      {:event, _, {:finished, {:error, reason}}} ->
        raise inspect(reason)

      {:error, reason} ->
        raise inspect(reason)

      _ ->
        []
    end)
    |> Enum.take(2)

  [{^first, ^draft}, {^last, ^tip}] = answers
  IO.puts(draft)
  IO.puts("\nVerified two ordered turns. The session is still available.")
  %{active: nil, history: [_, _, _, _]} = Norn.info(id)
after
  Norn.close(id)
end
