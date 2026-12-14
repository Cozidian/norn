# Norn

[![Elixir CI](https://github.com/Cozidian/norn/actions/workflows/ci.yml/badge.svg)](https://github.com/Cozidian/norn/actions/workflows/ci.yml)

**A general-purpose agent runtime for Elixir and OTP.** Share a conversation, give independent agents the same workspace, or fork an experiment into a separate directory and container.

A session owns a conversation. An environment owns access to a workspace. You choose which to share. A session can run with no workspace at all.

## Try it in a minute

Use Elixir 1.20 and Erlang/OTP 29. Norn has no Hex dependencies.

```sh
git clone https://github.com/Cozidian/norn.git
cd norn
mix run examples/demo.exs
```

The [offline demo](examples/demo.exs) uses scripted model responses and real tool calls. Two sessions change an Elixir module and a Markdown guide to agree on a 14-day trial. A fork tries a different policy. The demo checks the original files and restores a conversation from disk. It prints the temporary directory so you can inspect the result.

## Talk to a model

Start [Ollama](https://docs.ollama.com/capabilities/tool-calling) locally with a tool-capable model. Pick a name from `ollama list`. The CLI connects to `127.0.0.1:11434`.

```sh
mix norn --model YOUR_MODEL --workspace /path/to/project
```

Omit `--workspace` for a conversation without tools. A workspace grants listing and reading text files. Add `--write` to allow creating files and replacing unique passages. Grants apply for the session without per-call confirmation.

| In the terminal | What happens |
| --- | --- |
| `/new` | Start an independent conversation in the current environment |
| `/sessions` | List live sessions in this runtime |
| `/switch ID` | Return to a conversation |
| `/fork /new/path` | Copy the current conversation and workspace into a new environment |
| `/save /outside/project/work.norn.json` | Save the completed conversation to a new file |
| `/quit` | Exit this runtime |

Open a checkpoint in another process with `mix norn --model YOUR_MODEL --resume /outside/project/work.norn.json`. Supply the workspace and tool grants again. The checkpoint contains conversation data, including system instructions, tool arguments and file contents the model saw. **Keep checkpoints private and outside the workspace.** Only open trusted checkpoints.

## Embed Norn

Run `iex -S mix` in the checkout. Substitute an installed model and an existing directory.

```elixir
alias Norn.Tools

{:ok, env} = Norn.environment("/path/to/project")
model = {Norn.Models.Ollama, model: "YOUR_MODEL"}

{:ok, editor} = Norn.session(model: model, environment: env, tools: [Tools.Read, Tools.Write])
{:ok, reviewer} = Norn.session(model: model, environment: env, tools: [Tools.Read])

Norn.prompt(editor, "Draft a short launch brief in launch.md")
Norn.prompt(reviewer, "Read launch.md and list any unsupported claims")
```

The reviewer sees the editor's files and keeps a separate transcript. To follow the editor's conversation from another process on the same BEAM node, attach using its session ID.

```elixir
{:ok, snapshot} = Norn.attach(editor)
{:ok, run} = Norn.submit(editor, "Summarize the open questions")
# Events arrive as {:norn, session_id, run, event}.
# In IEx, call flush() to inspect your mailbox.
Norn.info(editor)
Norn.detach(editor)
```

Use `Norn.cancel(editor)` to stop a running model loop. A detached client leaves the session alive. `Norn.close(editor)` ends one session. `Norn.close_environment(env)` ends all sessions sharing that environment and keeps the files.

## Fork an experiment

```elixir
{:ok, alternative} = Norn.fork(editor, into: "/path/to/experiment")
Norn.prompt(alternative, "Rewrite launch.md for a technical audience")
Norn.close_environment(Norn.info(alternative).environment)
```

Fork an idle session into a new directory outside the source. The parent directory must exist. A fork carries the model, tools and completed history. Pass `context: :empty` to keep only the system message. The workspace copy includes uncommitted changes, dotfiles, ignored files and potentially secrets. It skips `.git`, symlinks and special files. Running processes and database state stay behind. Review and integrate changes yourself.

### Rootless Podman on Linux

Build the worker image from this checkout. Repeat the build when the worker or file tools change.

```sh
podman build -t localhost/norn-worker:dev .
mix norn --model YOUR_MODEL --workspace /path/to/disposable-copy --podman --write --shell
```

In Elixir, use `backend: :podman` when opening an environment or forking. Add `Norn.Tools.Shell` explicitly to the session's tools to grant command execution. The local backend always rejects shell calls.

The host owns sessions and model calls. A persistent Elixir worker in each container handles workspace operations. The worker runs without external networking and mounts **the selected directory read-write**. Shell access grants arbitrary commands in that container, including changes to mounted files even without `--write`. Use a disposable fork for experiments. Keep credentials and sensitive files outside it.

## Extend it

Implement [`Norn.Model`](lib/norn/model.ex) to supply a provider or [`Norn.Tool`](lib/norn/tool.ex) to add capabilities. Here is a complete tool that needs no files.

```elixir
defmodule WordCount do
  @behaviour Norn.Tool

  def tools do
    [%{name: "word_count", description: "Count words", fields: %{"text" => "Passage"}}]
  end

  def call("word_count", %{"text" => passage}, _env) do
    {:ok, passage |> String.split() |> length() |> Integer.to_string()}
  end
end

{:ok, session} = Norn.session(model: model, tools: [WordCount])
```

Extensions are trusted Elixir code running on the host. Tool parameters in this version are required strings. Use the [environment API](lib/norn/environment.ex) to route file operations to the selected backend.

## Scope of 0.1

- Each session accepts one active prompt. Each environment serializes its operations. External editors and other runtimes can still change files.
- The model loop allows 12 model calls by default and up to 16 tools per response. The number of model calls is configurable with `max_steps:`. Inspect the actual results before relying on an answer.
- Cancellation stops future steps. Already dispatched operations can finish. Interrupted runs are never replayed automatically. Checkpoints capture completed turns only.
- The built-in tools handle UTF-8 text up to 256 KiB per file. Rich document formats such as DOCX and PDF need additional tools.
- Use trusted local directories. The file tools reject absolute paths, parent traversal and symlink components. This cannot defend against another process racing to change a path. A local fork separates edits but shares host privileges.
- Sessions live in one running BEAM instance. There is no background daemon, automatic recovery, remote client or automatic merge yet.

## Development

```sh
mix format --check-formatted
mix compile --warnings-as-errors
mix test --warnings-as-errors
# With the worker image built and rootless Podman available
mix test --include podman
```

The default tests include an HTTP server on loopback to exercise the Ollama adapter. They run without model downloads, API credentials or paid calls.

Design influences include [Pi](https://github.com/earendil-works/pi), the [Microsoft Copilot SDK](https://github.com/microsoft/copilot-sdk) and the earlier [Loom](https://github.com/Cozidian/loom) experiments.
