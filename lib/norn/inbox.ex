defmodule Norn.Inbox do
  @moduledoc false
  # Owned by one session. Store references, never capabilities or file bodies.
  # Keep corrections ahead of future turns and FIFO within each group.
  @max_entries 16
  @max_bytes 131_072

  def new, do: %{items: [], paused: false, error: nil}

  def push(inbox, kind, prompt, opts) do
    item = %{
      id: Norn.Journal.id(),
      kind: kind,
      prompt: prompt,
      skills: Enum.uniq(Keyword.get(opts, :skills, [])),
      files: Enum.uniq(Keyword.get(opts, :files, []))
    }

    cond do
      length(inbox.items) >= @max_entries -> {:error, :queue_full}
      not String.valid?(prompt) or String.trim(prompt) == "" -> {:error, :empty_prompt}
      :erlang.external_size([item | inbox.items]) > @max_bytes -> {:error, :queue_too_large}
      true -> {:ok, item, insert(inbox, item)}
    end
  end

  defp insert(inbox, item) do
    {before, rest} =
      if item.kind == :steer,
        do: Enum.split_while(inbox.items, &(&1.kind == :steer)),
        else: {inbox.items, []}

    %{inbox | items: before ++ [item | rest]}
  end

  def restore(inbox, %{
        "id" => id,
        "kind" => kind,
        "prompt" => text,
        "skills" => skills,
        "files" => files
      })
      when is_binary(id) and is_binary(text) and kind in ["steer", "follow_up"] and
             is_list(skills) and is_list(files) do
    insert(inbox, %{
      id: id,
      kind: if(kind == "steer", do: :steer, else: :follow_up),
      prompt: text,
      skills: skills,
      files: files
    })
  end

  def drop(inbox, id) do
    case Enum.reject(inbox.items, &(&1.id == id)) do
      [] -> new()
      remaining -> %{inbox | items: remaining}
    end
  end

  def steering?(%{items: [%{kind: :steer} | _]}), do: true
  def steering?(_), do: false

  # A turn can finish before a correction reaches its model. Promote that
  # input to a separate turn. Never steer a different active run by accident.
  def settle(inbox, success?) do
    inbox = %{inbox | items: Enum.map(inbox.items, &%{&1 | kind: :follow_up})}
    if success?, do: inbox, else: pause(inbox)
  end

  def pause(inbox, reason \\ nil)
  def pause(%{items: []} = inbox, _), do: inbox
  def pause(inbox, reason), do: %{inbox | paused: true, error: reason}
  def resume(inbox), do: %{inbox | paused: false, error: nil}
end
