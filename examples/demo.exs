# Reproducible, offline model responses. The sessions, tools and files are real.
defmodule Demo.Model do
  @behaviour Norn.Model

  @impl true
  def chat(messages, _specs, _opts) do
    case List.last(messages) do
      %{role: :tool, content: "Error: " <> error} ->
        {:error, error}

      %{role: :tool, content: result} ->
        {:ok, result}

      %{role: :user, content: "Set the trial to 14 days in code"} ->
        replace("trial.exs", "7", "14")

      %{role: :user, content: "Update the guide to match"} ->
        replace("guide.md", "7 days", "14 days")

      %{role: :user, content: "Try a month instead"} ->
        replace("guide.md", "14 days", "one month")

      %{role: :user, content: "Show the guide"} ->
        {:tools, [%{name: "read_file", arguments: %{"path" => "guide.md"}}]}
    end
  end

  defp replace(path, old, new) do
    {:tools, [%{name: "replace_text", arguments: %{"path" => path, "old" => old, "new" => new}}]}
  end
end

base = Path.join(System.tmp_dir!(), "norn-demo-" <> Base.encode16(:crypto.strong_rand_bytes(6)))
root = Path.join(base, "shared")
branch = Path.join(base, "experiment")
File.mkdir!(base)
File.mkdir!(root)
File.write!(Path.join(root, "trial.exs"), "defmodule Trial do\n  def days, do: 7\nend\n")
File.write!(Path.join(root, "guide.md"), "# Getting started\n\nYour free trial lasts 7 days.\n")

IO.puts("Norn · offline demo · scripted model")
{:ok, env} = Norn.environment(root)
config = [model: Demo.Model, environment: env, tools: [Norn.Tools.Read, Norn.Tools.Write]]
{:ok, coder} = Norn.session(config)
{:ok, editor} = Norn.session(config)
{:ok, "Updated trial.exs"} = Norn.prompt(coder, "Set the trial to 14 days in code")
[] = Norn.info(editor).history
{:ok, "Updated guide.md"} = Norn.prompt(editor, "Update the guide to match")
{:ok, original} = Norn.prompt(coder, "Show the guide")
true = String.contains?(original, "14 days")
# Check the generated syntax and value without evaluating workspace code.
expected = Code.string_to_quoted!("defmodule Trial do\n  def days, do: 14\nend\n")
^expected = Code.string_to_quoted!(File.read!(Path.join(root, "trial.exs")))
IO.puts("  Shared files     trial.exs and guide.md agree on 14 days")
IO.puts("  Conversations    independent histories")

{:ok, fork} = Norn.fork(editor, into: branch)
{:ok, "Updated guide.md"} = Norn.prompt(fork, "Try a month instead")
{:ok, alternative} = Norn.prompt(fork, "Show the guide")
true = String.contains?(alternative, "one month")
{:ok, ^original} = Norn.prompt(editor, "Show the guide")
IO.puts("  Fork             one month in the experiment, 14 days in the original")

saved = Path.join(base, "editor.json")
:ok = Norn.checkpoint(editor, saved)
history = Norn.info(editor).history
Norn.close(editor)
{:ok, restored} = Norn.resume(saved, config)
^history = Norn.info(restored).history
IO.puts("  Checkpoint       restored #{length(history)} messages")
Norn.close_environment(Norn.info(fork).environment)
Norn.close_environment(env)
IO.puts("\nInspect the results in #{base}")
