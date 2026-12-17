# Norn

[![Elixir CI](https://github.com/Cozidian/norn/actions/workflows/ci.yml/badge.svg)](https://github.com/Cozidian/norn/actions/workflows/ci.yml)

**A general-purpose agent runtime for Elixir and OTP.** Share a conversation, give independent agents the same workspace, or fork an experiment into a separate directory and container.

A session owns a conversation. An environment owns access to a workspace. You choose which to share. A session can run with no workspace at all.

[Runtime guide](RUNTIME.md) · [Provider setup](PROVIDERS.md) · [Yggdrasil](#yggdrasil) · [Verification checklist](CHECKLIST.md) · [MIT license](LICENSE)

## Try it in a minute

For the prebuilt CLI, install Erlang/OTP 29 with `escript` on your PATH. Download `norn` and `norn.sha256` from the same [GitHub release](https://github.com/Cozidian/norn/releases) into an empty directory. Verify the download before running it.

```sh
sha256sum --check norn.sha256 && chmod +x norn && ./norn --version
```

Run `./norn doctor` to check your setup. The shared terminal and browser workflow below requires a 0.16 build. Build from `main` if your prebuilt CLI is older.

To build from source, use Elixir 1.20 and Erlang/OTP 29. Norn has no Hex dependencies.

```sh
git clone https://github.com/Cozidian/norn.git
cd norn
mix run examples/demo.exs
mix escript.build
./norn doctor
./norn
```

The [offline demo](examples/demo.exs) uses scripted model responses and real tool calls. Two sessions change an Elixir module and a Markdown guide to agree on a 14-day trial. A fork tries a different policy. The demo checks the original files and restores a conversation from disk.

Run `MIX_ENV=core mix run examples/events.exs` for a [headless example](examples/events.exs) with a supervised team and two queued turns. It uses only the runtime and works offline.

`./norn` opens the interactive terminal and starts or reuses the local service. Press **Ctrl-S** for a live chat from any workspace. For a new conversation, choose a provider, then filter its model list by typing. Use ↑ and ↓ to move and Enter to select. Confirm the directory and permission mode or press Esc for conversation only. Press `$` for skills, `@` for files or `/` for commands. Choosing a model sends no prompt.

## Yggdrasil

Open the browser control center from any terminal with one command.

```sh
./norn yggdrasil
```

Norn starts the local service if needed and opens a private link. Choose **New session** to pick a provider, model, workspace and access level. In the TUI, type `/tree` at the provider picker or in a chat to open Yggdrasil. For a terminal without a browser launcher, use `./norn yggdrasil --no-open`.

**The browser and terminal share live conversations.** Press **Ctrl-S** in either client to switch by workspace, title or ID. A chat opened in the browser appears in the terminal even if you started it in another directory. Background turns, approvals and jobs keep running when you detach. Each client keeps its own draft.

| In Yggdrasil | What you can do |
| --- | --- |
| **Chat** | Send a prompt, add `$` skills and `@` files, review an approval or steer a turn |
| **Actions** or **Ctrl-K** | Search by TUI command, change models or permissions, manage memory, inspect jobs, review edits or compare workspaces |
| **Saga** | Review queued work and replay recent activity |
| **Sessions** or **Ctrl-S** | Switch live chats or reopen a saved one |
| **List** | Group conversations by workspace, including on devices without WebGL |

**Keep the link private.** It can read conversations, spend model credits, change access and approve host commands. Press Enter in the launching terminal or use `/tree stop` to revoke that link. Closing a browser tab leaves the link active. [How the browser connects](RUNTIME.md#yggdrasil-and-the-session-graph)

![Four sessions on Yggdrasil. Map study is waiting for approval to add a lighthouse to its own copy of the map.](docs/yggdrasil.webp)

Try `./norn yggdrasil --demo` for a disposable workspace with scripted responses. Review the lighthouse edit in **Map study**. Follow the thread to **Field notes** and send `Send a raven` to dispatch a scout. No provider account or JavaScript installation is needed.

## Moving to 0.16

Build with `mix escript.build`. The new client can connect to a running 0.15 service. To enable all 0.16 features, wait for active work to finish, then run `./norn stop`. Your next launch starts the updated service. Use `./norn resume` for previous conversations. Recovered chats require fresh workspace permissions.

The ordinary terminal now leaves live chats, approvals and workspace access in the local service until you archive or close them. Choose `./norn tui --ephemeral` for a private, in-process session without a journal. Yggdrasil links now grant control. Use `./norn graph` for a limited metadata snapshot.

### Features introduced in 0.14

Choose **isolated · Docker** or **isolated · Podman** from `/permissions`. The configured engine appears first. Run `/doctor` to see the worker name in your container dashboard. See [worker setup](#container-engines-on-linux) to build the image and choose a default.

### Features introduced in 0.13

The terminal shows **History off** during ephemeral chats. Local history stays enabled by default. Run `./norn history prune --days 30` to preview eligible journals and add `--apply` to remove them. Only cleanly closed standalone sessions have a close record. Older journals without that record are preserved. See [history cleanup](RUNTIME.md#clean-up-local-history) for the full scope.

### Features introduced in 0.12

Agent can now check a page at several sizes and inspect icons without asking you to approve a string of screenshot commands. Ask it to “Use `preview_page` to check the desktop layout and a 390×844 viewport, then inspect the SVG with `view_image`.” The renderer uses Linux Bubblewrap, Node and Chromium. It sends the image directly to the selected model. Choose a model that accepts images.

Press **S** then **Enter** on a preview request to allow more visual checks under the displayed folder for this session. A separate **S** permission on `export_file` covers one source and destination folder pair. Inspect both with `/tools` and clear them with `/auto reset`. See [local previews and exports](RUNTIME.md#local-previews-and-exports) for limits.

Auto also handles larger edits to ordinary text files created in this session, including skill template copies, while their undo history still matches.

Auto handles routine inspections without a second model call. Try asking Norn to check installed programs, workspace files and Git status. Use `/decisions` to see how the session authorized each action. You can still choose Ask in `/auto` or start with `--approve`.

In Agent mode, Auto can look up public environment variables, list selected directories and read public executable scripts under `/usr/bin` and `/usr/share`. Each has its own [inspection settings](RUNTIME.md#local-inspections-and-linux-isolation). For example, listing `~/Games/vibes` from another workspace reveals names and metadata. Reading a game file there still needs separate permission.

On Linux, Agent uses Bubblewrap for read-only Git status and supported test commands. Tests run in a temporary copy with no external network. Their changes are discarded. Run `./norn doctor` to check for the optional programs. See [tool approvals](RUNTIME.md#tool-approvals) for the precise scopes, file exclusions and limits.

**Auto now uses your selected model for bounded reviews in new CLI and TUI Agent sessions.** The [AI reviewer](RUNTIME.md#ai-reviewer) can decide on a sandboxed tool query such as `node --version`, a supported script in a disposable project copy, or creating a directory below a configured output root. The default output root is `~/Games/vibes`. New directories persist. Other host commands still need your decision.

Each review is a separate request and can consume credits. Use `./norn tui --reviewer off` to disable it or `./norn tui --review-mode observe` to make the final decision yourself. Check the active model, scope and verdict with `/decisions`.

Pending work recovered by the service stays paused for review.

| While working | Try |
| --- | --- |
| Correct an active turn or queue the next one | Type the message, then press Tab to steer or Enter to queue. Inspect pending messages with `/queue`. |
| Leave a command running while you chat | Use `/run COMMAND`, review the command, then open `/jobs` for output and cancellation. |
| Review recent text changes | Use `/changes` for diffs and conflict-checked undo in the live session. |
| Revisit an earlier decision | Press Ctrl-R to revise a prompt on a branch. Use `/handoff` for a new model with just the dialogue. |
| Follow several sessions | Press Ctrl-S to switch sessions. In scripts use `./norn events ID` for a live JSON stream. |
| Check how much context fits | Use `/context` to see which turns fit the configured byte budget. |

## Connect a provider

Norn runs locally. Inference can run in the cloud. If `codex login status` already reports ChatGPT and you trust the CLI profile's settings and tools, start here.

```sh
mix norn login codex --use-existing
./norn --provider codex --workspace /path/to/project

# For scripts
mix norn models codex
./norn ask --provider codex --model MODEL_ID "Explain OTP in three sentences"
```

For scripts, replace `MODEL_ID` with an ID from `mix norn models codex`. For a separate Codex profile, use `mix norn login codex` for browser login or `mix norn login codex --device` for device authorization. See the [Codex setup guide](PROVIDERS.md#codex-through-chatgpt) if the browser reports `invalid_scope`.

| Provider | Access | Execution |
| --- | --- | --- |
| `codex` | ChatGPT browser or device login | Codex app server with Norn tools |
| `openrouter` | Browser authorization or `OPENROUTER_API_KEY` | Norn |
| `openai` | `OPENAI_API_KEY` with separate API billing | Norn |
| `anthropic` | `ANTHROPIC_API_KEY` | Norn |
| `google` | `GEMINI_API_KEY`, `GOOGLE_API_KEY` or Google developer OAuth | Norn |
| `ollama` | Local daemon at `127.0.0.1:11434` | Norn |

See the **[provider guide](PROVIDERS.md)** for login, key storage, model discovery, usage and adding an adapter. Run `mix norn providers` to check setup. Omitting `--provider` keeps the original Ollama default. Norn never silently switches from ChatGPT to a paid API key.

**Cloud sessions send prompts and tool results to the selected provider.** Reading a file can put its contents in the model context. Choose a workspace that can be shared with that provider.

## Use installed skills

The CLI discovers personal skills and selects relevant instructions for each prompt. Preview the match offline or pin a skill explicitly.

```sh
./norn skills list
./norn skills match "Move my Omarchy bar to the bottom"
./norn chat --provider codex --model MODEL_ID --skill omarchy
```

Matched instructions and guides can be sent to the selected provider. Use `--no-skills` to turn off automatic selection. Project skills require `--project-skills`. Loading a skill grants no host commands. See [installed skills](RUNTIME.md#installed-skills) and [approved host commands](RUNTIME.md#approved-host-commands) before enabling desktop actions.

## Run in the background

```sh
./norn submit --provider codex --model MODEL_ID --mode read --workspace . "Summarize the README"
```

This starts a chat and prints JSON with `session` and `run` IDs. Open Yggdrasil or press **Ctrl-S** in the terminal to follow it. Use `./norn submit --session ID "Follow-up"` for an existing chat or `./norn watch ID` to follow a turn. Use `./norn start` only when you want to start the service on its own.

Ctrl-D detaches the terminal. `./norn resume` searches live chats and saved history. `./norn resume ID` goes straight to a conversation. Continuing an older standalone chat creates a shared copy and leaves the original intact. Use `./norn sessions` for a listing, `./norn session attach ID` for line input and `./norn stop` to stop the service once work is finished.

**Journals contain plaintext.** They can include prompts, tool output and file contents. Use `--ephemeral` with `tui`, `ask` or `chat` to skip local journals. Service sessions always save history for recovery. See [storage and recovery](RUNTIME.md#storage-and-recovery).

## Interactive terminal

Run `./norn`, `./norn tui` or `./norn chat` in a terminal. Use `./norn chat --plain` for line input. The default picker highlights Agent and waits for confirmation. Pass an existing workspace and mode to skip the picker.

```sh
./norn tui --provider codex --workspace . --mode agent
```

| Mode | Access |
| --- | --- |
| Chat | Conversation without workspace tools |
| Read | List, glob, search, read and check files |
| Agent | Read, edit and propose host Bash commands under the selected approval rules |
| Isolated | Edit and run commands in a Docker or Podman worker with a writable workspace |

**Auto is the default.** In Agent and Isolated, ordinary reads, new project files and small reversible edits can go ahead. Norn asks about sensitive paths, destructive edits, shell scripts, background jobs and persistent changes. Use `/auto` to switch to **Ask** for every tool, or start with `--approve`. See [what Auto checks](RUNTIME.md#tool-approvals).

At a review, read the request, choose with the arrows or a shortcut, then press **Enter**.

| Key | Decision |
| --- | --- |
| Y | **Yes** runs this request once |
| N | **No** skips it. This is the default |
| A | **Always allow** remembers this exact tool, arguments and execution scope for the live session |
| S | **Allow folder** remembers the displayed preview or export scope for the live session, when offered |

Host commands still need their own approval. `/auto reset` clears remembered choices. Press PgUp or PgDn to read a long request. Esc cancels the turn.

Norn groups consecutive lookups and successful commands while it works. Edits, failures and nonzero exit codes stay visible. Press **Ctrl-O** or use `/details` to inspect the calls and expand long results, then toggle again to return to the conversation. You can also search the `/` menu by description. Try typing `code blocks`.

Replies support headings, lists, emphasis, inline code and fenced code blocks. Norn indents JSON objects and arrays, and highlights code and diffs using your terminal palette. Long blocks show a preview. Approval requests always show the full request with paging and keep the decision controls visible.

**Host Bash runs as your OS user and can reach outside the workspace.** Use [Isolated mode](#container-engines-on-linux) for container execution. Supplying `--workspace` alone grants read access. Auto only applies to tools the session has.

To try an installed game skill, choose Directory and enter a path such as `~/Games/vibes/backgammon`. Confirm Agent, type `$game` and pick the skill. Ask it to copy its declared template into `index.html` and edit that copy. Open `/changes` to review recent text edits and undo a change.

| In the terminal | What happens |
| --- | --- |
| Enter during a run | Queue a new turn with its own files and skills |
| Tab during a run | Send a text correction to the active turn |
| `/queue` | Review, edit, remove, pause or resume pending messages |
| `/run mix test` | Review a background command in Agent or Isolated mode, without a model call |
| `/jobs` | Follow a job's output, see its exit code or stop it |
| Ctrl-O or `/details` | Toggle tool details, full code blocks and the last 12 long command results in this view. Use PgUp and PgDn to scroll. |
| Tab during a text replacement | Toggle the exact request and a diff with neighboring lines |
| `/changes` | Review a text edit. Press `u` to open the undo confirmation |
| Ctrl-S or `/sessions` | Find a live conversation, including ones awaiting approval |
| Ctrl-R or `/history` | Find a prompt, revise it in a branch or branch after its answer |
| `/handoff` | Copy dialogue to a new model after reviewing the destination |
| `/rename Research notes` | Give this session a searchable name |
| `/resume` | Find a live session or reopen a saved conversation |
| `/archive` | Remove an idle session from the live directory and keep its history |
| `/tree` | Open Yggdrasil on this session. Use `/tree link` for the private URL or `/tree stop` to close it. |
| `/model` or Ctrl-P | Pick a model from the current provider |
| `/provider` | Choose a provider and model for a new conversation |
| `/workspace DIR` | Choose permissions for a directory, creating its last component if needed |
| `/auto` | Choose Auto or Ask, or clear remembered approvals |
| `/decisions` | Inspect the latest 50 permission decisions and the configured reviewer |
| `/permissions` and `/tools` | Change the current grants and inspect the effective rules |
| `/doctor` | Check the runtime, workspace access, skill count and local programs offline |
| `/memory` | Inspect saved notes and opt in to sending them to the provider |
| `/remember project tests mix test` | Save a project note under the key `tests` |
| `/remember global style Use metric units` | Save a preference across projects |
| `/forget global style` | Review and remove a note |
| `/environments` | Switch between the parent and direct workspace forks |
| `/diff` and `/merge CHILD_ID PATH` | Preview changes and import one file into the parent |
| `$` or `/skills` | Search indexed skills by name or description |
| `@` or `/files` | Select a text file under the workspace root |
| `/clear` | Remove pending skill and file selections |
| Esc or `/cancel` | Interrupt a running turn |
| ↑ and ↓ | Recall prompts, move between draft lines or navigate a picker |
| Ctrl-← and Ctrl-→ | Move one word at a time |
| Alt-Enter | Insert a newline |
| Mouse wheel or PgUp and PgDn | Scroll the conversation without recalling prompts. Hold Shift while dragging to select text in terminals that support it. |
| `/help` | Show keyboard shortcuts |
| `/branch` | Copy the conversation in its current environment |
| `/new` | Start an independent conversation in the current environment |
| `/new openrouter MODEL_ID` | Share files and tool grants with a new conversation using a different provider |
| `/usage` | Inspect reported token counts, cost and rate limits for this session |
| `/context` | Check the last input size, clipped results, omitted messages and budgets |
| `/switch ID` | Return to a conversation |
| `/fork /new/path` | Copy the current conversation and workspace into a new environment |
| `/save /outside/project/work.norn.json` | Save the completed conversation to a new file |
| `/quit` | Leave the terminal. A service session continues running. |

Open a checkpoint with `mix norn --provider PROVIDER --model MODEL_ID --resume /outside/project/work.norn.json`. Supply the workspace and tool grants again. The checkpoint contains conversation data, including system instructions, tool arguments and file contents the model saw. **Keep checkpoints private and outside the workspace.** The next prompt sends that history to your chosen provider. Only open trusted checkpoints.

## Embed Norn

Run `iex -S mix` in the checkout. Substitute a tool-capable model from your connected provider and an existing directory.

```elixir
alias Norn.Tools

{:ok, env} = Norn.environment("/path/to/project")
model = {Norn.Models.OpenRouter, model: "VENDOR/MODEL_ID"}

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

Fork an idle session into a new directory outside the source. The parent directory must exist. A fork carries the model, tools and completed history. Pass `context: :empty` to keep only the system message. The workspace copy includes uncommitted changes, dotfiles, ignored files and potentially secrets. It skips `.git`, symlinks and special files. Running processes and database state stay behind. Preview changes with `Norn.diff(alternative)` and apply selected files with `Norn.merge(alternative, ["guide.md"])` while both environments are live.

### Container engines on Linux

Podman is the default. Rootless Podman runs as your user without a daemon. Docker uses your local Docker daemon, so workers appear in tools such as LazyDocker. The two engines have separate image stores. Build the worker for each engine you use and rebuild after changes to the worker or file tools. Norn never pulls a worker or switches engines on failure.

For Docker, use a local Linux daemon with a Unix socket and a workspace writable by your numeric user and group IDs. Remote SSH and TCP contexts are rejected.

```sh
docker build -f Containerfile -t localhost/norn-worker:dev .
./norn tui --mode isolated --workspace . --container-engine docker
docker ps --filter name=norn-
```

#### Rootless Podman on Linux

```sh
podman build -t localhost/norn-worker:dev .
./norn tui --mode isolated --workspace . --container-engine podman
podman ps --filter name=norn-
```

#### Choosing the default

To prefer Docker, merge this setting into [your private config](RUNTIME.md#profiles-and-budgets). Use `"podman"` to switch back. The setting only selects an engine for isolation. It leaves normal chats and local workspaces unchanged.

```json
{"defaults":{"container_engine":"docker"}}
```

For custom tool sets, `--docker` or `--podman` opens a container workspace. Add `--write` for file edits and `--shell` for commands. In Elixir, use `backend: :docker` or `backend: :podman` when opening an environment or forking. Add `Norn.Tools.Shell` explicitly to grant command execution. The local workspace backend rejects container shell calls.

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

Extensions are trusted Elixir code running on the host. Tools may also use typed JSON schemas. Use the [environment API](lib/norn/environment.ex) to route file operations to the selected backend.

## Scope of 0.16

- Each session accepts one active prompt and up to 16 pending messages within 128 KiB. Each environment serializes its operations. External editors and other runtimes can still change files.
- Norn's model loop allows 12 model calls by default and up to 16 tools per response. The number of model calls is configurable with `max_steps:`. Codex manages its own loop. Inspect the actual results before relying on an answer.
- Cancellation stops future steps. Already dispatched operations can finish. Interrupted runs are never replayed automatically. The journal records tool activity even if a later step fails.
- Text tools handle UTF-8 files up to 256 KiB. Use `--documents` with Python 3 for local DOCX and XLSX tools, plus Poppler for PDF text. Use `--image` for one PNG or JPEG.
- Use trusted local directories. The file tools reject absolute paths, parent traversal and symlink components. This cannot defend against another process racing to change a path. A local fork separates edits but shares host privileges.
- The background runtime serves clients on a private Unix socket. All clients run within the same local user trust boundary.

## Runtime and clients

The OTP application in [lib/](lib) runs by itself. Sessions own permissions, approval requests, run state and merge checks. [Norn.Runtime](lib/norn/runtime.ex) handles commands for both local clients and the Unix socket service. [Norn.Client](lib/norn/client.ex) lets Elixir clients subscribe to either runtime. See the [client protocol](RUNTIME.md#client-protocol) for examples.

Use `Norn.Client.events(:local, id)` in an Elixir pipeline or `./norn events ID` for newline-delimited JSON from a running service. Each observer receives its own snapshot and can detach without cancelling a turn.

The [presentation directory](presentation) contains the TUI, Yggdrasil, line terminal, CLI, Mix task and prompt formatting. CI compiles and tests the runtime without this directory. [Architecture tests](test/architecture_test.exs) also inspect compiled dependencies in the full build.

## Development

```sh
mix format --check-formatted
MIX_ENV=core mix test --warnings-as-errors
mix compile --warnings-as-errors
mix test --warnings-as-errors
mix escript.build
bash test/cli_smoke.sh
# With Node and Chromium installed. Set CHROME for a different browser path.
node test/yggdrasil_smoke.mjs
NO_WEBGL=1 node test/yggdrasil_smoke.mjs
node test/yggdrasil_smoke.mjs --shared
# With worker images built for the selected engines
mix test --include podman --include docker
```

The default tests require Python 3. They exercise Ollama over loopback, simulate the cloud APIs and run a local Codex protocol fixture. They require no model downloads, API credentials or paid calls.

The viewer embeds its assets, including a [licensed Three.js build](presentation/norn/yggdrasil/assets/THREE-LICENSE). To regenerate that bundle only, use `bash scripts/vendor_three.sh` with npm. The script pins Three.js and esbuild. Normal builds use the checked-in bundle.

Use `bash scripts/package.sh v0.16.0` to build and verify the release assets locally under `dist/v0.16.0/`. A version tag must match the executable. The [release job](.github/workflows/ci.yml) publishes the tested executable, checksum and Norn, Elixir and Three.js licenses only after the main, Docker and rootless Podman jobs succeed on a pushed version tag. Branch builds and pull requests never publish.

Design influences include [Pi](https://github.com/earendil-works/pi), the [Microsoft Copilot SDK](https://github.com/microsoft/copilot-sdk) and the earlier [Loom](https://github.com/Cozidian/loom) experiments. The terminal draws inspiration from Codex, Claude Code and Grok Build.
